/**
 * Caldera — canonical deterministic simulation kernel.
 *
 * This file is the single source of truth for gameplay math. It is imported
 * verbatim by the browser engine (index.html), by the Node services
 * (indexer/, scripts/) and mirrored bit-for-bit by contracts/CalderaSimLib.sol.
 *
 * ---------------------------------------------------------------------------
 * ARITHMETIC CONTRACT  (read this before touching anything below)
 * ---------------------------------------------------------------------------
 * There is zero IEEE-754 floating point in simulation state. Every value that
 * can reach the state hash is a bounded non-negative integer.
 *
 *   - 32-bit wrapping multiply is `Math.imul(a, b) >>> 0`, which matches
 *     Solidity's `unchecked { uint32 * uint32 }` exactly.
 *   - 32-bit xor/shift use `>>> 0` to re-normalise JS's signed int32 results.
 *   - Division is `udiv()`: unsigned, truncating. Identical to Solidity's `/`
 *     for non-negative operands. We never divide a negative number — values
 *     are biased into the unsigned domain first — so "truncate toward zero"
 *     and "floor" can never disagree.
 *   - Nothing is multiplied past 2^31 outside of `Math.imul`, so no
 *     intermediate silently loses precision through a double.
 *
 * Any divergence from CalderaSimLib.sol is a CI failure, not a rounding
 * difference. scripts/parity-check.mjs proves it over randomised inputs.
 *
 * ---------------------------------------------------------------------------
 * TWO DELIBERATE IMPLEMENTATION DIVERGENCES
 * ---------------------------------------------------------------------------
 * The parity contract is over *values*, not over instruction sequences, so the
 * Solidity side is free to reach the same number by a cheaper route:
 *
 *   1. isqrt — this file uses Newton's method; CalderaSimLib uses
 *      shift-and-subtract, which avoids division. Both return exact
 *      floor(sqrt(n)); testIsqrtMatchesExactly checks them against each other
 *      across the whole input range a board can produce.
 *   2. Lattice and axis tables — Solidity precomputes the 115 lattice nodes
 *      and 32 per-axis weights once per genesis because recomputing them
 *      per sample cost 8M gas. This file recomputes them, because in JS the
 *      whole genesis takes under a millisecond and the straightforward
 *      reading is worth more than the cycles.
 *
 * Everything else is the same algorithm in the same order.
 */

/* ========================================================================== *
 * 0. Board geometry and bounds
 * ========================================================================== */

export const GRID = 32;                 // 32 x 32 playable caldera
export const TILES = GRID * GRID;       // 1024, indexed 0..1023 as y*32+x
export const MAX_ACTIONS = 128;
// The on-chain envelope. CalderaArena.settleRun re-executes the whole replay
// rather than trusting the client, so the worst case has to fit in a block:
// 5 waves x 6 ticks measures at ~20.6M gas. See CalderaSimLib for the
// breakdown; raising either cap means re-measuring.
export const MAX_WAVES = 5;
export const MAX_TICKS = 6;
export const MAX_ACTIVE = 1024;         // active-set ceiling (whole board)
export const SPIRE_COUNT = 8;
export const VENT_COUNT = 5;

export const OP_RAISE_DIKE = 0;
export const OP_CARVE_CHANNEL = 1;
export const OP_PLACE_CONDENSER = 2;
export const OP_LINK_CONDUIT = 3;
export const OP_DETONATE_PLUG = 4;
export const OP_MAX = 4;

export const MAT_SLAG = 1;              // ERC-1155 token ids
export const MAT_CONDENSER = 2;
export const MAT_CONDUIT = 3;

// Per-tile field limits. These are the physical caps invariant_SimDeterminism-
// AndBoundedHeights asserts can never be exceeded.
export const MAX_HEIGHT = 255;
export const MAX_LAVA = 255;
export const MAX_DIKE = 15;
export const MAX_PYLON = 3;
export const MAX_SPIRE_HP = 15;

/* ========================================================================== *
 * 1. Keccak-256 (from scratch, zero dependencies)
 * ========================================================================== *
 * Keccak-f[1600] over BigInt lanes. Rate 136 bytes, 0x01 domain pad. Verified
 * byte-for-byte against `cast keccak` in scripts/parity-check.mjs.
 */

