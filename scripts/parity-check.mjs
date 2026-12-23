#!/usr/bin/env node
/**
 * Cross-runtime anti-desync gate.
 *
 * Caldera's whole premise is that one set of rules executes identically in
 * three places: the browser, Node, and the EVM. Nothing enforces that by
 * construction — `caldera-sim.mjs` and `CalderaSimLib.sol` are two separate
 * implementations in two languages with different integer semantics. This
 * script is what keeps them honest.
 *
 * It generates randomised multi-wave replays, runs each through the Node
 * kernel, writes the cases and their expected bytes32 hashes to a fixture,
 * and then has Foundry replay the same cases on the EVM and assert the same
 * hashes. Any single-bit divergence fails CI.
 *
 *   node scripts/parity-check.mjs [--cases 64] [--seed 1]
 *                                  [--out path] [--generate-only]
 *
 * `--out` writes the generated cases somewhere other than the committed
 * fixture. CI uses it to cross-check a fresh batch on every run without
 * overwriting the fixture that pins a known-good build's hashes.
 *
 * A mismatch almost always means one of two things: floating-point crept
 * into the JS (use BigInt or Math.imul / >>> 0), or a Solidity `unchecked`
 * block wrapped where JS clamped.
 */

import { writeFileSync, mkdirSync, existsSync } from 'node:fs';
import { execFileSync } from 'node:child_process';
import { join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

import {
  GRID, TILES, MAX_ACTIONS, MAX_WAVES, MAX_TICKS, OP_MAX,
  simulate, packAction, packScenario, keccak256, asciiBytes, u32Bytes, toHex,
} from '../sim/caldera-sim.mjs';

const ROOT = resolve(fileURLToPath(new URL('..', import.meta.url)));
const FIXTURE_DIR = join(ROOT, 'test', 'fixtures');
const DEFAULT_FIXTURE = join(FIXTURE_DIR, 'parity.json');

const argv = process.argv.slice(2);
const flag = (name, dflt) => {
  const i = argv.indexOf(name);
  return i === -1 ? dflt : argv[i + 1];
};
const CASES = Number(flag('--cases', 64));
const SEED = Number(flag('--seed', 1));
const GENERATE_ONLY = argv.includes('--generate-only');
const FIXTURE = flag('--out', null)
  ? resolve(ROOT, flag('--out', null))
  : DEFAULT_FIXTURE;

/* -------------------------------------------------------------------------
 * A deterministic generator, so a CI failure is reproducible from its seed
 * alone. Math.random() would make every red build a different red build.
 * ---------------------------------------------------------------------- */
function rng(state) {
  let x = state >>> 0 || 0x9e3779b9;
  return () => {
    x ^= x << 13; x >>>= 0;
    x ^= x >>> 17;
    x ^= x << 5; x >>>= 0;
    return x >>> 0;
  };
}

function buildCase(next, i) {
  const seed = keccak256(asciiBytes(`CALDERA/PARITY/${SEED}/${i}`));

  const waveCount = 1 + (next() % MAX_WAVES);
  const ticksPerWave = 1 + (next() % MAX_TICKS);
  const intensity = 1 + (next() % 5);
  const hazardClass = 1 + (next() % 5);
  const scenario = packScenario({ waveCount, intensity, ticksPerWave, hazardClass });

  // Bias toward logs that actually do something: an empty log exercises the
  // terrain and lava rules but never the action decoder.
  const n = next() % (MAX_ACTIONS > 24 ? 24 : MAX_ACTIONS);
  const actions = [];
  for (let k = 0; k < n; k++) {
    actions.push(packAction({
      tile: next() % TILES,
      op: next() % (OP_MAX + 1),
      param: next() % 1024,
      wave: next() % waveCount,
    }));
  }

  const out = simulate(seed, scenario, actions);
  return {
    name: `parity-${SEED}-${i}`,
    seed: toHex(seed),
    scenario,
    actions,
    score: out.score,
    wavesCleared: out.wavesCleared,
    lavaTotal: out.lavaTotal,
    costSlag: out.cost.slag,
    costCondenser: out.cost.condenser,
    costConduit: out.cost.conduit,
    stateHash: out.stateHash,
  };
}

function generate() {
  const next = rng(SEED * 0x9e3779b1);
  const cases = [];
  const t0 = performance.now();
  for (let i = 0; i < CASES; i++) cases.push(buildCase(next, i));
  const ms = performance.now() - t0;

  if (!existsSync(FIXTURE_DIR)) mkdirSync(FIXTURE_DIR, { recursive: true });
  // Foundry's vm.parseJson wants a stable shape; arrays of objects with
  // identical keys decode cleanly into a struct[].
  writeFileSync(FIXTURE, JSON.stringify({ generator: SEED, cases }, null, 1) + '\n');

  const distinct = new Set(cases.map((c) => c.stateHash)).size;
  console.log(`generated ${cases.length} cases in ${ms.toFixed(0)}ms`);
  console.log(`  distinct state hashes: ${distinct}/${cases.length}`);
  console.log(`  total actions: ${cases.reduce((a, c) => a + c.actions.length, 0)}`);
  console.log(`  fixture: ${FIXTURE}`);
  if (FIXTURE !== DEFAULT_FIXTURE) {
    console.log(`  (committed fixture at ${DEFAULT_FIXTURE} left untouched)`);
  }

  if (distinct < cases.length * 0.9) {
    console.error(`\nFAIL: ${cases.length - distinct} cases collide on the same hash.`);
    console.error('A hash that does not vary with its inputs cannot detect a desync.');
    process.exit(1);
  }

  // Self-check: the Node kernel must agree with itself before asking the EVM.
  for (const c of cases.slice(0, 8)) {
    const again = simulate(
      Uint8Array.from(c.seed.slice(2).match(/../g).map((h) => parseInt(h, 16))),
      c.scenario, c.actions);
    if (again.stateHash !== c.stateHash) {
      console.error(`\nFAIL: ${c.name} is not reproducible within Node itself.`);
      process.exit(1);
    }
  }
  console.log('  node self-consistency: ok');
  return cases;
}

function runForge() {
  const bin = process.env.FORGE_BIN || 'forge';
  console.log(`\nreplaying the same cases on the EVM (${bin} test --match-contract ParityFixture)`);
  try {
    const out = execFileSync(
      bin,
      ['test', '--match-contract', 'ParityFixture', '-vv'],
      {
        cwd: ROOT, encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'],
        maxBuffer: 64 * 1024 * 1024,
        // The Solidity runner reads whichever fixture this invocation wrote.
        env: { ...process.env, CALDERA_PARITY_FIXTURE: FIXTURE },
      },
    );
    const tail = out.trim().split('\n').slice(-14).join('\n');
    console.log(tail);
    console.log('\nPARITY OK — Node and the EVM agree on every case.');
  } catch (e) {
    const text = (e.stdout || '') + (e.stderr || '');
    console.error(text.trim().split('\n').slice(-45).join('\n'));
    console.error('\nPARITY FAILED — the Node kernel and CalderaSimLib have diverged.');
    console.error('Check for floating-point division or an unmasked 32-bit wrap in the JS,');
    console.error('or an `unchecked` block in Solidity that wraps where JS clamps.');
    process.exit(1);
  }
}

const cases = generate();
if (!GENERATE_ONLY) runForge();
