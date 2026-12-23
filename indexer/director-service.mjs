#!/usr/bin/env node
/**
 * Caldera AI Scenario Director.
 *
 * A zero-dependency Node HTTP server (no Express, no framework) that serves
 * "Seismic Forecast" scenario packs and a read-only replay/leaderboard cache.
 *
 * Gemini authors the flavour: a named eruption wave with vent coordinates,
 * cadence, an atmospheric mood and a short lore briefing. It does NOT get a
 * say in whether those values are legal. Everything it returns passes through
 * a validation gate that clamps or rejects any parameter outside the bounds
 * CalderaSimLib will accept, because a scenario that the contract reverts on
 * is worse than no scenario at all — and because a model that can be talked
 * into emitting ventX = 9999 must not be able to put that on-chain.
 *
 *   GEMINI_API_KEY=... node indexer/director-service.mjs
 *
 * The key is read from the server environment and never leaves this process.
 * index.html does not know this service exists unless you point it here, and
 * it receives only validated integers and strings.
 *
 * Endpoints
 *   GET /health                      liveness and cache stats
 *   GET /scenario?seed=0x..&hazard=3 a validated scenario pack
 *   GET /leaderboard?sector=1        cached records (read-only)
 *   POST /replay                     cache a replay the client already ran
 */

import { createServer } from 'node:http';
import { randomUUID } from 'node:crypto';

import {
  GRID, MAX_WAVES, MAX_TICKS, MAX_ACTIONS,
  packScenario, unpackScenario, keccak256, asciiBytes, toHex,
} from '../sim/caldera-sim.mjs';

const PORT = Number(process.env.PORT || 8787);
const ALLOWED_ORIGIN = process.env.ALLOWED_ORIGIN || '*';
const HAS_KEY = Boolean(process.env.GEMINI_API_KEY);
const MODEL = process.env.GEMINI_MODEL || 'gemini-2.5-flash';

/* =========================================================================
 * Contract-safe bounds. These mirror CalderaSimLib exactly; if the library
 * changes, this is the other place that has to move.
 * ========================================================================= */

const BOUNDS = {
  ventX: [0, GRID - 1],
  ventY: [0, GRID - 1],
  intensity: [1, 5],
  waveCount: [1, MAX_WAVES],
  ticksPerWave: [1, MAX_TICKS],
  hazardClass: [1, 5],
  budgetSlag: [0, 256],
  budgetCondenser: [0, 128],
  budgetConduit: [0, 64],
};

const clampInt = (v, [lo, hi], dflt) => {
  const n = Math.trunc(Number(v));
  if (!Number.isFinite(n)) return dflt;
  return n < lo ? lo : n > hi ? hi : n;
};

/** Strip anything that is not plain printable text, and cap the length. */
const safeText = (v, max) =>
  String(v ?? '')
    .replace(/[\u0000-\u001f\u007f-\u009f]/g, ' ')
    .replace(/\s+/g, ' ')
    .trim()
    .slice(0, max);

const safeHexColor = (v, dflt) =>
  /^#[0-9a-fA-F]{6}$/.test(String(v ?? '')) ? String(v) : dflt;

/**
 * The validation gate.
 *
 * Returns a scenario that is guaranteed to encode, guaranteed to be inside
 * every range the simulation checks, and guaranteed to contain no text the
 * client could not safely render. Also reports what it had to change, which
 * is worth logging: a model that needs clamping every call is a prompt bug.
 */