const KECCAK_RC = [
  0x0000000000000001n, 0x0000000000008082n, 0x800000000000808an, 0x8000000080008000n,
  0x000000000000808bn, 0x0000000080000001n, 0x8000000080008081n, 0x8000000000008009n,
  0x000000000000008an, 0x0000000000000088n, 0x0000000080008009n, 0x000000008000000an,
  0x000000008000808bn, 0x800000000000008bn, 0x8000000000008089n, 0x8000000000008003n,
  0x8000000000008002n, 0x8000000000000080n, 0x000000000000800an, 0x800000008000000an,
  0x8000000080008081n, 0x8000000000008080n, 0x0000000080000001n, 0x8000000080008008n
];
const KECCAK_ROT = [
  0, 1, 62, 28, 27, 36, 44, 6, 55, 20, 3, 10, 43, 25,
  39, 41, 45, 15, 21, 8, 18, 2, 61, 56, 14
];
const M64 = (1n << 64n) - 1n;
const rotl64 = (x, n) => n === 0 ? x : ((x << BigInt(n)) | (x >> BigInt(64 - n))) & M64;

function keccakF(st) {
  for (let round = 0; round < 24; round++) {
    const c = new Array(5);
    for (let x = 0; x < 5; x++) c[x] = st[x] ^ st[x + 5] ^ st[x + 10] ^ st[x + 15] ^ st[x + 20];
    for (let x = 0; x < 5; x++) {
      const d = c[(x + 4) % 5] ^ rotl64(c[(x + 1) % 5], 1);
      for (let y = 0; y < 25; y += 5) st[x + y] = (st[x + y] ^ d) & M64;
    }
    const b = new Array(25);
    for (let x = 0; x < 5; x++) {
      for (let y = 0; y < 5; y++) {
        b[y + 5 * ((2 * x + 3 * y) % 5)] = rotl64(st[x + 5 * y], KECCAK_ROT[x + 5 * y]);
      }
    }
    for (let x = 0; x < 5; x++) {
      for (let y = 0; y < 25; y += 5) {
        st[x + y] = (b[x + y] ^ ((~b[(x + 1) % 5 + y]) & M64 & b[(x + 2) % 5 + y])) & M64;
      }
    }
    st[0] = (st[0] ^ KECCAK_RC[round]) & M64;
  }
}

/** keccak256 over raw bytes. @param {Uint8Array} msg @returns {Uint8Array} 32 bytes */
export function keccak256(msg) {
  const RATE = 136;
  const st = new Array(25).fill(0n);
  const padded = new Uint8Array(Math.floor(msg.length / RATE + 1) * RATE);
  padded.set(msg);
  padded[msg.length] = 0x01;
  padded[padded.length - 1] |= 0x80;
  for (let off = 0; off < padded.length; off += RATE) {
    for (let i = 0; i < RATE / 8; i++) {
      let lane = 0n;
      for (let b = 7; b >= 0; b--) lane = (lane << 8n) | BigInt(padded[off + i * 8 + b]);
      st[i] ^= lane;
    }
    keccakF(st);
  }
  const out = new Uint8Array(32);
  for (let i = 0; i < 4; i++) {
    let lane = st[i];
    for (let b = 0; b < 8; b++) { out[i * 8 + b] = Number(lane & 0xffn); lane >>= 8n; }
  }
  return out;
}

export const toHex = (bytes) => '0x' + [...bytes].map((b) => b.toString(16).padStart(2, '0')).join('');
export function fromHex(hex) {
  const s = hex.startsWith('0x') ? hex.slice(2) : hex;
  const out = new Uint8Array(s.length / 2);
  for (let i = 0; i < out.length; i++) out[i] = parseInt(s.substr(i * 2, 2), 16);
  return out;
}

/* ========================================================================== *
 * 2. Integer primitives
 * ========================================================================== */

/** Unsigned truncating division. Mirrors Solidity `/` for non-negative ints. */
const udiv = (a, b) => Math.floor(a / b);
const clampU = (v, lo, hi) => (v < lo ? lo : v > hi ? hi : v);

