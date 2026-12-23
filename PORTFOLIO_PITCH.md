# Caldera — engineering notes

Written for a reviewer deciding whether the work behind
[the demo](https://iamdanielyun.github.io/caldera/) is senior-level. It is the
post-mortem, not the sales page; the things that went wrong are in here
alongside the things that worked.

---

## What the project actually claims

One claim, and everything else exists to support it:

> The same simulation rules execute bit-identically in a browser, in Node, and
> on the EVM, and that is proven automatically on every push.

That matters because it is the precondition for a class of on-chain game that
mostly does not exist. If a contract can re-execute a player's replay and
arrive at the same state hash the client showed them, the client never has to
be trusted with the score. If it cannot, you are back to signed oracles.

Everything downstream — the commit–reveal arena, the NFT that stores a replay
root, the invariant suite — is only meaningful because the determinism holds.

---

## The three problems worth describing

### 1. Getting 46 M gas down to 21 M without breaking determinism

The first working version of `CalderaSimLib.simulate` cost **46.3 M gas** for a
full five-wave replay. A mainnet block is 30 M. The feature did not exist.

What made this harder than normal optimisation: every change had to be verified
against the JavaScript kernel afterwards, because a faster Solidity
implementation that computes a different answer is not an optimisation, it is a
desync. The parity harness existed before the optimisation work started, and
was run after every single step.

| Step | Gas | What changed |
|---|---:|---|
| Baseline | 46.3 M | Straightforward port of the JS |
| Cache the noise lattice | 37.5 M | Genesis was evaluating 12,288 lattice points for 115 distinct nodes |
| Pack 5 arrays into 1 | 35.2 M | `uint8[1024]` ×5 → one `uint256[1024]` whose low 32 bits *are* the hash serialisation word |
| Raw memory pointers | 30.4 M | `assembly ("memory-safe")` `mload`/`mstore`, skipping Solidity's per-access bounds check |
| `unchecked` | 22.7 M | Only where the bound is already proven by a prior check |
| Shift divmod + raw active list | **21.0 M** | `GRID` is 32, so `/` and `%` are a shift and a mask |

Two of these are worth more than their line count.

**Packing the cell word.** The state hash originally walked all eight spires
per tile to find whether this tile held one — 2.29 M gas for a single hash.
Moving `spireHp` into bits 24–27 of the packed cell word turned the hash into a
mask-and-pack over a word that was already in the right layout: **171 k**. The
serialisation format and the storage format became the same thing.

**The counter-intuitive result.** A fully fortified board (128 actions) costs
*less* than an empty one — 20.6 M against 21.0 M. Dikes and condensers stop
lava spreading, the active set the tick loop walks stays small, and cost tracks
wetted area rather than player input. I did not predict this; the measurement
found it, and it is now in the contract's own documentation because the next
person to raise `MAX_WAVES` will need to know cost is not linear in the thing
it looks linear in.

### 2. Making the invariants capable of failing

Four stateful invariants run over 4,096 handler calls. They all passed on the
first run, which is exactly when a test suite is least trustworthy.

One of them deserved the suspicion. My first version of
`invariant_ZeroStuckCommitAfterSettlement` checked, after the fact, that no
settled `(player, sector)` pair had a live commit — but a *new* commit by the
same player on the same sector is perfectly legal, so I had written:

```solidity
assertGe(uint256(c.blockNumber), 0, "any surviving commit must be fresh");
```

That cannot fail. It is a `uint256` compared against zero. It read like
coverage and tested nothing.

The fix was to move the observation to the only moment where it is
unambiguous — inside the handler, in the same call that settled the run — and
compare counters:

```solidity
if (arena.openCommit(a, sectorId).hash == bytes32(0)) clearedAtSettlement += 1;
// ...
assertEq(handler.clearedAtSettlement(), handler.settleCount());
```

Then I mutation-tested all four by deleting the guard each one protects:

```
removed `delete commits[...]`            → 0 != 1
removed the bestScore monotonicity guard → 1938 != 1941
removed the burn branch of _update       → 1679 != 1678
```

The parity gate got the same treatment: changing `intensity * 14` to
`intensity * 15` in the Solidity kernel makes it fail with the exact case
named. A gate nobody has seen fail is a gate nobody knows works.

### 3. Shipping a renderer that tells the truth about itself

The engine reports FPS, frame time, draw calls and instance count in a HUD.
The first version of that HUD measured frame time by timing the JavaScript
inside the `requestAnimationFrame` callback. It read **0.20 ms** while the page
ran at 10 fps.

Both numbers were correct and the pairing was a lie: the GPU runs
asynchronously, so timing the JS half of a frame measures how quickly you
finished issuing commands, not how long the frame took. The HUD now reports the
wall-clock interval and keeps the CPU figure separately, labelled, for the QA
harness. The README says which is which and notes that the CI frame rate is a
software rasteriser measuring the CI runner.

A performance HUD that flatters itself is worse than no HUD, because someone
will optimise against it.

---

## Things that went wrong

**I placed the spires where lava could not reach them.** The first playable
build had all eight relay spires surviving every scenario at every intensity,
because I had seeded them on the crater *rim* — at radius 18–27, where the
terrain is 210 high and lava, which runs downhill, never arrives. The game had
no failure state. Moving them to radius 8–20, inside the bowl and downhill of
the vents, produced the actual difficulty curve: 5/8 survive undefended against
8/8 defended. Worth noting that the bug was invisible in the tests — every
contract test passed throughout. Only playing it found it.

**I shipped a bit-packing scheme that could not survive a texture sampler.**
Dike and pylon levels were packed into one byte as `dike * 16 + pylon * 4` and
decoded in the shader with `floor` and `mod`. That works under `NEAREST` and
produces garbage under `LINEAR`, which is what the terrain needs for a smooth
surface. The fix was one field per channel. The lesson is that a packing scheme
has to account for every stage that will touch the data, and a GPU sampler
interpolating between two packed bytes is not a stage I had thought about.

**My first mutation test did not mutate anything.** The `sed` pattern did not
match the source, so the "mutation" ran against unmodified code and reported
`PARITY OK`. I had almost written that up as evidence the gate worked. The
`grep -c` that returned `0` is the only reason I noticed. Verification steps
need their own verification.

**`patch` is a reserved word in GLSL ES 3.00.** Cost me one compile cycle, and
is the reason the shader compiler's error handler in `index.html` prints the
offending source line with context instead of dumping 300 lines of GLSL.

---

## Deliberate trade-offs

**The client replays from genesis on every state change.** Each placement
re-runs the whole simulation — about 4 ms — rather than mutating a cached
board. That is obviously wasteful, and it is the right call: the board on
screen is *literally* `simulate(seed, scenario, actions)`, so there is no
second implementation of the rules in the renderer that could drift from the
first. The wave loop is a pure fold, which I verified empirically — a k-wave
run is bit-identical to the first k waves of an n-wave run — so a truncated
replay is exactly the prefix the contract will later verify.

**Two deliberate divergences between the runtimes.** The integer square root
uses different algorithms in JS and Solidity, and the lattice caching strategy
differs. Both are documented at the top of `caldera-sim.mjs`. The parity
contract is over *values*, not instruction sequences; pretending otherwise
would mean writing worse Solidity to match an irrelevant implementation detail
of the JavaScript.

**`MAX_WAVES = 5`, `MAX_TICKS = 6`.** Chosen by gas measurement, not game
design. A six-wave season would be a better game and would not fit in a block.
The constraint is documented in the contract next to the numbers that produced
it, so the next person does not have to rediscover it.

**Vertical exaggeration.** The terrain is drawn at roughly 2.5× true relief.
Real calderas are shallow enough to read as domes in a perspective view, and
the game is entirely about the bowl.

---

## What I would do next

- **A fuzz campaign against the *pair*, not each side.** The parity gate uses
  pseudorandom cases from a seeded generator. A coverage-guided fuzzer that
  mutated toward divergence would be strictly better, and `forge`'s fuzzer
  cannot cross the language boundary.
- **Merkle-ise the action log.** `settleRun` currently takes the full
  `uint32[]`. For long replays a root plus a proof of the actions that actually
  fired would cut calldata substantially.
- **The erosion bake could feed the simulation.** Right now it is decoration:
  the GPU pass generates detail normals and sediment but has no influence on
  gameplay, because anything that touched the simulation would have to be
  reproducible on the EVM. A fixed-point erosion pass in the kernel, with the
  GPU version as a visualisation of it, is the honest way to do it.
- **Batch settlement.** Five replays verified in one transaction amortises the
  3.6 M genesis cost across all of them when they share a seed.

---

## Résumé lines

- Built a deterministic simulation kernel executing bit-identically across
  JavaScript, Node and the EVM, with a CI gate that cross-checks 96 randomised
  multi-wave replays per push against `keccak256` state hashes; mutation-tested
  to confirm a one-constant divergence fails the build.
- Reduced on-chain replay verification from 46.3 M to 21.0 M gas (−55%) through
  measured optimisation — bit-packed `uint256` cell words, cached procedural
  lattices, `memory-safe` assembly accessors, bounds-proven `unchecked` — with
  cross-runtime parity re-verified after every step.
- Wrote a six-pass WebGL2 / GLSL ES 3.00 renderer with no rendering framework:
  GPU hydraulic erosion bake, 2048² PCF shadow map, triplanar terrain
  splatting, dual-phase flow-map lava, instanced props on pooled ring buffers,
  HDR bloom and ACES tone mapping, with a six-mode G-buffer inspector.
- Designed a commit–reveal replay verifier in Solidity 0.8.24 / OpenZeppelin v5
  with burn-authority isolation and four handler-based stateful invariants over
  4,096 calls; mutation-tested each invariant by removing the guard it protects.
- Integrated an LLM scenario director behind a validation gate that clamps
  every model-authored parameter to contract-safe bounds and round-trips it
  through the on-chain encoder before serving, with deterministic presets as
  the offline path; tested against adversarial model output.

---

*Source: [github.com/iamdanielyun/caldera](https://github.com/iamdanielyun/caldera)*