function validateScenario(raw, fallback) {
  const corrections = [];
  const take = (key, value, dflt) => {
    const out = clampInt(value, BOUNDS[key], dflt);
    if (Math.trunc(Number(value)) !== out) {
      corrections.push(`${key}: ${JSON.stringify(value)} -> ${out}`);
    }
    return out;
  };

  const waveCount = take('waveCount', raw?.waveCount, fallback.waveCount);
  const vents = [];
  const rawVents = Array.isArray(raw?.vents) ? raw.vents.slice(0, 5) : [];
  for (const v of rawVents) {
    vents.push({
      x: take('ventX', v?.x, 16),
      y: take('ventY', v?.y, 16),
      intensity: take('intensity', v?.intensity, 3),
    });
  }
  if (vents.length === 0) vents.push(...fallback.vents);

  const scenario = {
    name: safeText(raw?.name, 48) || fallback.name,
    briefing: safeText(raw?.briefing, 320) || fallback.briefing,
    mood: safeHexColor(raw?.mood, fallback.mood),
    waveCount,
    ticksPerWave: take('ticksPerWave', raw?.ticksPerWave, fallback.ticksPerWave),
    intensity: take('intensity', raw?.intensity, fallback.intensity),
    hazardClass: take('hazardClass', raw?.hazardClass, fallback.hazardClass),
    budget: {
      slag: take('budgetSlag', raw?.budget?.slag, fallback.budget.slag),
      condenser: take('budgetCondenser', raw?.budget?.condenser, fallback.budget.condenser),
      conduit: take('budgetConduit', raw?.budget?.conduit, fallback.budget.conduit),
    },
    vents,
  };

  // The packed form is what a client would hand to commitRun. Encoding here
  // means a pack that cannot round-trip never reaches anyone.
  scenario.packed = packScenario({
    waveCount: scenario.waveCount,
    intensity: scenario.intensity,
    ticksPerWave: scenario.ticksPerWave,
    hazardClass: scenario.hazardClass,
  });
  const round = unpackScenario(scenario.packed);
  if (round.waveCount !== scenario.waveCount
      || round.intensity !== scenario.intensity
      || round.ticksPerWave !== scenario.ticksPerWave
      || round.hazardClass !== scenario.hazardClass) {
    throw new Error('scenario failed to round-trip through packScenario');
  }

  return { scenario, corrections };
}

/* =========================================================================
 * Deterministic presets — the offline path, and the floor under the AI one.
 * ========================================================================= */

const PRESETS = [
  {
    name: 'Dormant Watch', hazardClass: 1, intensity: 1, waveCount: 3, ticksPerWave: 4,
    mood: '#2b3a4a',
    briefing: 'Seismographs read a slow tremor. The caldera breathes, but it does not yet speak.',
    budget: { slag: 96, condenser: 32, conduit: 12 },
    vents: [{ x: 16, y: 15, intensity: 1 }, { x: 13, y: 18, intensity: 1 }],
  },
  {
    name: 'Ashfall Vigil', hazardClass: 2, intensity: 2, waveCount: 4, ticksPerWave: 5,
    mood: '#4a3a2b',
    briefing: 'Ash is settling on the relay crowns. Clear the drainage before the next surge.',
    budget: { slag: 96, condenser: 32, conduit: 12 },
    vents: [{ x: 17, y: 14, intensity: 2 }, { x: 12, y: 19, intensity: 2 }, { x: 20, y: 17, intensity: 1 }],
  },
  {
    name: 'Magma Surge', hazardClass: 3, intensity: 3, waveCount: 4, ticksPerWave: 5,
    mood: '#5a2a18',
    briefing: 'The lake is rising faster than the conduits can bleed it. Build high, build now.',
    budget: { slag: 80, condenser: 28, conduit: 10 },
    vents: [{ x: 15, y: 16, intensity: 4 }, { x: 18, y: 13, intensity: 3 }, { x: 11, y: 20, intensity: 3 }],
  },
  {
    name: 'Tectonic Rift', hazardClass: 4, intensity: 4, waveCount: 5, ticksPerWave: 6,
    mood: '#6b2412',
    briefing: 'A fissure has opened beneath the eastern spires. Expect no quiet between waves.',
    budget: { slag: 72, condenser: 24, conduit: 8 },
    vents: [{ x: 19, y: 12, intensity: 5 }, { x: 14, y: 17, intensity: 4 },
            { x: 10, y: 21, intensity: 4 }, { x: 22, y: 19, intensity: 3 }],
  },
  {
    name: 'Supervolcano', hazardClass: 5, intensity: 5, waveCount: 5, ticksPerWave: 6,
    mood: '#7d1f0a',
    briefing: 'Every vent is live. Nothing you build will hold everything. Choose what survives.',
    budget: { slag: 64, condenser: 20, conduit: 6 },
    vents: [{ x: 16, y: 16, intensity: 5 }, { x: 20, y: 11, intensity: 5 },
            { x: 9, y: 22, intensity: 5 }, { x: 23, y: 20, intensity: 4 },
            { x: 12, y: 9, intensity: 4 }],
  },
];