/** 32-bit integer avalanche. Mirrors CalderaSimLib.mix32 under `unchecked`. */
export function mix32(x) {
  x = x >>> 0;
  x = (x ^ (x >>> 15)) >>> 0;
  x = Math.imul(x, 0x2545f491) >>> 0;
  x = (x ^ (x >>> 13)) >>> 0;
  x = Math.imul(x, 0x3c6ef372) >>> 0;
  x = (x ^ (x >>> 16)) >>> 0;
  return x;
}

/** xorshift32. Never seeded with 0 (its fixed point). */
export function xorshift32(x) {
  x = x >>> 0;
  x = (x ^ (x << 13)) >>> 0;
  x = (x ^ (x >>> 17)) >>> 0;
  x = (x ^ (x << 5)) >>> 0;
  return x;
}

/** Integer square root (Newton). Exact for the 0..2^20 inputs we feed it. */
export function isqrt(n) {
  if (n === 0) return 0;
  let x = n, y = udiv(x + 1, 2);
  while (y < x) { x = y; y = udiv(x + udiv(n, x), 2); }
  return x;
}

/* ========================================================================== *
 * 3. Action encoding — 4 bytes per player action
 * ========================================================================== *
 *   bits  0..9   tile index      0..1023
 *   bits 10..13  opcode          0..4
 *   bits 14..23  param           0..1023
 *   bits 24..31  wave index      0..255 (waves past waveCount are ignored)
 */

export function packAction({tile, op, param = 0, wave = 0}) {
  return (((wave & 0xff) << 24) | ((param & 0x3ff) << 14) | ((op & 0xf) << 10) | (tile & 0x3ff)) >>> 0;
}
export function unpackAction(a) {
  a = a >>> 0;
  return {tile: a & 0x3ff, op: (a >>> 10) & 0xf, param: (a >>> 14) & 0x3ff, wave: (a >>> 24) & 0xff};
}

/* ========================================================================== *
 * 4. Scenario packing
 * ========================================================================== *
 *   bits  0..7   waveCount     1..6
 *   bits  8..15  intensity     1..5
 *   bits 16..23  ticksPerWave  1..8
 *   bits 24..31  hazardClass   1..5
 */

export function packScenario({waveCount, intensity, ticksPerWave, hazardClass}) {
  return (((hazardClass & 0xff) << 24) | ((ticksPerWave & 0xff) << 16)
        | ((intensity & 0xff) << 8) | (waveCount & 0xff)) >>> 0;
}
export function unpackScenario(s) {
  s = s >>> 0;
  return {
    waveCount: clampU(s & 0xff, 1, MAX_WAVES),
    intensity: clampU((s >>> 8) & 0xff, 1, 5),
    ticksPerWave: clampU((s >>> 16) & 0xff, 1, MAX_TICKS),
    hazardClass: clampU((s >>> 24) & 0xff, 1, 5)
  };
}

/* ========================================================================== *
 * 5. Terrain genesis — integer value noise, no floats
 * ========================================================================== */

/** Lattice sample for octave `oct` at grid node (gx, gy). Returns 0..255. */
function latticeValue(seed32, oct, gx, gy) {
  let h = seed32 >>> 0;
  h = (h ^ Math.imul(gx + 0x100, 0x9e3779b1)) >>> 0;
  h = (h ^ Math.imul(gy + 0x200, 0x85ebca77)) >>> 0;
  h = (h ^ Math.imul(oct + 0x300, 0xc2b2ae3d)) >>> 0;
  return mix32(h) & 0xff;
}

/**
 * Smoothstep in 8.8 fixed point: returns 0..256 for w in 0..256.
 * w^2 * (3*256 - 2*w) / 256^2  — exact integer, max intermediate ~5.0e7.
 */
function smooth256(w) {
  return udiv(w * w * (768 - 2 * w), 65536);
}

