# Caldera

**A deterministic volcanic siege game whose rules execute bit-identically in a
browser, in Node, and on the EVM.**

[**Play it →**](https://iamdanielyun.github.io/caldera/) · zero dependencies,
no wallet required

![Caldera](docs/hero-desktop.jpg)

You hold a 32×32 volcanic island. Between eruption waves you spend a fixed
budget of reagents to raise earthen dikes, carve diversion channels, and place
thermal condensers on the terrain. Then the vents open, lava runs downhill by
integer cellular rules, and whatever relay spires are still standing when the
season ends are your score.

The interesting part is not the game. It is that the game's entire rule set
exists twice — once in JavaScript, once in Solidity — and a CI gate proves on
every push that the two produce the same 32-byte hash for 96 randomised
replays. That property is what lets a run be submitted to a contract that
re-executes it rather than trusting the client's word for the score.

---

## The thesis

Most on-chain games put the rules on-chain and the rendering off-chain, then
discover the two have drifted. Caldera treats cross-runtime determinism as the
load-bearing requirement and builds everything else on top of it.

```
                   sim/caldera-sim.mjs          contracts/CalderaSimLib.sol
                   (BigInt / masked u32)        (uint32 / unchecked / packed)
                            │                              │
             ┌──────────────┼──────────────┐               │
             │              │              │               │
        index.html    parity-check    director-service   CalderaArena
        (WebGL2)      (CI gate) ──────── compares ──────── .settleRun()
                                       bytes32 hashes
```

The browser client **imports** the kernel; it does not contain a copy of it.
The published site ships `index.html` and `sim/caldera-sim.mjs` as two files
for exactly this reason — inlining the simulation into the page would make the
one claim this project is built on unverifiable.

### What makes this hard

Nothing enforces agreement between the two implementations. They are different
languages with different integer semantics, and the usual ways they diverge are
quiet:

| Failure mode | Where it bites |
|---|---|
| IEEE-754 creeping into JS arithmetic | `a / b` in JS is float division; Solidity's truncates |
| 32-bit overflow | JS `*` promotes to double past 2^53; Solidity `unchecked` wraps |
| Signed shift semantics | `>>` vs `>>>` on a negative intermediate |
| Iteration order | A map traversal that happens to be stable on one engine |

The kernel is written to make each of these impossible rather than unlikely:
every multiply goes through `Math.imul`, every result is masked with `>>> 0`,
every division is an explicit truncating helper, and the simulation's working
set is an explicit array with an explicit order. The two deliberate
implementation divergences — the integer square root algorithm and the
lattice-caching strategy — are documented at the top of `caldera-sim.mjs`,
along with why the parity contract is over *values* rather than instruction
sequences.

---

## Measured results

All numbers produced by the commands in [Reproducing](#reproducing-the-numbers),
on Foundry 1.11.0 with `via_ir = true` and the optimiser at 200 runs.

### Cross-runtime determinism

| | |
|---|---|
| Randomised replay cases per CI run | **96** |
| Packed actions decoded across them | ~1,200 |
| State-hash mismatches | **0** |
| Distinct hashes (collision check) | 64 / 64 |
| Node kernel, full 5-wave replay | **~5 ms** |

The gate is mutation-tested. Changing a single constant in `CalderaSimLib.sol`
— `intensity * 14` to `intensity * 15` — fails it with the exact case named:

```
[FAIL: parity-1-0: 0x5ce6ab0e…e8ea273a != 0x68332406…142fd073]
PARITY FAILED — the Node kernel and CalderaSimLib have diverged.
```

### Gas

`settleRun` re-executes the whole replay on-chain rather than trusting a
submitted score, so the cost envelope is the design constraint.

| Operation | Gas |
|---|---:|
| Terrain genesis (paid once per run) | 3.6 M |
| 1 wave × 1 tick, 0 actions | 3.8 M |
| 1 wave × 6 ticks, 0 actions | 5.0 M |
| 5 waves × 6 ticks, 0 actions *(worst case)* | **21.0 M** |
| 5 waves × 6 ticks, **128 actions** | **20.6 M** |
| `settleRun`, 4 waves × 5 ticks end to end | 13.1 M |
| `commitRun` | 78.8 k |
| `recordRun` (Sector721 record update) | 25.5 k |
| `tokenURI` — on-chain SVG, `eth_call` only | 5.8 M |

Two things worth noticing.

**The action log is free.** Going from 0 to 128 player actions does not
increase cost — it *decreases* it, because dikes and condensers stop the lava
spreading and the active set the tick loop walks stays small. Cost tracks
wetted area, not player input.

**21 M is a deliberate ceiling.** `MAX_WAVES = 5` and `MAX_TICKS = 6` were
chosen by measurement, not taste: they keep the worst case inside a 30 M block
with ~8 M to spare for the ERC-1155 burns, the ERC-721 record write and event
emission.

Getting there took a sequence of measured optimisations, each re-verified
against the Node kernel:

| Change | Full-sim gas |
|---|---:|
| First working version | 46.3 M |
| Cached noise lattice (12,288 evaluations → 115 nodes) | 37.5 M |
| Five `uint8[1024]` arrays packed into one `uint256[1024]` | 35.2 M |
| Raw-pointer memory access, bypassing bounds checks | 30.4 M |
| `unchecked` on bounds-proven arithmetic | 22.7 M |
| Shift-based divmod, raw active-list access | **21.0 M** |

Moving `spireHp` into the packed cell word cut the state hash from 2.29 M to
**171 k** on its own, by removing a per-tile scan over eight spires.

### Renderer

| | |
|---|---|
| Draw calls per frame | 19 |
| Instances (props + particles) | 40–60 typical |
| GPU memory | ~219 MB |
| Shader programs | 12 |
| Terrain mesh | 161² verts, 51,200 triangles |
| CPU per frame (JS only) | **0.20 ms** |

The frame-rate figure CI reports (~10 fps) is SwiftShader, a software
rasteriser, at 2880×1800 — it measures the CI runner, not the engine. The
honest hardware number is the CPU cost above: the JavaScript side of a frame
is a fifth of a millisecond, so on any real GPU the engine is GPU-bound, which
is where it should be.

---

## Architecture

| Layer | Files | Responsibility |
|---|---|---|
| 3D client | `index.html` | Six-pass WebGL2 renderer, raycast editing, debug inspector, sandbox mode |
| Deterministic kernel | `sim/caldera-sim.mjs`, `contracts/CalderaSimLib.sol` | Terrain genesis, lava flow, cooling, PRNG, `bytes32` state hashing |
| Reagents | `contracts/CalderaMaterials1155.sol` | ERC-1155 ids 1–3, OZ v5 `_update` supply accounting, burn-authority isolation |
| Map NFT | `contracts/CalderaSector721.sol` | Seed, season record, packed 1024-bit monument mask, on-chain Base64 SVG |
| Verifier | `contracts/CalderaArena.sol` | Commit–reveal, on-chain replay re-execution, leaderboard |
| Tests | `test/` | 12 unit/fuzz, 4 stateful invariants, 1 parity fixture runner |
| Services | `indexer/`, `scripts/` | Gemini scenario director, parity gate, browser QA |
| CI | `.github/workflows/deploy-pages.yml` | Four gates, then Pages |

### The renderer

Raw WebGL2 and GLSL ES 3.00. No Three.js, no gl-matrix, no loader — the 4×4
matrix maths is six functions at the top of the file.

| Pass | What it does |
|---|---|
| **0** Hydraulic erosion bake | Ping-pong MRT, virtual-pipes erosion with hardness gating, resolved to a normal + sediment map. Runs once per seed. |
| **1** Shadow map | 2048², front-face culled, slope-scaled depth bias, 3×3 PCF |
| **2** Terrain and lava | Triplanar splatting (basalt / ash / scree / fissure moss), dual-phase flow-map lava, GGX + two-band ambient |
| **3** Instanced props | One `drawElementsInstanced` per class; dikes, condensers, conduits, spires, crystals, embers |
| **4** Bloom | Bright pass at quarter res, three widening separable gaussian iterations |
| **5** Composite | ACES filmic, vignette, grain, and six buffer-inspector views |

A few decisions worth their reasoning:

- **Gameplay state never touches the GPU.** The authoritative board is uploaded
  as a 32×32 RGBA8 texture each tick — 4 KB — and the vertex shader displaces
  a static mesh from it. The GPU decides how the caldera *looks*; it has no say
  in what the caldera *is*.
- **Two state textures, not one.** Height and lava are sampled `LINEAR` for a
  smooth surface; conduit and channel flags are sampled `NEAREST` because
  interpolating a bit-field decodes to nonsense.
- **Fog is evaluated in the terrain and prop shaders**, where world position
  exists, not in the composite pass from screen depth. A screen-space gradient
  follows the camera instead of the terrain.
- **Vertical exaggeration is 7.4 world units for 255 height steps.** Real
  calderas are shallow; at true scale the bowl reads as a dome.
- **`dt` is clamped to 0.1 s.** Without it, a tab backgrounded for ten seconds
  returns owing 600 fixed ticks it can never catch up on.

![Inspector: world normals](docs/inspector-normals.jpg)

### The contracts

OpenZeppelin v5 throughout: custom errors rather than revert strings, the
unified `_update` hook rather than v4's `_beforeTokenTransfer`, explicit
`Ownable(initialOwner)`.

**Commit–reveal.** `commitRun` locks `keccak256(player, sectorId, actions,
salt)` and snapshots the season parameters. `settleRun` opens it no earlier
than the next block and no later than 256 blocks on, re-executes the replay,
and writes the record. A mempool watcher cannot copy a log and land it first,
because the hash is bound to `msg.sender`.

**Burn authority is not operator approval.** `setApprovalForAll` moves a
player's reagents; it does not let the approved party destroy them. Only
`CalderaArena` can, and `testRevertsUnauthorizedMaterialBurn` holds that line
for third parties, approved operators and the contract owner alike.

**The NFT renders with every server offline.** `tokenURI` builds a Base64 JSON
document containing a Base64 SVG contour map, generated from the stored seed by
re-running terrain genesis on-chain at a coarser sample step.

### Stateful invariants

Four properties, checked over 4,096 handler calls per run with zero reverts:

| Invariant | What a failure would mean |
|---|---|
| `MaterialSupplyConservation` | Reagents were conjured or lost; `totalMinted − totalBurned` no longer equals circulating balances |
| `SimDeterminismAndBoundedHeights` | The simulation read chain state, or a field overflowed its slice of the packed cell word |
| `BestScoreMonotonic` | A record moved without a verified replay, or moved backwards |
| `ZeroStuckCommitAfterSettlement` | A settled commit survived and could be replayed for a second payout |

All four are mutation-tested — removing the guard each one protects makes it
fail with a precise message:

```
removed `delete commits[msg.sender][sectorId]`
  → [FAIL: every settled run consumed its own commit: 0 != 1]

removed `if (score <= s.bestScore) return;`
  → [FAIL: stored record equals the best score the handler watched settle: 1938 != 1941]

removed the burn branch of _update
  → [FAIL: minted minus burned must equal circulating balances: 1679 != 1678]
```

An invariant that cannot fail is not a test, so each one was made to.

### The AI scenario director

`indexer/director-service.mjs` is a zero-dependency Node HTTP server that asks
Gemini — via `@google/genai` with a structured JSON response schema — to author
named eruption seasons: vent coordinates, cadence, an atmospheric colour, a
short briefing.

Gemini authors the flavour. It does not get a vote on legality. Everything it
returns passes a validation gate that clamps or rejects any value outside the
bounds `CalderaSimLib` accepts, then round-trips the result through
`packScenario` and refuses to serve a pack that does not survive the trip. The
gate is tested with deliberately hostile model-shaped output — out-of-range
vents, fractional intensities, `NaN` budgets, control characters, a 2,000-
character prompt-injection briefing — and 16 checks confirm every one is
neutralised.

With no API key the service serves five hand-authored deterministic presets,
and it falls back to them silently when Gemini is rate-limited or offline. The
game never depends on the model being reachable.

`GEMINI_API_KEY` is read from the server environment and never leaves the
process. `index.html` receives validated integers and strings, nothing else.

---

## Reproducing the numbers

```bash
git clone --recurse-submodules https://github.com/iamdanielyun/caldera.git
cd caldera
```

Contracts — build, format, test, fuzz, invariants, gas:

```bash
forge build --deny warnings
```

```bash
forge test -vv
```

```bash
forge test --gas-report --match-path test/Caldera.t.sol
```

The cross-runtime determinism gate (generates fresh cases, then replays them
on the EVM):

```bash
node scripts/parity-check.mjs --cases 96
```

The director's validation gate, including the adversarial payloads:

```bash
node scripts/test-director.mjs
```

Browser QA — boots headless Chromium, places every structure type, runs a
wave, cycles all six inspector modes, verifies a replay, and writes the
screenshots in `docs/`:

```bash
node scripts/qa-playwright.mjs
```

Run the client locally (any static server; the page is two files):

```bash
python3 -m http.server 3000
```

Run the scenario director:

```bash
cp .env.example .env && GEMINI_API_KEY=your_key node indexer/director-service.mjs
```

If you fork this, GitHub Pages has to be switched on once by hand — Settings
→ Pages → Source: **GitHub Actions**. The workflow asks `configure-pages` to
enable it automatically, but `GITHUB_TOKEN` is usually not permitted to create
a Pages site, and the deploy job fails with *"Resource not accessible by
integration"* until a human flips the switch. The four verification jobs run
regardless.

Deploy to a testnet with a throwaway key:

```bash
forge script script/Deploy.s.sol:DeployCaldera --rpc-url "$RPC_URL" --broadcast
```

---

## Controls

| Input | Action |
|---|---|
| Click terrain | Place the selected structure |
| `1`–`5` | Raise Dike · Carve Channel · Condenser · Basalt Conduit · Detonate Plug |
| Drag | Orbit · **Shift**-drag or right-drag to pan · wheel to zoom |
| `Space` | Trigger the next eruption wave |
| `Z` / `R` | Undo the last action / reset the sector |
| `B` | Cycle the shader inspector |

Two-finger pinch and drag work on touch devices.

![Mobile](docs/hero-mobile.jpg)

---

## Security notes

- `.env` is gitignored and never committed; `.env.example` holds placeholders only.
- `GEMINI_API_KEY` is server-side only. No key of any kind appears in
  `index.html` or in git history.
- CI scans the published surface for credential-shaped **values** on every push.
  It matches values rather than variable names deliberately — this README and
  the client both mention `GEMINI_API_KEY` while explaining that it stays on the
  server, and a name-based grep would fail the build for saying so.
- `claimStarterSector` seeds from `keccak256(msg.sender, tokenId, domain)`, not
  from a block value. Block-derived randomness is miner-influenced and
  `forge lint` flags it as `weak-prng`.
- Use a throwaway deployer key funded from a faucet. Never a key holding real funds.

## Stack

Solidity 0.8.24 · OpenZeppelin Contracts v5 · Foundry 1.11 · raw WebGL2 /
GLSL ES 3.00 · Node.js 22 · `@google/genai` · Playwright · GitHub Actions →
GitHub Pages

## License

MIT