const presetFor = (hazard) => PRESETS[clampInt(hazard, [1, 5], 2) - 1];

/* =========================================================================
 * Gemini
 * ========================================================================= */

const RESPONSE_SCHEMA = {
  type: 'object',
  properties: {
    name: { type: 'string' },
    briefing: { type: 'string' },
    mood: { type: 'string', description: 'A #rrggbb hex colour for the sky grade' },
    waveCount: { type: 'integer' },
    ticksPerWave: { type: 'integer' },
    intensity: { type: 'integer' },
    hazardClass: { type: 'integer' },
    budget: {
      type: 'object',
      properties: {
        slag: { type: 'integer' },
        condenser: { type: 'integer' },
        conduit: { type: 'integer' },
      },
      required: ['slag', 'condenser', 'conduit'],
    },
    vents: {
      type: 'array',
      items: {
        type: 'object',
        properties: {
          x: { type: 'integer' },
          y: { type: 'integer' },
          intensity: { type: 'integer' },
        },
        required: ['x', 'y', 'intensity'],
      },
    },
  },
  required: ['name', 'briefing', 'mood', 'waveCount', 'ticksPerWave',
             'intensity', 'hazardClass', 'budget', 'vents'],
  propertyOrdering: ['name', 'briefing', 'mood', 'waveCount', 'ticksPerWave',
                     'intensity', 'hazardClass', 'budget', 'vents'],
};

function promptFor(seedHex, hazard) {
  const p = presetFor(hazard);
  return `You are the scenario director for Caldera, a deterministic volcanic
siege game on a ${GRID}x${GRID} tile island. The player raises dikes, carves
channels and places cooling condensers between eruption waves.

Author one eruption season for hazard class ${hazard} (1 dormant, 5 supervolcano)
on map seed ${seedHex}.

Hard constraints — a value outside these ranges is discarded:
  vents: 1 to 5 entries; x and y each 0..${GRID - 1}; intensity 1..5
  waveCount 1..${MAX_WAVES}, ticksPerWave 1..${MAX_TICKS}
  intensity 1..5, hazardClass must equal ${hazard}
  budget.slag 0..256, budget.condenser 0..128, budget.conduit 0..64

Place vents near the crater floor, roughly within 8 tiles of the centre
(${GRID / 2}, ${GRID / 2}); the rim sits further out and lava runs downhill.
Make the season harder than "${p.name}" if hazard exceeds ${p.hazardClass}.
The briefing is at most two sentences, in the voice of a field geologist
addressing the station crew. No markdown.`;
}

async function askGemini(seedHex, hazard) {
  const { GoogleGenAI } = await import('@google/genai');
  const ai = new GoogleGenAI({});   // reads GEMINI_API_KEY from the environment
  const res = await ai.models.generateContent({
    model: MODEL,
    contents: promptFor(seedHex, hazard),
    config: {
      responseMimeType: 'application/json',
      responseSchema: RESPONSE_SCHEMA,
      temperature: 1.0,
    },
  });
  return JSON.parse(res.text);
}

/* =========================================================================
 * Caches
 * ========================================================================= */