/** One octave of bilinear-interpolated value noise. cell is a power of two. */
function octave(seed32, oct, x, y, cell) {
  const gx = udiv(x, cell), gy = udiv(y, cell);
  const fx = x - gx * cell, fy = y - gy * cell;
  const wx = smooth256(udiv(fx * 256, cell));
  const wy = smooth256(udiv(fy * 256, cell));
  const v00 = latticeValue(seed32, oct, gx, gy);
  const v10 = latticeValue(seed32, oct, gx + 1, gy);
  const v01 = latticeValue(seed32, oct, gx, gy + 1);
  const v11 = latticeValue(seed32, oct, gx + 1, gy + 1);
  const top = udiv(v00 * (256 - wx) + v10 * wx, 256);
  const bot = udiv(v01 * (256 - wx) + v11 * wx, 256);
  return udiv(top * (256 - wy) + bot * wy, 256);
}

/** |2*c - 31| — doubled distance from board centre, always non-negative. */
const adx = (c) => (2 * c >= 31 ? 2 * c - 31 : 31 - 2 * c);

/** Radial caldera profile at doubled-radius r (0..44). Returns 0..255. */
function calderaProfile(r) {
  if (r < 10) return 62 + r * 4;              //  62..98   crater floor
  if (r < 22) return 102 + (r - 10) * 9;      // 102..210  inner wall
  if (r < 34) return 210 - (r - 22) * 11;     // 210..  78 outer flank
  const fall = (r - 34) * 8;                  //  78..  0  ash shelf into sea
  return fall >= 78 ? 0 : 78 - fall;
}

/** 32-bit seed derived from a bytes32 map seed. Never 0. */
export function seedToU32(seedBytes) {
  const h = keccak256(concatBytes(seedBytes, asciiBytes('CALDERA')));
  const v = ((h[0] << 24) | (h[1] << 16) | (h[2] << 8) | h[3]) >>> 0;
  return v === 0 ? 0x9e3779b9 : v;
}

/**
 * Generate the immutable starting terrain for a map seed.
 * Returns { height, vent, spireTile, spireHp } — the same arrays
 * CalderaSimLib.genesis() produces on-chain.
 */
export function genesis(seedBytes) {
  const s = seedToU32(seedBytes);
  const height = new Uint8Array(TILES);

  for (let y = 0; y < GRID; y++) {
    for (let x = 0; x < GRID; x++) {
      const o16 = octave(s, 0, x, y, 16);
      const o8 = octave(s, 1, x, y, 8);
      const o4 = octave(s, 2, x, y, 4);
      const noise = udiv(o16 * 4 + o8 * 2 + o4, 7);   // 0..255

      const r = isqrt(adx(x) * adx(x) + adx(y) * adx(y));   // 0..43
      const shape = calderaProfile(r);

      // Subtract only where the result stays non-negative: `uint256` in
      // Solidity would revert on underflow, and leaning on a later clamp to
      // paper over that is exactly the kind of difference parity-check exists
      // to catch. Both runtimes take the same branch here.
      const raw = shape + udiv(noise, 3);
      const v = raw > 42 ? raw - 42 : 0;
      height[y * GRID + x] = v > MAX_HEIGHT ? MAX_HEIGHT : v;
    }
  }

  // Vents: deterministic positions on the crater floor (radius < 9).
  const vent = new Uint8Array(TILES);
  const ventTiles = [];
  let rng = xorshift32(s ^ 0x5eed1234);
  for (let i = 0; i < VENT_COUNT; i++) {
    let tile = 0;
    for (let tries = 0; tries < 64; tries++) {
      rng = xorshift32(rng);
      const x = 8 + (rng % 16), y = 8 + (udiv(rng, 16) % 16);
      tile = y * GRID + x;
      if (isqrt(adx(x) * adx(x) + adx(y) * adx(y)) < 9 && vent[tile] === 0) break;
    }
    vent[tile] = 1;
    ventTiles.push(tile);
  }

  // Spires: ancient relay towers standing on the crater floor and inner wall
  // (doubled radius 8..20). They sit *inside* the bowl, downhill of the vents,
  // so a rising lava lake reaches them unless the player intervenes.
  const spireTile = new Uint16Array(SPIRE_COUNT);
  const spireHp = new Uint8Array(SPIRE_COUNT);
  for (let i = 0; i < SPIRE_COUNT; i++) {
    let tile = 0;
    for (let tries = 0; tries < 64; tries++) {
      rng = xorshift32(rng);
      const x = rng % GRID, y = udiv(rng, GRID) % GRID;
      const r = isqrt(adx(x) * adx(x) + adx(y) * adx(y));
      tile = y * GRID + x;
      let clash = 0;
      for (let j = 0; j < i; j++) if (spireTile[j] === tile) clash = 1;
      if (r >= 8 && r <= 20 && vent[tile] === 0 && clash === 0) break;
    }
    spireTile[i] = tile;
    spireHp[i] = MAX_SPIRE_HP;
  }

  return {height, vent, spireTile, spireHp, seed32: s, ventTiles};
}

