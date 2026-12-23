// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, StdInvariant, console} from "forge-std/Test.sol";
import {CalderaSimLib as L} from "../contracts/CalderaSimLib.sol";
import {CalderaMaterials1155} from "../contracts/CalderaMaterials1155.sol";
import {CalderaSector721} from "../contracts/CalderaSector721.sol";
import {CalderaArena} from "../contracts/CalderaArena.sol";

/**
 * @title  CalderaHandler
 * @notice Bounded action surface for the stateful invariant campaign.
 *
 * @dev    The fuzzer drives these entry points in arbitrary sequences. Each
 *         one bounds its inputs into the legal range rather than reverting,
 *         so depth is spent exercising real state transitions instead of
 *         bouncing off argument validation.
 *
 *         The handler also keeps its own shadow accounting — every actor it
 *         has ever touched, and the highest score it has seen settle on each
 *         sector. The invariants compare the contracts against that shadow,
 *         which is the part a bug cannot quietly corrupt.
 */
contract CalderaHandler is Test {
    CalderaMaterials1155 public immutable materials;
    CalderaSector721 public immutable sectors;
    CalderaArena public immutable arena;
    address public immutable owner;

    address[4] public actors;
    uint256[] public sectorIds;

    /// @dev Highest score the handler has observed settle, per sector.
    mapping(uint256 sectorId => uint32) public seenBestScore;
    /// @dev Every (actor, sector) pair that has completed a settlement.
    address[] public settledActors;
    uint256[] public settledSectors;

    uint256 public settleCount;
    uint256 public commitCount;
    /// @dev Incremented only when the commit was observed cleared in the
    ///      same call that settled it. The invariant compares it to
    ///      settleCount; checking after the fact cannot distinguish a stuck
    ///      commit from a legitimate new one.
    uint256 public clearedAtSettlement;

    bytes32 internal constant SALT = keccak256("invariant-salt");

    constructor(
        CalderaMaterials1155 m,
        CalderaSector721 s,
        CalderaArena a,
        address o,
        address[4] memory who
    ) {
        materials = m;
        sectors = s;
        arena = a;
        owner = o;
        actors = who;
    }

    function actorCount() external pure returns (uint256) {
        return 4;
    }

    function sectorCount() external view returns (uint256) {
        return sectorIds.length;
    }

    function settledCount() external view returns (uint256) {
        return settledActors.length;
    }

    function _actor(uint256 seed) internal view returns (address) {
        return actors[seed % 4];
    }

    /* ------------------------------------------------------------------ *
     * Handler actions
     * ------------------------------------------------------------------ */

    function hClaimPouch(uint256 seed) external {
        address a = _actor(seed);
        if (materials.pouchClaimed(a)) return;
        vm.prank(a);
        materials.claimStarterPouch();
    }

    function hMint(uint256 seed, uint256 rawId, uint256 rawAmount) external {
        address a = _actor(seed);
        uint256 id = bound(rawId, 1, 3);
        uint256 amount = bound(rawAmount, 0, 5_000);
        vm.prank(owner);
        materials.mint(a, id, amount);
    }

    function hTransfer(uint256 fromSeed, uint256 toSeed, uint256 rawId, uint256 rawAmount) external {
        address from = _actor(fromSeed);
        address to = _actor(toSeed);
        uint256 id = bound(rawId, 1, 3);
        uint256 have = materials.balanceOf(from, id);
        if (have == 0 || from == to) return;
        uint256 amount = bound(rawAmount, 1, have);
        vm.prank(from);
        materials.safeTransferFrom(from, to, id, amount, "");
    }

    function hBurnOwn(uint256 seed, uint256 rawId, uint256 rawAmount) external {
        address a = _actor(seed);
        uint256 id = bound(rawId, 1, 3);
        uint256 have = materials.balanceOf(a, id);
        if (have == 0) return;
        uint256 amount = bound(rawAmount, 1, have);
        vm.prank(a);
        materials.burnFrom(a, id, amount);
    }

    function hMintSector(uint256 seed, uint256 rawHazard) external {
        if (sectorIds.length >= 4) return;
        address a = _actor(seed);
        uint8 hazard = uint8(bound(rawHazard, 1, 5));
        vm.prank(owner);
        uint256 id = sectors.mintSector(a, keccak256(abi.encodePacked("inv", seed)), hazard);
        sectorIds.push(id);
    }

    /// @dev Commit and settle in one handler call, with a bounded random log.
    function hPlayRun(uint256 actorSeed, uint256 sectorSeed, uint256 actionSeed, uint256 rawCount) external {
        if (sectorIds.length == 0) return;
        address a = _actor(actorSeed);
        uint256 sectorId = sectorIds[sectorSeed % sectorIds.length];

        uint256 count = bound(rawCount, 0, 10);
        uint32[] memory actions = new uint32[](count);
        uint256 h = actionSeed;
        for (uint256 i = 0; i < count; ++i) {
            h = uint256(keccak256(abi.encodePacked(h, i)));
            uint32 tile = uint32(h % 1024);
            uint32 op = uint32((h >> 16) % 5);
            uint32 param = uint32((h >> 32) % 1024);
            uint32 wave = uint32((h >> 48) % 3);
            actions[i] = (wave << 24) | (param << 14) | (op << 10) | tile;
        }

        // Give the actor enough stock that settlement is not starved; the
        // supply invariant tracks every unit either way.
        vm.startPrank(owner);
        materials.mint(a, 1, 64);
        materials.mint(a, 2, 64);
        materials.mint(a, 3, 64);
        vm.stopPrank();

        bytes32 commitHash = keccak256(abi.encodePacked(a, sectorId, actions, SALT));
        vm.prank(a);
        arena.commitRun(sectorId, commitHash);
        commitCount += 1;

        vm.roll(vm.getBlockNumber() + 1);

        vm.prank(a);
        try arena.settleRun(sectorId, actions, SALT) returns (uint32 score, bytes32) {
            settleCount += 1;
            if (score > seenBestScore[sectorId]) seenBestScore[sectorId] = score;
            settledActors.push(a);
            settledSectors.push(sectorId);
            // Sampled here, not in the invariant: this is the only moment at
            // which a surviving commit is unambiguously the settled one.
            if (arena.openCommit(a, sectorId).hash == bytes32(0)) {
                clearedAtSettlement += 1;
            }
        } catch {
            // A failed settlement must leave the commit intact and spend
            // nothing; invariant_ZeroStuckCommitAfterSettlement only asserts
            // over pairs that actually settled.
        }
    }

    /// @dev Let a commit go stale without revealing it.
    function hAbandonCommit(uint256 actorSeed, uint256 sectorSeed) external {
        if (sectorIds.length == 0) return;
        address a = _actor(actorSeed);
        uint256 sectorId = sectorIds[sectorSeed % sectorIds.length];
        vm.prank(a);
        arena.commitRun(sectorId, keccak256(abi.encodePacked("abandoned", a, sectorId)));
        commitCount += 1;
        vm.roll(vm.getBlockNumber() + arena.COMMIT_TTL_BLOCKS() + 1);
    }
}

