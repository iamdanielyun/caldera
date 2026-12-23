// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/**
 * @title  CalderaSimLib
 * @notice Bit-exact Solidity mirror of sim/caldera-sim.mjs.
 *
 * @dev    This library and the JavaScript kernel are one algorithm written
 *         twice. Every statement below has a counterpart in the .mjs file and
 *         the two must agree on the final `bytes32` state hash for *every*
 *         input, not merely for the ones anyone thought to test.
 *
 *         Rules that keep them in step:
 *
 *         - All simulation arithmetic is unsigned. Nothing subtracts past
 *           zero, so `uint256` never underflows and JS never produces a
 *           negative that a clamp would quietly absorb.
 *         - 32-bit mixing runs inside `unchecked` so `uint32 * uint32` wraps
 *           mod 2^32, which is precisely what `Math.imul` does.
 *         - Division is unsigned and truncating on both sides. Since no
 *           operand is ever negative, "floor" and "toward zero" coincide.
 *         - Iteration order is fixed everywhere it could matter: neighbours
 *           are always visited N, E, S, W, and lava transfers are computed
 *           against the start-of-tick field and applied afterwards, so the
 *           result does not depend on the order tiles happen to be stored in.
 *
 *         scripts/parity-check.mjs drives randomised replays through both
 *         runtimes and fails CI on the first differing hash.
 */