/* ========================================================================== *
 * 6. State hash — canonical serialisation
 * ========================================================================== *
 * Per tile, one uint32:
 *   bits  0..7  height | 8..15 lava | 16..19 dike | 20..23 pylon
 *   bits 24..27 spireHp | 28 conduit | 29 vent | 30 channel
 * Eight tiles per uint256 word, most-significant slot first: 128 words.
 * Trailer: uint32 score || uint16 wavesCleared || uint32 lavaTotal.
 */

function tileWord(st, t) {
  return (
    (st.height[t]) |
    (st.lava[t] << 8) |
    (st.dike[t] << 16) |
    (st.pylon[t] << 20) |
    (st.spireHpAt[t] << 24) |
    (st.conduit[t] ? 0x10000000 : 0) |
    (st.vent[t] ? 0x20000000 : 0) |
    (st.channel[t] ? 0x40000000 : 0)
  ) >>> 0;
}

export function serializeState(st, score, wavesCleared, lavaTotal) {
  const buf = new Uint8Array(128 * 32 + 10);
  for (let w = 0; w < 128; w++) {
    for (let j = 0; j < 8; j++) {
      const v = tileWord(st, w * 8 + j);
      const o = w * 32 + j * 4;
      buf[o] = (v >>> 24) & 0xff; buf[o + 1] = (v >>> 16) & 0xff;
      buf[o + 2] = (v >>> 8) & 0xff; buf[o + 3] = v & 0xff;
    }
  }
  let o = 128 * 32;
  buf[o++] = (score >>> 24) & 0xff; buf[o++] = (score >>> 16) & 0xff;
  buf[o++] = (score >>> 8) & 0xff;  buf[o++] = score & 0xff;
  buf[o++] = (wavesCleared >>> 8) & 0xff; buf[o++] = wavesCleared & 0xff;
  buf[o++] = (lavaTotal >>> 24) & 0xff; buf[o++] = (lavaTotal >>> 16) & 0xff;
  buf[o++] = (lavaTotal >>> 8) & 0xff;  buf[o++] = lavaTotal & 0xff;
  return buf;
}

export const stateHash = (st, score, wavesCleared, lavaTotal) =>
  toHex(keccak256(serializeState(st, score, wavesCleared, lavaTotal)));

/* ========================================================================== *
 * 7. The simulation
 * ========================================================================== */

/**
 * The board as it stands at genesis: terrain laid down, spires at full
 * integrity, nothing molten yet. Exported because the client needs to draw
 * the build phase before any wave has run, and reimplementing this there
 * would put a second copy of the initial-state rules in the codebase.
 */
export function blankState(gen) {
  const spireHpAt = new Uint8Array(TILES);
  for (let i = 0; i < SPIRE_COUNT; i++) spireHpAt[gen.spireTile[i]] = MAX_SPIRE_HP;
  return {
    height: Uint8Array.from(gen.height),
    lava: new Uint8Array(TILES),
    dike: new Uint8Array(TILES),
    pylon: new Uint8Array(TILES),
    conduit: new Uint8Array(TILES),
    channel: new Uint8Array(TILES),
    vent: Uint8Array.from(gen.vent),
    spireHpAt,
    spireTile: Uint16Array.from(gen.spireTile)
  };
}