/**
 * @title CalderaInvariants
 * @dev   Stateful campaign over the deployed suite. Depth and run count come
 *        from foundry.toml ([invariant] locally, [profile.ci.invariant] in CI).
 */
contract CalderaInvariants is StdInvariant, Test {
    CalderaMaterials1155 internal materials;
    CalderaSector721 internal sectors;
    CalderaArena internal arena;
    CalderaHandler internal handler;

    address internal owner = makeAddr("inv-owner");

    /// @dev Deliberately small: 2 waves of 2 ticks. The campaign is hunting
    ///      state-machine faults across thousands of sequences, not grinding
    ///      the full 20M-gas replay — the golden vector covers that.
    uint32 internal constant SMALL_SCENARIO = uint32((1 << 24) | (2 << 16) | (2 << 8) | 2);

    function setUp() public {
        vm.startPrank(owner);
        materials = new CalderaMaterials1155("ipfs://inv/{id}.json", owner);
        sectors = new CalderaSector721(owner);
        arena = new CalderaArena(address(materials), address(sectors), SMALL_SCENARIO, owner);
        materials.setBurnAuthority(address(arena), true);
        sectors.setArena(address(arena));
        vm.stopPrank();

        address[4] memory who = [makeAddr("inv-a"), makeAddr("inv-b"), makeAddr("inv-c"), makeAddr("inv-d")];
        handler = new CalderaHandler(materials, sectors, arena, owner, who);

        // Seed one sector so hPlayRun has somewhere to go from call one.
        vm.prank(owner);
        uint256 id = sectors.mintSector(who[0], keccak256("inv-genesis"), 2);
        handler.hMintSector(0, 2);
        targetContract(address(handler));

        bytes4[] memory selectors = new bytes4[](7);
        selectors[0] = CalderaHandler.hClaimPouch.selector;
        selectors[1] = CalderaHandler.hMint.selector;
        selectors[2] = CalderaHandler.hTransfer.selector;
        selectors[3] = CalderaHandler.hBurnOwn.selector;
        selectors[4] = CalderaHandler.hMintSector.selector;
        selectors[5] = CalderaHandler.hPlayRun.selector;
        selectors[6] = CalderaHandler.hAbandonCommit.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: selectors}));
        id; // the seeded sector is reachable through the handler's own list
    }

    /* ================================================================== *
     * 1. Reagents are neither conjured nor lost
     * ================================================================== */

    /**
     * @dev `totalMinted - totalBurned` is maintained inside ERC-1155's
     *      `_update`; the balances it claims to summarise are maintained by
     *      OpenZeppelin. The two can only agree if every mint, burn and
     *      transfer path is accounted for — including the arena's settlement
     *      burns, which are the ones with an incentive to be wrong.
     */
    function invariant_MaterialSupplyConservation() public view {
        for (uint256 id = 1; id <= 3; ++id) {
            uint256 held = 0;
            for (uint256 i = 0; i < 4; ++i) {
                held += materials.balanceOf(handler.actors(i), id);
            }
            held += materials.balanceOf(address(arena), id);
            held += materials.balanceOf(address(handler), id);
            held += materials.balanceOf(owner, id);

            assertEq(
                materials.totalMinted(id) - materials.totalBurned(id),
                held,
                "minted minus burned must equal circulating balances"
            );
            assertGe(materials.totalMinted(id), materials.totalBurned(id), "no negative supply");
        }
    }

    /* ================================================================== *
     * 2. The kernel stays deterministic and inside its field widths
     * ================================================================== */

    /**
     * @dev Two properties in one pass, because they fail together. Running
     *      the same replay twice must give the same hash no matter what the
     *      fuzzer did to chain state beforehand — the simulation is pure, and
     *      this is what proves no storage read leaked into it. The bounds
     *      check then confirms no field overflowed its slice of the packed
     *      cell word, which is the failure mode the `unchecked` blocks in the
     *      hot loop could introduce.
     */
    function invariant_SimDeterminismAndBoundedHeights() public view {
        uint32[] memory actions = new uint32[](3);
        actions[0] = (0 << 24) | (0 << 14) | (0 << 10) | 400; // raise dike
        actions[1] = (0 << 24) | (0 << 14) | (2 << 10) | 401; // condenser
        actions[2] = (1 << 24) | (3 << 14) | (1 << 10) | 402; // carve channel

        bytes32 seed = keccak256("inv-determinism");
        L.Outcome memory a = this.sim(seed, SMALL_SCENARIO, actions);
        L.Outcome memory b = this.sim(seed, SMALL_SCENARIO, actions);
        assertEq(a.stateHash, b.stateHash, "simulation is pure");
        assertEq(a.score, b.score, "score is reproducible");

        assertLe(uint256(a.wavesCleared), L.MAX_WAVES, "waves cleared within envelope");
        assertLe(uint256(a.lavaTotal), L.TILES * L.MAX_LAVA, "total lava within physical cap");

        (uint256 mh, uint256 ml, uint256 md, uint256 mp, uint256 mhp) =
            this.simBounds(seed, SMALL_SCENARIO, actions);
        assertLe(mh, L.MAX_HEIGHT, "height never exceeds its 8-bit slice");
        assertLe(ml, L.MAX_LAVA, "lava never exceeds its 8-bit slice");
        assertLe(md, L.MAX_DIKE, "dike never exceeds its 4-bit slice");
        assertLe(mp, L.MAX_PYLON, "pylon never exceeds its cap");
        assertLe(mhp, L.MAX_SPIRE_HP, "spire hp never exceeds its 4-bit slice");
    }

    /* ================================================================== *
     * 3. Records only ever improve, and only via a verified replay
     * ================================================================== */

    function invariant_BestScoreMonotonic() public view {
        uint256 n = handler.sectorCount();
        for (uint256 i = 0; i < n; ++i) {
            uint256 id = handler.sectorIds(i);
            CalderaSector721.Sector memory s = sectors.sectorOf(id);
            assertEq(
                uint256(s.bestScore),
                uint256(handler.seenBestScore(id)),
                "stored record equals the best score the handler watched settle"
            );
            if (s.bestScore > 0) {
                assertTrue(s.bestReplayRoot != bytes32(0), "a record always carries its replay root");
                assertTrue(s.recordHolder != address(0), "a record always names its holder");
            }
        }
    }

    /* ================================================================== *
     * 4. Settlement always consumes its commit
     * ================================================================== */

    /**
     * @dev A commit that survived its own settlement would be replayable:
     *      the same action log could be settled again, inflating `runsSettled`
     *      and re-burning reagents. `settleRun` deletes it before any external
     *      call precisely so a reentrant receiver cannot get a second pass.
     */
    function invariant_ZeroStuckCommitAfterSettlement() public view {
        // Every settlement the handler completed also saw its commit cleared
        // within the same call. A single stuck commit breaks the equality.
        assertEq(
            handler.clearedAtSettlement(), handler.settleCount(), "every settled run consumed its own commit"
        );

        // Settlements can never outnumber commits: there is no path to a
        // recorded run that did not open one first.
        assertLe(arena.totalRunsSettled(), handler.commitCount(), "no run without a commit");
        assertEq(arena.totalRunsSettled(), handler.settleCount(), "arena and handler agree");

        // Nothing is left mid-settlement: the arena never custodies reagents.
        for (uint256 id = 1; id <= 3; ++id) {
            assertEq(materials.balanceOf(address(arena), id), 0, "arena holds no reagents");
        }
    }

    /* ------------------------------------------------------------------ *
     * calldata bridges
     * ------------------------------------------------------------------ */

    function sim(bytes32 seed, uint32 scenario, uint32[] calldata actions)
        external
        pure
        returns (L.Outcome memory)
    {
        return L.simulate(seed, scenario, actions);
    }

    function simBounds(bytes32 seed, uint32 scenario, uint32[] calldata actions)
        external
        pure
        returns (uint256 mh, uint256 ml, uint256 md, uint256 mp, uint256 mhp)
    {
        (, L.Board memory b) = L.simulateBoard(seed, scenario, actions);
        for (uint256 t = 0; t < L.TILES; ++t) {
            uint256 h = L.heightOf(b, t);
            uint256 lv = L.lavaOf(b, t);
            uint256 d = L.dikeOf(b, t);
            uint256 p = L.pylonOf(b, t);
            uint256 hp = L.spireHpOf(b, t);
            if (h > mh) mh = h;
            if (lv > ml) ml = lv;
            if (d > md) md = d;
            if (p > mp) mp = p;
            if (hp > mhp) mhp = hp;
        }
    }
}