const scenarioCache = new Map();         // `${seed}:${hazard}` -> entry
const replayCache = new Map();           // sectorId -> record[]
const CACHE_TTL_MS = 10 * 60 * 1000;
const MAX_CACHE = 512;

function cacheGet(key) {
  const hit = scenarioCache.get(key);
  if (!hit) return null;
  if (Date.now() - hit.at > CACHE_TTL_MS) { scenarioCache.delete(key); return null; }
  return hit;
}

function cacheSet(key, value) {
  if (scenarioCache.size >= MAX_CACHE) {
    // Oldest insertion first; Map preserves order, so this is one shift.
    scenarioCache.delete(scenarioCache.keys().next().value);
  }
  scenarioCache.set(key, { ...value, at: Date.now() });
}

const stats = { requests: 0, aiCalls: 0, aiFailures: 0, cacheHits: 0, clamped: 0 };

/* =========================================================================
 * HTTP
 * ========================================================================= */

function send(res, code, body, extra = {}) {
  const json = JSON.stringify(body);
  res.writeHead(code, {
    'content-type': 'application/json; charset=utf-8',
    'access-control-allow-origin': ALLOWED_ORIGIN,
    'access-control-allow-methods': 'GET, POST, OPTIONS',
    'access-control-allow-headers': 'content-type',
    'cache-control': 'no-store',
    'x-content-type-options': 'nosniff',
    ...extra,
  });
  res.end(json);
}

const isHex32 = (s) => /^0x[0-9a-fA-F]{64}$/.test(s);

async function handleScenario(url, res) {
  const seedParam = url.searchParams.get('seed') || '';
  const seed = isHex32(seedParam)
    ? seedParam.toLowerCase()
    : toHex(keccak256(asciiBytes(`CALDERA/DIRECTOR/${seedParam || 'default'}`)));
  const hazard = clampInt(url.searchParams.get('hazard'), [1, 5], 2);

  const key = `${seed}:${hazard}`;
  const hit = cacheGet(key);
  if (hit) {
    stats.cacheHits++;
    return send(res, 200, { ...hit.payload, cached: true });
  }

  const fallback = presetFor(hazard);
  let source = 'preset';
  let raw = fallback;
  let corrections = [];

  if (HAS_KEY) {
    try {
      stats.aiCalls++;
      raw = await askGemini(seed, hazard);
      source = 'gemini';
    } catch (err) {
      stats.aiFailures++;
      // Offline, rate-limited, or the model returned something unparseable.
      // None of those should take the game down.
      console.warn(`[director] gemini unavailable, serving preset: ${err.message}`);
      raw = fallback;
      source = 'preset-fallback';
    }
  }

  let scenario;
  try {
    ({ scenario, corrections } = validateScenario(raw, fallback));
  } catch (err) {
    console.warn(`[director] validation rejected the pack outright: ${err.message}`);
    ({ scenario, corrections } = validateScenario(fallback, fallback));
    source = 'preset-rejected';
  }

  // hazardClass is the caller's, not the model's.
  scenario.hazardClass = hazard;
  scenario.packed = packScenario({
    waveCount: scenario.waveCount, intensity: scenario.intensity,
    ticksPerWave: scenario.ticksPerWave, hazardClass: hazard,
  });

  if (corrections.length) {
    stats.clamped++;
    console.warn(`[director] clamped ${corrections.length} value(s): ${corrections.join(', ')}`);
  }

  const payload = {
    seed, source, scenario,
    clamped: corrections,
    generatedAt: new Date().toISOString(),
    cached: false,
  };
  cacheSet(key, { payload });
  send(res, 200, payload);
}

function handleLeaderboard(url, res) {
  const sector = clampInt(url.searchParams.get('sector'), [0, 2 ** 31], 0);
  const rows = (replayCache.get(sector) || [])
    .slice()
    .sort((a, b) => b.score - a.score)
    .slice(0, 25);
  send(res, 200, { sector, count: rows.length, rows });
}