/** Surface level a lava parcel sees: bedrock + reinforcement + standing lava. */
const levelAt = (st, t) => st.height[t] + st.dike[t] * 4 + st.lava[t];

/**
 * One lava step. Double-buffered: every transfer is computed against the
 * *start-of-tick* lava field, so the result does not depend on iteration
 * order. Each wet tile sheds to its single steepest orthogonal neighbour,
 * ties broken N, E, S, W.
 */
function lavaStep(st, active, activeLen, delta, scratch) {
  delta.fill(0);
  let conduitFlow = 0;

  for (let i = 0; i < activeLen; i++) {
    const t = active[i];
    const lv = st.lava[t];
    if (lv === 0) continue;
    const here = levelAt(st, t);

    // Steepest descent over N, E, S, W.
    const x = t % GRID, y = udiv(t, GRID);
    let bestT = -1, bestLevel = here;
    if (y > 0)        { const n = t - GRID; const l = levelAt(st, n); if (l < bestLevel) { bestLevel = l; bestT = n; } }
    if (x < GRID - 1) { const n = t + 1;    const l = levelAt(st, n); if (l < bestLevel) { bestLevel = l; bestT = n; } }
    if (y < GRID - 1) { const n = t + GRID; const l = levelAt(st, n); if (l < bestLevel) { bestLevel = l; bestT = n; } }
    if (x > 0)        { const n = t - 1;    const l = levelAt(st, n); if (l < bestLevel) { bestLevel = l; bestT = n; } }
    if (bestT < 0) continue;

    // Move half the head, never more than is actually there.
    let move = udiv(here - bestLevel, 2);
    if (move > lv) move = lv;
    if (move === 0) continue;

    delta[t] -= move;
    delta[bestT] += move;
    if (st.conduit[bestT]) conduitFlow += move;
  }

  for (let i = 0; i < activeLen; i++) {
    const t = active[i];
    if (delta[t] !== 0) { st.lava[t] = clampU(st.lava[t] + delta[t], 0, MAX_LAVA); delta[t] = 0; }
  }
  // Neighbours that received lava but were not themselves active this tick.
  for (let i = 0; i < activeLen; i++) {
    const t = active[i];
    const x = t % GRID, y = udiv(t, GRID);
    if (y > 0 && delta[t - GRID] !== 0)        { st.lava[t - GRID] = clampU(st.lava[t - GRID] + delta[t - GRID], 0, MAX_LAVA); delta[t - GRID] = 0; }
    if (x < GRID - 1 && delta[t + 1] !== 0)    { st.lava[t + 1] = clampU(st.lava[t + 1] + delta[t + 1], 0, MAX_LAVA); delta[t + 1] = 0; }
    if (y < GRID - 1 && delta[t + GRID] !== 0) { st.lava[t + GRID] = clampU(st.lava[t + GRID] + delta[t + GRID], 0, MAX_LAVA); delta[t + GRID] = 0; }
    if (x > 0 && delta[t - 1] !== 0)           { st.lava[t - 1] = clampU(st.lava[t - 1] + delta[t - 1], 0, MAX_LAVA); delta[t - 1] = 0; }
  }
  scratch.conduitFlow = conduitFlow;
}

/** Cooling: pylons solidify adjacent lava into permanent rock. */
function coolStep(st, active, activeLen) {
  let solidified = 0;
  for (let i = 0; i < activeLen; i++) {
    const t = active[i];
    if (st.lava[t] === 0) continue;

    // Chill = own pylon plus orthogonal pylons, each worth its level.
    const x = t % GRID, y = udiv(t, GRID);
    let chill = st.pylon[t] * 3;
    if (y > 0) chill += st.pylon[t - GRID];
    if (x < GRID - 1) chill += st.pylon[t + 1];
    if (y < GRID - 1) chill += st.pylon[t + GRID];
    if (x > 0) chill += st.pylon[t - 1];

    // Thin flows crust over on their own; chilled flows freeze outright.
    const freeze = clampU(1 + chill, 0, st.lava[t]);
    if (freeze === 0) continue;
    st.lava[t] -= freeze;
    const h = st.height[t] + freeze;
    st.height[t] = h > MAX_HEIGHT ? MAX_HEIGHT : h;
    solidified += freeze;
  }
  return solidified;
}