library CalderaSimLib {
    /* ---------------------------------------------------------------- *
     * Board geometry and bounds — mirrors section 0 of caldera-sim.mjs
     * ---------------------------------------------------------------- */

    uint256 internal constant GRID = 32;
    uint256 internal constant TILES = 1024;
    uint256 internal constant MAX_ACTIONS = 128;
    /**
     * @dev The on-chain envelope.
     *
     *      `settleRun` re-executes the entire replay rather than trusting the
     *      client, so the worst-case scenario has to fit in a block. Measured
     *      on Foundry 1.11 with via-IR and the optimiser at 200 runs:
     *
     *        genesis only                        ~3.6M
     *        1 wave  x 1 tick,   0 actions        3.8M
     *        1 wave  x 6 ticks,  0 actions        5.0M
     *        5 waves x 6 ticks,  0 actions       21.0M
     *        5 waves x 6 ticks, 128 actions      20.6M
     *
     *      Note the last two: the action log is effectively free, and a
     *      heavily fortified board is *cheaper* than an empty one, because
     *      dikes and condensers stop lava spreading and the active set the
     *      tick loop walks stays small. Cost tracks the wetted area, not the
     *      player's input.
     *
     *      Capping at 5 x 6 keeps the worst case inside a 30M block with
     *      roughly 8M to spare for the ERC-1155 burns, the ERC-721 record
     *      update and event emission. Raising either cap means re-measuring:
     *      per-tick cost grows as the lava front widens.
     */
    uint256 internal constant MAX_WAVES = 5;
    uint256 internal constant MAX_TICKS = 6;
    uint256 internal constant MAX_ACTIVE = 1024;
    uint256 internal constant SPIRE_COUNT = 8;
    uint256 internal constant VENT_COUNT = 5;

    uint8 internal constant OP_RAISE_DIKE = 0;
    uint8 internal constant OP_CARVE_CHANNEL = 1;
    uint8 internal constant OP_PLACE_CONDENSER = 2;
    uint8 internal constant OP_LINK_CONDUIT = 3;
    uint8 internal constant OP_DETONATE_PLUG = 4;
    uint8 internal constant OP_MAX = 4;

    uint256 internal constant MAX_HEIGHT = 255;
    uint256 internal constant MAX_LAVA = 255;
    uint256 internal constant MAX_DIKE = 15;
    uint256 internal constant MAX_PYLON = 3;
    uint256 internal constant MAX_SPIRE_HP = 15;

    uint8 internal constant FLAG_CONDUIT = 1;
    uint8 internal constant FLAG_VENT = 2;
    uint8 internal constant FLAG_CHANNEL = 4;

    /* ---------------------------------------------------------------- *
     * Errors — surfaced verbatim by CalderaArena.settleRun
     * ---------------------------------------------------------------- */

    error InvalidActionOpcode(uint8 op);
    error TileOutOfBounds(uint16 tile);
    error MaxActionsExceeded();
    error InvalidSampleStep(uint256 step);

    /* ---------------------------------------------------------------- *
     * Types
     * ---------------------------------------------------------------- */

    /**
     * @dev One `uint256` per tile. The low 32 bits are *exactly* the canonical
     *      serialisation word defined in section 6 of caldera-sim.mjs, so
     *      hashing the board is a mask-and-pack rather than a re-encode. The
     *      high half holds per-tick scratch that never reaches the hash.
     *
     *        bits  0.. 7  height    0..255
     *        bits  8..15  lava      0..255
     *        bits 16..19  dike      0..15
     *        bits 20..23  pylon     0..15
     *        bits 24..27  spireHp   0..15
     *        bit     28   conduit
     *        bit     29   vent
     *        bit     30   channel
     *        bits 32..47  inflow    scratch, cleared every tick
     *        bits 48..63  outflow   scratch, cleared every tick
     *
     *      Five separate `uint8[1024]` arrays cost five bounds-checked memory
     *      reads per neighbour probe; one word costs one.
     */
    struct Board {
        uint256[1024] cell;
        uint16[8] spireTile;
        uint16[5] ventTiles;
    }

    uint256 private constant M_HEIGHT = 0xff;
    uint256 private constant M_LAVA = 0xff << 8;
    uint256 private constant M_DIKE = 0xf << 16;
    uint256 private constant M_PYLON = 0xf << 20;
    uint256 private constant M_SPIRE = 0xf << 24;
    uint256 private constant B_CONDUIT = 1 << 28;
    uint256 private constant B_VENT = 1 << 29;
    uint256 private constant B_CHANNEL = 1 << 30;
    uint256 private constant M_IN = 0xffff << 32;
    uint256 private constant M_OUT = 0xffff << 48;
    uint256 private constant M_STATE = 0xffffffff;

    /**
     * @dev Raw access to the cell array.
     *
     *      Solidity bounds-checks every `b.cell[t]`, and the inner loop
     *      performs about thirty of them per tile per tick — probing four
     *      neighbours for height, lava, dike and pylon, then settling each.
     *      Those checks, not the arithmetic, dominated the gas.
     *
     *      Safety: every index reaching these helpers is either `y * GRID + x`
     *      with `x, y < GRID`, or a neighbour `t +/- 1` / `t +/- GRID` taken
     *      only inside the matching `x > 0` / `x < GRID - 1` / `y > 0` /
     *      `y < GRID - 1` guard, or a value read back out of the active list,
     *      which is populated exclusively from those same expressions. No
     *      caller derives an index from player input: action tiles are
     *      masked to ten bits and re-checked by `validate`. `t < TILES` is
     *      therefore an invariant of the call graph, and
     *      invariant_SimDeterminismAndBoundedHeights fuzzes it continuously.
     */
    /// @dev GRID is 32, so the row/column split is a shift and a mask.
    ///      Writing it out keeps it off the critical path regardless of what
    ///      the optimiser decides to do with a constant divisor.
    // forgefmt: disable-start
    // Kept one per line: this is a decode table, and the formatter's
    // expansion turns six lines of obvious bit arithmetic into thirty.
    function col(uint256 t) private pure returns (uint256) { return t & 31; }
    function rowOf(uint256 t) private pure returns (uint256) { return t >> 5; }
    // forgefmt: disable-end

    /// @dev Raw access to a Scratch tile list; same bounds argument as `ld`.
    function listOf(uint16[1024] memory a) private pure returns (uint256 p) {
        assembly ("memory-safe") {
            p := a
        }
    }

    function cellsOf(Board memory b) private pure returns (uint256 p) {
        uint256[1024] memory c = b.cell;
        assembly ("memory-safe") {
            p := c
        }
    }

    function ld(uint256 p, uint256 t) private pure returns (uint256 v) {
        assembly ("memory-safe") {
            v := mload(add(p, shl(5, t)))
        }
    }

    function sv(uint256 p, uint256 t, uint256 v) private pure {
        assembly ("memory-safe") {
            mstore(add(p, shl(5, t)), v)
        }
    }

    // forgefmt: disable-start
    // The packed-cell decode table. Reading these five side by side is the
    // whole point; expanded to blocks they stop being a table.
    function hgt(uint256 c) private pure returns (uint256) { return c & M_HEIGHT; }
    function lav(uint256 c) private pure returns (uint256) { return (c >> 8) & 0xff; }
    function dke(uint256 c) private pure returns (uint256) { return (c >> 16) & 0xf; }
    function pyl(uint256 c) private pure returns (uint256) { return (c >> 20) & 0xf; }
    function shp(uint256 c) private pure returns (uint256) { return (c >> 24) & 0xf; }
    // forgefmt: disable-end

    function setHgt(uint256 c, uint256 v) private pure returns (uint256) {
        return (c & ~M_HEIGHT) | (v > 255 ? 255 : v);
    }

    function setLav(uint256 c, uint256 v) private pure returns (uint256) {
        return (c & ~M_LAVA) | ((v > 255 ? 255 : v) << 8);
    }

    function setDke(uint256 c, uint256 v) private pure returns (uint256) {
        return (c & ~M_DIKE) | ((v > 15 ? 15 : v) << 16);
    }

    function setPyl(uint256 c, uint256 v) private pure returns (uint256) {
        return (c & ~M_PYLON) | ((v > 15 ? 15 : v) << 20);
    }

    function setShp(uint256 c, uint256 v) private pure returns (uint256) {
        return (c & ~M_SPIRE) | ((v > 15 ? 15 : v) << 24);
    }

    struct Scenario {
        uint8 waveCount;
        uint8 intensity;
        uint8 ticksPerWave;
        uint8 hazardClass;
    }

    struct Outcome {
        uint32 score;
        uint16 wavesCleared;
        uint32 lavaTotal;
        bytes32 stateHash;
        uint256[4] monumentMask;
        uint32 costSlag;
        uint32 costCondenser;
        uint32 costConduit;
    }

    /* ---------------------------------------------------------------- *
     * 2. Integer primitives
     * ---------------------------------------------------------------- */

    /// @dev 32-bit avalanche. `unchecked` makes the multiplies wrap mod 2^32,
    ///      matching `Math.imul` on the JavaScript side.
    function mix32(uint32 x) internal pure returns (uint32) {
        unchecked {
            x = x ^ (x >> 15);
            x = x * 0x2545f491;
            x = x ^ (x >> 13);
            x = x * 0x3c6ef372;
            x = x ^ (x >> 16);
            return x;
        }
    }

    /// @dev xorshift32. Shifts on `uint32` truncate to 32 bits, as in JS after `>>> 0`.
    function xorshift32(uint32 x) internal pure returns (uint32) {
        unchecked {
            x = x ^ (x << 13);
            x = x ^ (x >> 17);
            x = x ^ (x << 5);
            return x;
        }
    }

    /**
     * @notice Exact floor(sqrt(n)).
     * @dev    Digit-by-digit (shift-and-subtract): no division, so it costs
     *         roughly a tenth of the Newton loop it replaced. caldera-sim.mjs
     *         uses Newton; the two reach the same value by different routes,
     *         which is fine — the parity contract is over *values*, not
     *         instruction sequences. testIsqrtMatchesExactly proves the two
     *         agree across the full input range the board can produce.
     */
    function isqrt(uint256 n) internal pure returns (uint256) {
        if (n == 0) return 0;
        unchecked {
            uint256 bit = 1;
            while (bit <= n >> 2) {
                bit <<= 2;
            }
            uint256 res = 0;
            while (true) {
                if (n >= res + bit) {
                    // Guarded by the comparison on the line above.
                    n -= res + bit;
                    res = (res >> 1) + bit;
                } else {
                    res >>= 1;
                }
                if (bit == 1) break;
                bit >>= 2;
            }
            return res;
        }
    }

    /// @dev |2*c - 31|, keeping the radius computation unsigned throughout.
    function adx(uint256 c) internal pure returns (uint256) {
        unchecked {
            return 2 * c >= 31 ? 2 * c - 31 : 31 - 2 * c;
        }
    }

    /* ---------------------------------------------------------------- *
     * 3 & 4. Action / scenario decoding
     * ---------------------------------------------------------------- */

    function unpackAction(uint32 a) internal pure returns (uint16 tile, uint8 op, uint16 param, uint8 wave) {
        tile = uint16(a & 0x3ff);
        op = uint8((a >> 10) & 0xf);
        param = uint16((a >> 14) & 0x3ff);
        wave = uint8((a >> 24) & 0xff);
    }

    /**
     * @dev Narrowing helpers.
     *
     *      Every simulation field is bounded by the clamp that sits directly
     *      above its assignment, so these truncations are unreachable. Keeping
     *      the reasoning in four helpers — rather than repeating the same
     *      justification at thirty-odd call sites — means a future change to a
     *      bound has one place to be wrong, not thirty.
     */
    function cap8(uint256 v, uint256 hi) private pure returns (uint8) {
        // forge-lint: disable-next-line(unsafe-typecast)
        return uint8(v > hi ? hi : v);
    }

    /// @dev Caller has already established `v >= d`.
    function sub8(uint256 v, uint256 d) private pure returns (uint8) {
        // forge-lint: disable-next-line(unsafe-typecast)
        return uint8(v - d);
    }

    /// @dev Tile indices are `< TILES` (1024) by construction.
    function u16(uint256 v) private pure returns (uint16) {
        // forge-lint: disable-next-line(unsafe-typecast)
        return uint16(v);
    }

    /// @dev Lattice coordinates are `<= GRID / cell + 1` (at most 9) and bit
    ///      positions are `< 32`, so neither can reach 2^32.
    function u32v(uint256 v) private pure returns (uint32) {
        // forge-lint: disable-next-line(unsafe-typecast)
        return uint32(v);
    }

    /// @dev Lava parcels are `<= MAX_LAVA` (255); the sign bit is unreachable.
    function i256v(uint256 v) private pure returns (int256) {
        // forge-lint: disable-next-line(unsafe-typecast)
        return int256(v);
    }

    function clamp8(uint256 v, uint256 lo, uint256 hi) private pure returns (uint8) {
        return cap8(v < lo ? lo : v, hi);
    }

    function unpackScenario(uint32 s) internal pure returns (Scenario memory sc) {
        sc.waveCount = clamp8(s & 0xff, 1, MAX_WAVES);
        sc.intensity = clamp8((s >> 8) & 0xff, 1, 5);
        sc.ticksPerWave = clamp8((s >> 16) & 0xff, 1, MAX_TICKS);
        sc.hazardClass = clamp8((s >> 24) & 0xff, 1, 5);
    }

    /* ---------------------------------------------------------------- *
     * 5. Terrain genesis
     * ---------------------------------------------------------------- */

    function seedToU32(bytes32 seed) internal pure returns (uint32) {
        uint32 v = uint32(uint256(keccak256(abi.encodePacked(seed, "CALDERA"))) >> 224);
        return v == 0 ? 0x9e3779b9 : v;
    }

    function latticeValue(uint32 seed32, uint32 oct, uint32 gx, uint32 gy) private pure returns (uint256) {
        unchecked {
            uint32 h = seed32;
            h = h ^ ((gx + 0x100) * 0x9e3779b1);
            h = h ^ ((gy + 0x200) * 0x85ebca77);
            h = h ^ ((oct + 0x300) * 0xc2b2ae3d);
            return uint256(mix32(h) & 0xff);
        }
    }

    /**
     * @dev Evaluate each octave's lattice once instead of once per sample.
     *      A 32-wide board over a 16/8/4 cell hierarchy touches only
     *      9 + 25 + 81 = 115 distinct lattice nodes, but a naive
     *      sample-time evaluation recomputes them 12,288 times. Hoisting the
     *      table took `genesis` from 11.8M gas to roughly a tenth of that,
     *      and the sampled values are bit-identical either way.
     */
    function buildLattice(uint32 seed32, uint32 oct, uint256 dim)
        private
        pure
        returns (uint256[] memory tab)
    {
        tab = new uint256[](dim * dim);
        for (uint256 gy = 0; gy < dim; ++gy) {
            for (uint256 gx = 0; gx < dim; ++gx) {
                tab[gy * dim + gx] = latticeValue(seed32, oct, u32v(gx), u32v(gy));
            }
        }
    }

    /// @dev w^2 * (3*256 - 2w) / 256^2, exact in `uint256` (peak ~5.0e7).
    function smooth256(uint256 w) private pure returns (uint256) {
        unchecked {
            // w <= 255, so 768 - 2w stays positive and the product peaks near 5.0e7.
            return (w * w * (768 - 2 * w)) / 65536;
        }
    }

    /**
     * @dev Per-axis lattice coordinate and interpolation weight, packed as
     *      `gridIndex | weight << 16`. Both depend on a single coordinate and
     *      the cell size, never on the tile, so 32 entries per octave replace
     *      what was 1,024 recomputations of the same handful of values.
     */
    function axisTable(uint256 cell) private pure returns (uint256[] memory t) {
        t = new uint256[](GRID);
        for (uint256 c = 0; c < GRID; ++c) {
            uint256 g = c / cell;
            // The truncating divide here is not a precision bug to be
            // refactored away: it is the specification. caldera-sim.mjs
            // performs the same division at the same point, and moving it
            // would silently change every terrain the game has generated.
            // forge-lint: disable-next-line(divide-before-multiply)
            uint256 w = smooth256(((c - g * cell) * 256) / cell);
            t[c] = g | (w << 16);
        }
    }

    /// @dev Bilinear sample from a cached lattice using cached axis weights.
    function sampleOctave(uint256[] memory tab, uint256 dim, uint256 rowBase, uint256 wy, uint256 axCell)
        private
        pure
        returns (uint256)
    {
        unchecked {
            uint256 gx = axCell & 0xffff;
            uint256 wx = axCell >> 16;
            uint256 row = rowBase + gx;
            uint256 top = (tab[row] * (256 - wx) + tab[row + 1] * wx) / 256;
            uint256 bot = (tab[row + dim] * (256 - wx) + tab[row + dim + 1] * wx) / 256;
            // The intermediate truncation is part of the shared fixed-point
            // contract, not an accident.
            // forge-lint: disable-next-line(divide-before-multiply)
            return (top * (256 - wy) + bot * wy) / 256;
        }
    }

    function calderaProfile(uint256 r) private pure returns (uint256) {
        unchecked {
            if (r < 10) return 62 + r * 4;
            if (r < 22) return 102 + (r - 10) * 9;
            if (r < 34) return 210 - (r - 22) * 11;
            uint256 fall = (r - 34) * 8;
            return fall >= 78 ? 0 : 78 - fall;
        }
    }

    function genesis(bytes32 seed) internal pure returns (Board memory b, uint32 seed32) {
        seed32 = seedToU32(seed);

        uint256[] memory l16 = buildLattice(seed32, 0, 3);
        uint256[] memory l8 = buildLattice(seed32, 1, 5);
        uint256[] memory l4 = buildLattice(seed32, 2, 9);
        uint256[] memory a16 = axisTable(16);
        uint256[] memory a8 = axisTable(8);
        uint256[] memory a4 = axisTable(4);

        uint256 cp = cellsOf(b);

        // |2c - 31|^2 per coordinate: the radius term separates cleanly.
        uint256[] memory sq = new uint256[](GRID);
        for (uint256 c = 0; c < GRID; ++c) {
            sq[c] = adx(c) * adx(c);
        }

        for (uint256 y = 0; y < GRID; ++y) {
            // Everything that depends only on the row, lifted out of the scan.
            uint256 ay16 = a16[y];
            uint256 ay8 = a8[y];
            uint256 ay4 = a4[y];
            uint256 row16 = (ay16 & 0xffff) * 3;
            uint256 row8 = (ay8 & 0xffff) * 5;
            uint256 row4 = (ay4 & 0xffff) * 9;
            uint256 wy16 = ay16 >> 16;
            uint256 wy8 = ay8 >> 16;
            uint256 wy4 = ay4 >> 16;
            uint256 sqy = sq[y];
            uint256 rowOff = y * GRID;

            // Every term here is bounded by 255 and every subtraction is
            // guarded by the comparison beside it, so overflow checks are
            // dead weight on a loop that runs 1,024 times.
            unchecked {
                for (uint256 x = 0; x < GRID; ++x) {
                    uint256 noise =
                        (sampleOctave(l16, 3, row16, wy16, a16[x])
                                * 4
                                + sampleOctave(l8, 5, row8, wy8, a8[x])
                                * 2
                                + sampleOctave(l4, 9, row4, wy4, a4[x])) / 7;

                    uint256 raw = calderaProfile(isqrt(sq[x] + sqy)) + noise / 3;
                    uint256 v = raw > 42 ? raw - 42 : 0;
                    sv(cp, rowOff + x, v > MAX_HEIGHT ? MAX_HEIGHT : v);
                }
            }
        }

        uint32 rng = xorshift32(seed32 ^ 0x5eed1234);

        // Vents on the crater floor.
        for (uint256 i = 0; i < VENT_COUNT; ++i) {
            uint256 tile = 0;
            for (uint256 tries = 0; tries < 64; ++tries) {
                rng = xorshift32(rng);
                uint256 x = 8 + (uint256(rng) % 16);
                uint256 y = 8 + ((uint256(rng) / 16) % 16);
                tile = y * GRID + x;
                if (isqrt(adx(x) * adx(x) + adx(y) * adx(y)) < 9 && b.cell[tile] & B_VENT == 0) break;
            }
            b.cell[tile] |= B_VENT;
            b.ventTiles[i] = u16(tile);
        }

        // Relay spires inside the bowl, downhill of the vents.
        for (uint256 i = 0; i < SPIRE_COUNT; ++i) {
            uint256 tile = 0;
            for (uint256 tries = 0; tries < 64; ++tries) {
                rng = xorshift32(rng);
                uint256 x = uint256(rng) % GRID;
                uint256 y = (uint256(rng) / GRID) % GRID;
                tile = y * GRID + x;
                uint256 clash = 0;
                for (uint256 j = 0; j < i; ++j) {
                    if (uint256(b.spireTile[j]) == tile) clash = 1;
                }
                uint256 r = isqrt(adx(x) * adx(x) + adx(y) * adx(y));
                if (r >= 8 && r <= 20 && b.cell[tile] & B_VENT == 0 && clash == 0) break;
            }
            b.spireTile[i] = u16(tile);
            b.cell[tile] = setShp(b.cell[tile], MAX_SPIRE_HP);
        }
    }

    /**
     * @notice Coarse elevation grid for on-chain map rendering.
     * @param  seed  the sector's immutable terrain seed
     * @param  step  sample every `step`-th tile: 1, 2 or 4
     * @return h     `(GRID / step)^2` heights, row-major
     * @dev    Produces exactly the values `genesis` would place at the same
     *         coordinates, for a fraction of the gas: the lattice and axis
     *         tables are shared, and only the sampled tiles are evaluated.
     *         Used by CalderaSector721.tokenURI, which is a view — so this is
     *         paid by `eth_call`, never by a transaction.
     */
    function coarseTerrain(bytes32 seed, uint256 step)
        internal
        pure
        returns (uint256[] memory h, uint256 dim)
    {
        uint32 seed32 = seedToU32(seed);
        // Enumerated rather than computed as GRID / step, so no division
        // feeds the allocation size.
        if (step == 1) dim = 32;
        else if (step == 2) dim = 16;
        else if (step == 4) dim = 8;
        else revert InvalidSampleStep(step);
        h = new uint256[](dim * dim);

        uint256[] memory l16 = buildLattice(seed32, 0, 3);
        uint256[] memory l8 = buildLattice(seed32, 1, 5);
        uint256[] memory l4 = buildLattice(seed32, 2, 9);
        uint256[] memory a16 = axisTable(16);
        uint256[] memory a8 = axisTable(8);
        uint256[] memory a4 = axisTable(4);

        unchecked {
            for (uint256 j = 0; j < dim; ++j) {
                uint256 y = j * step;
                uint256 row16 = (a16[y] & 0xffff) * 3;
                uint256 row8 = (a8[y] & 0xffff) * 5;
                uint256 row4 = (a4[y] & 0xffff) * 9;
                uint256 wy16 = a16[y] >> 16;
                uint256 wy8 = a8[y] >> 16;
                uint256 wy4 = a4[y] >> 16;
                uint256 sqy = adx(y) * adx(y);

                for (uint256 i = 0; i < dim; ++i) {
                    uint256 x = i * step;
                    uint256 noise =
                        (sampleOctave(l16, 3, row16, wy16, a16[x])
                                * 4
                                + sampleOctave(l8, 5, row8, wy8, a8[x])
                                * 2
                                + sampleOctave(l4, 9, row4, wy4, a4[x])) / 7;
                    uint256 raw = calderaProfile(isqrt(adx(x) * adx(x) + sqy)) + noise / 3;
                    uint256 v = raw > 42 ? raw - 42 : 0;
                    h[j * dim + i] = v > MAX_HEIGHT ? MAX_HEIGHT : v;
                }
            }
        }
    }

    /* ---------------------------------------------------------------- *
     * 6. Canonical serialisation and state hash
     * ---------------------------------------------------------------- */

    /**
     * @dev The low 32 bits of each cell *are* the canonical tile word, so the
     *      hash is a straight mask-and-pack: eight tiles per `uint256`, most
     *      significant slot first, then `score || wavesCleared || lavaTotal`.
     */
    function stateHash(Board memory b, uint32 score, uint16 wavesCleared, uint32 lavaTotal)
        internal
        pure
        returns (bytes32)
    {
        uint256 p = cellsOf(b);
        uint256[] memory words = new uint256[](128);
        for (uint256 w = 0; w < 128; ++w) {
            uint256 base = w * 8;
            uint256 acc = (ld(p, base) & M_STATE) << 224;
            acc |= (ld(p, base + 1) & M_STATE) << 192;
            acc |= (ld(p, base + 2) & M_STATE) << 160;
            acc |= (ld(p, base + 3) & M_STATE) << 128;
            acc |= (ld(p, base + 4) & M_STATE) << 96;
            acc |= (ld(p, base + 5) & M_STATE) << 64;
            acc |= (ld(p, base + 6) & M_STATE) << 32;
            acc |= (ld(p, base + 7) & M_STATE);
            words[w] = acc;
        }
        return keccak256(abi.encodePacked(words, score, wavesCleared, lavaTotal));
    }

    /* ---------------------------------------------------------------- *
     * 7. The simulation
     * ---------------------------------------------------------------- */

    /// @dev Surface a lava parcel sees: bedrock + reinforcement + standing lava.
    function levelOf(uint256 c) private pure returns (uint256) {
        return (c & M_HEIGHT) + (((c >> 16) & 0xf) * 4) + ((c >> 8) & 0xff);
    }

    struct Scratch {
        uint16[1024] active;
        uint16[1024] next;
        uint32[32] mask;
        uint256 activeLen;
        uint256 conduitFlow;
    }

    /// @dev One lava step, double-buffered: inflow and outflow accumulate in
    ///      the cell's scratch bits and are settled afterwards, so the result
    ///      cannot depend on the order tiles happen to be visited in.
    function lavaStep(Board memory b, Scratch memory s) private pure {
        unchecked {
            uint256 p = cellsOf(b);
            uint256 ap = listOf(s.active);
            uint256 flow = 0;
            uint256 n = s.activeLen;

            for (uint256 i = 0; i < n; ++i) {
                uint256 t = ld(ap, i);
                uint256 c = ld(p, t);
                uint256 lv = (c >> 8) & 0xff;
                if (lv == 0) continue;

                uint256 here = levelOf(c);
                uint256 x = col(t);
                uint256 y = rowOf(t);

                // Steepest descent over N, E, S, W — a fixed order breaks ties.
                bool found = false;
                uint256 bestT = 0;
                uint256 best = here;
                if (y > 0) {
                    uint256 l = levelOf(ld(p, t - GRID));
                    if (l < best) {
                        best = l;
                        bestT = t - GRID;
                        found = true;
                    }
                }
                if (x < GRID - 1) {
                    uint256 l = levelOf(ld(p, t + 1));
                    if (l < best) {
                        best = l;
                        bestT = t + 1;
                        found = true;
                    }
                }
                if (y < GRID - 1) {
                    uint256 l = levelOf(ld(p, t + GRID));
                    if (l < best) {
                        best = l;
                        bestT = t + GRID;
                        found = true;
                    }
                }
                if (x > 0) {
                    uint256 l = levelOf(ld(p, t - 1));
                    if (l < best) {
                        best = l;
                        bestT = t - 1;
                        found = true;
                    }
                }
                if (!found) continue;

                uint256 move = (here - best) / 2;
                if (move > lv) move = lv;
                if (move == 0) continue;

                sv(p, t, c + (move << 48));
                uint256 dst = ld(p, bestT) + (move << 32);
                sv(p, bestT, dst);
                if (dst & B_CONDUIT != 0) flow += move;
            }

            for (uint256 i = 0; i < n; ++i) {
                uint256 t = ld(ap, i);
                uint256 x = col(t);
                uint256 y = rowOf(t);
                settle(p, t);
                if (y > 0) settle(p, t - GRID);
                if (x < GRID - 1) settle(p, t + 1);
                if (y < GRID - 1) settle(p, t + GRID);
                if (x > 0) settle(p, t - 1);
            }
            s.conduitFlow = flow;
        }
    }

    /// @dev Fold a tile's pending inflow/outflow into its standing lava.
    function settle(uint256 p, uint256 t) private pure {
        uint256 c = ld(p, t);
        if (c & (M_IN | M_OUT) == 0) return;
        unchecked {
            uint256 inflow = (c >> 32) & 0xffff;
            uint256 outflow = (c >> 48) & 0xffff;
            // `outflow` is capped at the tile's own lava where it is recorded
            // in lavaStep (`if (move > lv) move = lv`), so this cannot wrap.
            uint256 nv = ((c >> 8) & 0xff) - outflow + inflow;
            sv(p, t, setLav(c & ~(M_IN | M_OUT), nv));
        }
    }

    /// @dev Cooling: thin flows crust over, chilled flows freeze into rock.
    function coolStep(Board memory b, Scratch memory s) private pure returns (uint256 solidified) {
        unchecked {
            uint256 p = cellsOf(b);
            uint256 ap = listOf(s.active);
            uint256 n = s.activeLen;
            for (uint256 i = 0; i < n; ++i) {
                uint256 t = ld(ap, i);
                uint256 c = ld(p, t);
                uint256 lv = (c >> 8) & 0xff;
                if (lv == 0) continue;

                uint256 x = col(t);
                uint256 y = rowOf(t);
                uint256 chill = pyl(c) * 3;
                if (y > 0) chill += pyl(ld(p, t - GRID));
                if (x < GRID - 1) chill += pyl(ld(p, t + 1));
                if (y < GRID - 1) chill += pyl(ld(p, t + GRID));
                if (x > 0) chill += pyl(ld(p, t - 1));

                uint256 freeze = 1 + chill;
                if (freeze > lv) freeze = lv;

                sv(p, t, setHgt(setLav(c, lv - freeze), (c & M_HEIGHT) + freeze));
                solidified += freeze;
            }
        }
    }

    function pushActive(Scratch memory s, uint256 np, uint256 t, uint256 n) private pure returns (uint256) {
        if (n >= MAX_ACTIVE) return n;
        uint256 w = t >> 5;
        uint256 bit = t & 31;
        if ((s.mask[w] >> bit) & 1 == 1) return n;
        s.mask[w] = s.mask[w] | u32v(1 << bit);
        sv(np, n, t);
        unchecked {
            return n + 1;
        }
    }

    /// @dev Rebuild the active set: every wet tile plus its orthogonal halo.
    function rebuildActive(Board memory b, Scratch memory s) private pure returns (uint256 n) {
        unchecked {
            uint256 p = cellsOf(b);
            uint256 ap = listOf(s.active);
            uint256 np = listOf(s.next);
            uint256 len = s.activeLen;
            for (uint256 i = 0; i < len; ++i) {
                uint256 t = ld(ap, i);
                if ((ld(p, t) >> 8) & 0xff == 0) continue;
                uint256 x = col(t);
                uint256 y = rowOf(t);
                n = pushActive(s, np, t, n);
                if (y > 0) n = pushActive(s, np, t - GRID, n);
                if (x < GRID - 1) n = pushActive(s, np, t + 1, n);
                if (y < GRID - 1) n = pushActive(s, np, t + GRID, n);
                if (x > 0) n = pushActive(s, np, t - 1, n);
            }
        }
    }

    /// @dev Build phase: consume every action scheduled at or before `wave`.
    function applyActions(
        Board memory b,
        Scenario memory sc,
        uint32[] calldata actions,
        uint256 cursor,
        uint256 wave,
        Outcome memory out
    ) private pure returns (uint256) {
        while (cursor < actions.length) {
            (uint16 tile, uint8 op, uint16 param, uint8 aw) = unpackAction(actions[cursor]);
            if (uint256(aw) > wave) break;
            ++cursor;

            uint256 c = b.cell[tile];
            if (op == OP_RAISE_DIKE) {
                b.cell[tile] = setDke(c, dke(c) + 1);
                out.costSlag += 1;
            } else if (op == OP_CARVE_CHANNEL) {
                uint256 depth = 2 + (uint256(param) & 3);
                uint256 h = hgt(c);
                b.cell[tile] = setHgt(c, h > depth ? h - depth : 0) | B_CHANNEL;
                out.costSlag += 1;
            } else if (op == OP_PLACE_CONDENSER) {
                b.cell[tile] = setPyl(c, pyl(c) + 1 > MAX_PYLON ? MAX_PYLON : pyl(c) + 1);
                out.costCondenser += 1;
            } else if (op == OP_LINK_CONDUIT) {
                b.cell[tile] = c | B_CONDUIT;
                out.costConduit += 1;
            } else {
                // OP_DETONATE_PLUG — uncorks a vent for one violent dump.
                if (c & B_VENT != 0) {
                    b.cell[tile] = setLav(c & ~B_VENT, lav(c) + 90 + uint256(sc.intensity) * 12);
                }
                out.costConduit += 1;
            }
        }
        return cursor;
    }

    function validate(uint32[] calldata actions) internal pure {
        if (actions.length > MAX_ACTIONS) revert MaxActionsExceeded();
        for (uint256 i = 0; i < actions.length; ++i) {
            (uint16 tile, uint8 op,,) = unpackAction(actions[i]);
            // Rejecting the first malformed action is the intended behaviour;
            // the loop is bounded by MAX_ACTIONS (128), checked just above.
            // forge-lint: disable-next-line(require-revert-in-loop)
            if (uint256(tile) >= TILES) revert TileOutOfBounds(tile);
            // forge-lint: disable-next-line(require-revert-in-loop)
            if (op > OP_MAX) revert InvalidActionOpcode(op);
        }
    }

    /// @dev Mutable run cursor, kept in memory so the stack stays shallow
    ///      enough for the via-IR pipeline to compile the wave loop.
    struct Run {
        uint32 rng;
        uint256 score;
        uint256 cursor;
    }

    /// @dev One eruption tick: vents emit, lava flows, pylons freeze it,
    ///      spires take damage, and the active set is rebuilt for the next tick.
    function eruptionTick(Board memory b, Scenario memory sc, Scratch memory s, Run memory r)
        private
        pure
        returns (uint256 solidified, uint256 conduitFlow)
    {
        for (uint256 v = 0; v < VENT_COUNT; ++v) {
            uint256 t = uint256(b.ventTiles[v]);
            uint256 c = b.cell[t];
            if (c & B_VENT == 0) continue;
            r.rng = xorshift32(r.rng);
            uint256 gush = 10 + uint256(sc.intensity) * 14 + (uint256(r.rng) % 11);
            b.cell[t] = setLav(c, lav(c) + gush);

            uint256 w = t / 32;
            uint256 bit = t % 32;
            if (((s.mask[w] >> bit) & 1) == 0 && s.activeLen < MAX_ACTIVE) {
                s.mask[w] = s.mask[w] | u32v(1 << bit);
                s.active[s.activeLen] = u16(t);
                s.activeLen += 1;
            }
        }

        lavaStep(b, s);
        conduitFlow = s.conduitFlow;
        solidified = coolStep(b, s);

        for (uint256 i = 0; i < SPIRE_COUNT; ++i) {
            uint256 t = uint256(b.spireTile[i]);
            uint256 c = b.cell[t];
            uint256 hp = shp(c);
            if (hp == 0) continue;
            uint256 lv = lav(c);
            if (lv == 0) continue;
            uint256 dmg = 1 + lv / 32;
            b.cell[t] = setShp(c, hp > dmg ? hp - dmg : 0);
        }

        for (uint256 w = 0; w < 32; ++w) {
            s.mask[w] = 0;
        }
        uint256 n = rebuildActive(b, s);
        uint256 ap = listOf(s.active);
        uint256 np = listOf(s.next);
        unchecked {
            for (uint256 i = 0; i < n; ++i) {
                sv(ap, i, ld(np, i));
            }
        }
        s.activeLen = n;
    }

    /// @dev Count relay spires still standing.
    function aliveSpires(Board memory b) private pure returns (uint256 alive) {
        for (uint256 i = 0; i < SPIRE_COUNT; ++i) {
            if (shp(b.cell[uint256(b.spireTile[i])]) > 0) ++alive;
        }
    }

    /// @dev Build phase, then the wave's eruption ticks, then settlement.
    ///      Returns false once every spire has fallen and the caldera is lost.
    function runWave(
        Board memory b,
        Scenario memory sc,
        Scratch memory s,
        Run memory r,
        uint32[] calldata actions,
        uint256 wave,
        Outcome memory out
    ) private pure returns (bool survived) {
        r.cursor = applyActions(b, sc, actions, r.cursor, wave, out);

        uint256 waveSolidified = 0;
        uint256 waveConduit = 0;
        for (uint256 tick = 0; tick < uint256(sc.ticksPerWave); ++tick) {
            (uint256 sol, uint256 fl) = eruptionTick(b, sc, s, r);
            waveSolidified += sol;
            waveConduit += fl;
        }

        uint256 alive = aliveSpires(b);
        r.score += alive * 120;
        r.score += (waveConduit * 3) / 2;
        r.score += waveSolidified / 4;
        if (r.score > type(uint32).max) r.score = type(uint32).max;

        if (alive == 0) return false;
        out.wavesCleared += 1;
        return true;
    }

    /**
     * @notice Run a full replay and return its verifiable outcome.
     * @dev    Pure: identical inputs give an identical `stateHash` on every
     *         runtime that implements this algorithm.
     */
    function simulate(bytes32 seed, uint32 scenarioPacked, uint32[] calldata actions)
        internal
        pure
        returns (Outcome memory out)
    {
        (out,) = simulateBoard(seed, scenarioPacked, actions);
    }

    /// @notice Per-tile reads of a finished board, for callers that need to
    ///         inspect the terrain rather than just its hash — the renderer,
    ///         and invariant_SimDeterminismAndBoundedHeights.
    function heightOf(Board memory b, uint256 tile) internal pure returns (uint256) {
        return hgt(b.cell[tile]);
    }

    function lavaOf(Board memory b, uint256 tile) internal pure returns (uint256) {
        return lav(b.cell[tile]);
    }

    function dikeOf(Board memory b, uint256 tile) internal pure returns (uint256) {
        return dke(b.cell[tile]);
    }

    function pylonOf(Board memory b, uint256 tile) internal pure returns (uint256) {
        return pyl(b.cell[tile]);
    }

    function spireHpOf(Board memory b, uint256 tile) internal pure returns (uint256) {
        return shp(b.cell[tile]);
    }

    function spireTileAt(Board memory b, uint256 i) internal pure returns (uint256) {
        return uint256(b.spireTile[i]);
    }

    /**
     * @notice `simulate`, plus the final board.
     * @dev    The board is a memory reference, so handing it back costs
     *         nothing beyond the pointer.
     */
    function simulateBoard(bytes32 seed, uint32 scenarioPacked, uint32[] calldata actions)
        internal
        pure
        returns (Outcome memory out, Board memory b)
    {
        validate(actions);

        Scenario memory sc = unpackScenario(scenarioPacked);
        uint32 seed32;
        (b, seed32) = genesis(seed);
        Scratch memory s;
        Run memory r = Run({rng: xorshift32(seed32 ^ 0x0ca1de7a), score: 0, cursor: 0});

        for (uint256 wave = 0; wave < uint256(sc.waveCount); ++wave) {
            if (!runWave(b, sc, s, r, actions, wave, out)) break;
        }

        uint256 lavaTotal = 0;
        uint256 cp = cellsOf(b);
        unchecked {
            // At most TILES * MAX_LAVA = 261,120.
            for (uint256 t = 0; t < TILES; ++t) {
                lavaTotal += lav(ld(cp, t));
            }
        }

        for (uint256 i = 0; i < SPIRE_COUNT; ++i) {
            uint256 t = uint256(b.spireTile[i]);
            if (shp(b.cell[t]) > 0) {
                out.monumentMask[t / 256] |= (uint256(1) << (t % 256));
            }
        }

        // `score` is saturated at type(uint32).max inside runWave, and
        // `lavaTotal` cannot exceed TILES * MAX_LAVA = 261,120.
        // forge-lint: disable-next-line(unsafe-typecast)
        out.score = uint32(r.score);
        // forge-lint: disable-next-line(unsafe-typecast)
        out.lavaTotal = uint32(lavaTotal);
        out.stateHash = stateHash(b, out.score, out.wavesCleared, out.lavaTotal);
    }
}