function readBody(req, limit = 128 * 1024) {
  return new Promise((ok, fail) => {
    let size = 0;
    const chunks = [];
    req.on('data', (c) => {
      size += c.length;
      if (size > limit) { fail(new Error('body too large')); req.destroy(); return; }
      chunks.push(c);
    });
    req.on('end', () => ok(Buffer.concat(chunks).toString('utf8')));
    req.on('error', fail);
  });
}

/**
 * Cache a replay a client has already run.
 *
 * This is a convenience index, not an oracle. The score it stores is the
 * client's claim; only CalderaArena.settleRun can make a score true, and
 * anything here is labelled `unverified` so no caller mistakes it for one.
 */
async function handleReplay(req, res) {
  let body;
  try {
    body = JSON.parse(await readBody(req));
  } catch {
    return send(res, 400, { error: 'invalid JSON body' });
  }

  const sector = clampInt(body.sector, [0, 2 ** 31], 0);
  const actions = Array.isArray(body.actions) ? body.actions.slice(0, MAX_ACTIONS) : [];
  if (!actions.every((a) => Number.isInteger(a) && a >= 0 && a <= 0xffffffff)) {
    return send(res, 400, { error: 'actions must be uint32' });
  }
  if (!isHex32(String(body.stateHash || ''))) {
    return send(res, 400, { error: 'stateHash must be a 32-byte hex string' });
  }

  const record = {
    id: randomUUID(),
    player: safeText(body.player, 42),
    score: clampInt(body.score, [0, 0xffffffff], 0),
    wavesCleared: clampInt(body.wavesCleared, [0, MAX_WAVES], 0),
    stateHash: String(body.stateHash).toLowerCase(),
    actions,
    verified: false,
    at: new Date().toISOString(),
  };

  const list = replayCache.get(sector) || [];
  list.push(record);
  if (list.length > 200) list.shift();
  replayCache.set(sector, list);

  send(res, 201, { ok: true, id: record.id, verified: false,
                   note: 'cached only; on-chain settlement is the source of truth' });
}

const server = createServer(async (req, res) => {
  stats.requests++;
  const url = new URL(req.url, `http://localhost:${PORT}`);

  if (req.method === 'OPTIONS') return send(res, 204, {});

  try {
    if (req.method === 'GET' && url.pathname === '/health') {
      return send(res, 200, {
        ok: true,
        gemini: HAS_KEY ? 'configured' : 'absent (serving deterministic presets)',
        model: HAS_KEY ? MODEL : null,
        presets: PRESETS.length,
        cacheSize: scenarioCache.size,
        stats,
        uptimeSeconds: Math.round(process.uptime()),
      });
    }
    if (req.method === 'GET' && url.pathname === '/scenario') return await handleScenario(url, res);
    if (req.method === 'GET' && url.pathname === '/leaderboard') return handleLeaderboard(url, res);
    if (req.method === 'POST' && url.pathname === '/replay') return await handleReplay(req, res);
    send(res, 404, { error: 'not found', endpoints: ['/health', '/scenario', '/leaderboard', '/replay'] });
  } catch (err) {
    console.error('[director] unhandled:', err);
    send(res, 500, { error: 'internal error' });
  }
});

// Listen only when run directly, so the validation gate can be imported and
// tested without binding a port.
const RUN_DIRECTLY = process.argv[1]
  && import.meta.url === new URL(`file://${process.argv[1]}`).href;

if (RUN_DIRECTLY) {
  server.listen(PORT, () => {
    console.log(`Caldera director listening on http://127.0.0.1:${PORT}`);
    console.log(`  gemini: ${HAS_KEY ? `${MODEL} (key present)` : 'no key — deterministic presets only'}`);
    console.log(`  cors:   ${ALLOWED_ORIGIN}`);
    console.log('  GET /health  GET /scenario?seed=0x..&hazard=3  GET /leaderboard?sector=1  POST /replay');
  });
}

export { validateScenario, PRESETS, BOUNDS, presetFor, server };