/** Rebuild the active set: every wet tile plus its orthogonal halo. */
function rebuildActive(st, active, activeLen, next, mask) {
  let n = 0;
  const push = (t) => {
    if (n >= MAX_ACTIVE) return;
    const w = udiv(t, 32), b = t % 32;
    if ((mask[w] >>> b) & 1) return;
    mask[w] = (mask[w] | (1 << b)) >>> 0;
    next[n++] = t;
  };
  for (let i = 0; i < activeLen; i++) {
    const t = active[i];
    if (st.lava[t] === 0) continue;
    const x = t % GRID, y = udiv(t, GRID);
    push(t);
    if (y > 0) push(t - GRID);
    if (x < GRID - 1) push(t + 1);
    if (y < GRID - 1) push(t + GRID);
    if (x > 0) push(t - 1);
  }
  return n;
}

/**
 * Run a full replay.
 *
 * @param {Uint8Array} seedBytes  32-byte map seed
 * @param {number} scenarioPacked packScenario(...)
 * @param {number[]} actions      packed uint32 actions, applied in list order
 * @param {object}  [opts]        { onTick } — observer only, cannot affect state
 * @returns {{score,wavesCleared,stateHash,monumentMask,cost,lavaTotal,state}}
 */
export function simulate(seedBytes, scenarioPacked, actions, opts = {}) {
  const sc = unpackScenario(scenarioPacked);
  const gen = genesis(seedBytes);
  const st = blankState(gen);

  if (actions.length > MAX_ACTIONS) throw new Error('MaxActionsExceeded');
  for (const a of actions) {
    const {tile, op} = unpackAction(a);
    if (tile >= TILES) throw new Error('TileOutOfBounds');
    if (op > OP_MAX) throw new Error('InvalidActionOpcode');
  }

  const cost = {slag: 0, condenser: 0, conduit: 0};
  const active = new Uint16Array(MAX_ACTIVE);
  const nextActive = new Uint16Array(MAX_ACTIVE);
  const delta = new Int32Array(TILES);
  const mask = new Uint32Array(32);
  const scratch = {conduitFlow: 0};

  let rng = xorshift32(gen.seed32 ^ 0x0ca1de7a);
  let score = 0;
  let wavesCleared = 0;
  let cursor = 0;
  let activeLen = 0;

  for (let wave = 0; wave < sc.waveCount; wave++) {
    /* ---- Build phase: consume every action scheduled at or before `wave` -- */
    while (cursor < actions.length) {
      const {tile, op, param, wave: aw} = unpackAction(actions[cursor]);
      if (aw > wave) break;
      cursor++;
      if (op === OP_RAISE_DIKE) {
        st.dike[tile] = clampU(st.dike[tile] + 1, 0, MAX_DIKE);
        cost.slag += 1;
      } else if (op === OP_CARVE_CHANNEL) {
        const depth = 2 + (param & 3);
        st.height[tile] = st.height[tile] > depth ? st.height[tile] - depth : 0;
        st.channel[tile] = 1;
        cost.slag += 1;
      } else if (op === OP_PLACE_CONDENSER) {
        st.pylon[tile] = clampU(st.pylon[tile] + 1, 0, MAX_PYLON);
        cost.condenser += 1;
      } else if (op === OP_LINK_CONDUIT) {
        st.conduit[tile] = 1;
        cost.conduit += 1;
      } else if (op === OP_DETONATE_PLUG) {
        // Uncorks a vent: one violent dump, then that vent is spent.
        if (st.vent[tile] === 1) {
          st.vent[tile] = 0;
          st.lava[tile] = clampU(st.lava[tile] + 90 + sc.intensity * 12, 0, MAX_LAVA);
        }
        cost.conduit += 1;
      }
      if (opts.onAction) opts.onAction(wave, actions[cursor - 1], st);
    }

    /* ---- Eruption phase ---------------------------------------------------- */
    let waveSolidified = 0, waveConduit = 0;
    for (let tick = 0; tick < sc.ticksPerWave; tick++) {
      // Vents emit. Amount is deterministic per (wave, tick, vent).
      for (let v = 0; v < gen.ventTiles.length; v++) {
        const t = gen.ventTiles[v];
        if (st.vent[t] === 0) continue;
        rng = xorshift32(rng);
        const gush = 10 + sc.intensity * 14 + (rng % 11);
        st.lava[t] = clampU(st.lava[t] + gush, 0, MAX_LAVA);
        // A fresh vent is always active.
        const w = udiv(t, 32), b = t % 32;
        if (((mask[w] >>> b) & 1) === 0 && activeLen < MAX_ACTIVE) {
          mask[w] = (mask[w] | (1 << b)) >>> 0;
          active[activeLen++] = t;
        }
      }

      lavaStep(st, active, activeLen, delta, scratch);
      waveConduit += scratch.conduitFlow;
      waveSolidified += coolStep(st, active, activeLen);

      // Spires take damage from lava standing on them.
      for (let i = 0; i < SPIRE_COUNT; i++) {
        const t = st.spireTile[i];
        if (st.spireHpAt[t] === 0) continue;
        const lv = st.lava[t];
        if (lv === 0) continue;
        const dmg = 1 + udiv(lv, 32);
        st.spireHpAt[t] = st.spireHpAt[t] > dmg ? st.spireHpAt[t] - dmg : 0;
      }

      mask.fill(0);
      activeLen = rebuildActive(st, active, activeLen, nextActive, mask);
      active.set(nextActive.subarray(0, activeLen));

      if (opts.onTick) opts.onTick(wave, tick, st);
    }

    /* ---- Wave settlement --------------------------------------------------- */
    let alive = 0;
    for (let i = 0; i < SPIRE_COUNT; i++) if (st.spireHpAt[st.spireTile[i]] > 0) alive++;

    score += alive * 120;                       // standing relay spires
    score += udiv(waveConduit * 3, 2);          // lava steered into conduits
    score += udiv(waveSolidified, 4);           // new land reclaimed
    if (score > 0xffffffff) score = 0xffffffff;

    if (alive === 0) break;                     // caldera lost
    wavesCleared++;
  }

  /* ---- Final tally --------------------------------------------------------- */
  let lavaTotal = 0;
  for (let t = 0; t < TILES; t++) lavaTotal += st.lava[t];

  const monumentMask = [0n, 0n, 0n, 0n];
  for (let i = 0; i < SPIRE_COUNT; i++) {
    const t = st.spireTile[i];
    if (st.spireHpAt[t] > 0) {
      monumentMask[udiv(t, 256)] |= 1n << BigInt(t % 256);
    }
  }

  return {
    score, wavesCleared, lavaTotal, cost, monumentMask,
    stateHash: stateHash(st, score, wavesCleared, lavaTotal),
    state: st, genesis: gen, scenario: sc
  };
}

/* ========================================================================== *
 * 8. Small helpers shared with the services
 * ========================================================================== */

export function concatBytes(...parts) {
  let n = 0; for (const p of parts) n += p.length;
  const out = new Uint8Array(n);
  let o = 0; for (const p of parts) { out.set(p, o); o += p.length; }
  return out;
}
export const asciiBytes = (s) => Uint8Array.from([...s].map((c) => c.charCodeAt(0)));
export function u32Bytes(v) {
  return Uint8Array.from([(v >>> 24) & 0xff, (v >>> 16) & 0xff, (v >>> 8) & 0xff, v & 0xff]);
}

/** keccak256(abi.encodePacked(address, uint256, uint32[], bytes32)) — the commit hash. */
export function commitHash(playerHex, sectorId, actions, saltHex) {
  const addr = fromHex(playerHex);
  const sid = new Uint8Array(32);
  let v = BigInt(sectorId);
  for (let i = 31; i >= 0; i--) { sid[i] = Number(v & 0xffn); v >>= 8n; }
  const acts = new Uint8Array(actions.length * 4);
  actions.forEach((a, i) => acts.set(u32Bytes(a), i * 4));
  return toHex(keccak256(concatBytes(addr, sid, acts, fromHex(saltHex))));
}
