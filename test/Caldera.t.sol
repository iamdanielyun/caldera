// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, console} from "forge-std/Test.sol";
import {CalderaSimLib as L} from "../contracts/CalderaSimLib.sol";
import {CalderaMaterials1155} from "../contracts/CalderaMaterials1155.sol";
import {CalderaSector721} from "../contracts/CalderaSector721.sol";
import {CalderaArena} from "../contracts/CalderaArena.sol";

/// @dev `simulate` takes `calldata`, so tests reach it through an external call.
contract SimHarness {
    function run(bytes32 seed, uint32 scenario, uint32[] calldata actions)
        external
        pure
        returns (L.Outcome memory)
    {
        return L.simulate(seed, scenario, actions);
    }

    function bounds(bytes32 seed, uint32 scenario, uint32[] calldata actions)
        external
        pure
        returns (uint256 maxHeight, uint256 maxLava, uint256 maxDike, uint256 maxPylon, uint256 maxHp)
    {
        (, L.Board memory b) = L.simulateBoard(seed, scenario, actions);
        for (uint256 t = 0; t < L.TILES; ++t) {
            uint256 h = L.heightOf(b, t);
            uint256 lv = L.lavaOf(b, t);
            uint256 d = L.dikeOf(b, t);
            uint256 p = L.pylonOf(b, t);
            uint256 hp = L.spireHpOf(b, t);
            if (h > maxHeight) maxHeight = h;
            if (lv > maxLava) maxLava = lv;
            if (d > maxDike) maxDike = d;
            if (p > maxPylon) maxPylon = p;
            if (hp > maxHp) maxHp = hp;
        }
    }

    function validateOnly(uint32[] calldata actions) external pure {
        L.validate(actions);
    }
}

contract CalderaTest is Test {
    CalderaMaterials1155 internal materials;
    CalderaSector721 internal sectors;
    CalderaArena internal arena;
    SimHarness internal sim;

    address internal owner = makeAddr("owner");
    address internal player = makeAddr("player");
    address internal attacker = makeAddr("attacker");

    /// @dev 4 waves, intensity 3, 5 ticks, hazard class 2.
    uint32 internal constant SCENARIO = uint32((2 << 24) | (5 << 16) | (3 << 8) | 4);
    bytes32 internal constant SALT = keccak256("pepper");

    function setUp() public {
        vm.startPrank(owner);
        materials = new CalderaMaterials1155("ipfs://reagents/{id}.json", owner);
        sectors = new CalderaSector721(owner);
        arena = new CalderaArena(address(materials), address(sectors), SCENARIO, owner);
        materials.setBurnAuthority(address(arena), true);
        sectors.setArena(address(arena));
        materials.mint(player, materials.SLAG_BLOCK(), 256);
        materials.mint(player, materials.THERMAL_CONDENSER(), 128);
        materials.mint(player, materials.BASALT_CONDUIT(), 64);
        vm.stopPrank();
        sim = new SimHarness();
    }

    /* ================================================================== *
     * Helpers
     * ================================================================== */

    function _mintSector(bytes32 seed) internal returns (uint256 id) {
        vm.prank(owner);
        id = sectors.mintSector(player, seed, 1);
    }

    /// @dev The golden replay: fortify three spires, carve a drain into a
    ///      conduit, then uncork a vent. Mirrored byte-for-byte in
    ///      scripts/parity-check.mjs.
    function _goldenActions() internal pure returns (uint32[] memory a) {
        a = new uint32[](9);
        a[0] = 631;
        a[1] = 2679;
        a[2] = 403;
        a[3] = 2451;
        a[4] = 303;
        a[5] = 2351;
        a[6] = 16827788;
        a[7] = 16780716;
        a[8] = 33559089;
    }

    function _commitAndSettle(uint256 sectorId, uint32[] memory actions)
        internal
        returns (uint32 score, bytes32 stateHash)
    {
        bytes32 h = keccak256(abi.encodePacked(player, sectorId, actions, SALT));
        vm.prank(player);
        arena.commitRun(sectorId, h);
        vm.roll(vm.getBlockNumber() + arena.REVEAL_DELAY_BLOCKS());
        vm.prank(player);
        (score, stateHash) = arena.settleRun(sectorId, actions, SALT);
    }

    /* ================================================================== *
     * 1. Full commit -> reveal -> settle, including tokenURI mutation
     * ================================================================== */

    function testCommitRevealAndSettleUpdatesSectorRecord() public {
        uint256 id = _mintSector(keccak256("CALDERA/GOLDEN/1"));

        string memory before = sectors.tokenURI(id);
        CalderaSector721.Sector memory s0 = sectors.sectorOf(id);
        assertEq(s0.bestScore, 0, "sector starts unscored");
        assertEq(s0.runsSettled, 0, "no runs yet");

        uint32[] memory actions = _goldenActions();
        (uint256 slagBefore, uint256 condBefore, uint256 conduitBefore) = materials.inventoryOf(player);

        (uint32 score, bytes32 stateHash) = _commitAndSettle(id, actions);
        assertGt(score, 0, "verified run scored");
        assertTrue(stateHash != bytes32(0), "state hash produced");

        CalderaSector721.Sector memory s1 = sectors.sectorOf(id);
        assertEq(s1.bestScore, score, "record takes the verified score");
        assertEq(s1.runsSettled, 1, "run counted");
        assertEq(s1.recordHolder, player, "record attributed to the player");
        assertEq(s1.seed, keccak256("CALDERA/GOLDEN/1"), "seed is immutable");

        // Reagents are burned to match exactly what the replay consumed.
        {
            (uint256 slagAfter, uint256 condAfter, uint256 conduitAfter) = materials.inventoryOf(player);
            assertEq(slagBefore - slagAfter, 4, "4 slag blocks consumed");
            assertEq(condBefore - condAfter, 3, "3 condensers consumed");
            assertEq(conduitBefore - conduitAfter, 2, "2 conduits consumed");
        }

        // The on-chain artwork reflects the new record.
        string memory later = sectors.tokenURI(id);
        assertTrue(keccak256(bytes(before)) != keccak256(bytes(later)), "tokenURI mutates on a record");

        // The commit is consumed; the same replay cannot be settled twice.
        CalderaArena.Commit memory open = arena.openCommit(player, id);
        assertEq(open.hash, bytes32(0), "commit cleared after settlement");
        vm.prank(player);
        vm.expectRevert(CalderaArena.NoOpenCommit.selector);
        arena.settleRun(id, actions, SALT);
    }

    /* ================================================================== *
     * 2. Front-running, premature reveal and stale commit guards
     * ================================================================== */

    function testRevertsInvalidRevealOrExpiredCommit() public {
        uint256 id = _mintSector(keccak256("sector/guards"));
        uint32[] memory actions = _goldenActions();
        bytes32 good = keccak256(abi.encodePacked(player, id, actions, SALT));

        // Revealing in the commit block would let a mempool watcher copy the
        // log and land both transactions together.
        vm.prank(player);
        arena.commitRun(id, good);
        vm.prank(player);
        vm.expectRevert(CalderaArena.CommitTooFresh.selector);
        arena.settleRun(id, actions, SALT);

        // Wrong salt does not open the commit.
        vm.roll(vm.getBlockNumber() + 1);
        vm.prank(player);
        vm.expectRevert(CalderaArena.InvalidRevealHash.selector);
        arena.settleRun(id, actions, keccak256("wrong"));

        // Neither does a different action log.
        uint32[] memory tampered = _goldenActions();
        tampered[0] = tampered[0] + 1;
        vm.prank(player);
        vm.expectRevert(CalderaArena.InvalidRevealHash.selector);
        arena.settleRun(id, tampered, SALT);

        // Nor can another player reveal someone else's commit: the hash is
        // bound to msg.sender.
        vm.prank(attacker);
        vm.expectRevert(CalderaArena.NoOpenCommit.selector);
        arena.settleRun(id, actions, SALT);

        // Past the TTL the commit is dead.
        vm.roll(vm.getBlockNumber() + arena.COMMIT_TTL_BLOCKS());
        vm.prank(player);
        vm.expectRevert(CalderaArena.CommitExpired.selector);
        arena.settleRun(id, actions, SALT);
    }

    /* ================================================================== *
     * 3. Burn authority is not implied by operator approval
     * ================================================================== */

    function testRevertsUnauthorizedMaterialBurn() public {
        uint256 slagId = materials.SLAG_BLOCK();

        // A plain third party cannot burn.
        bytes memory expected =
            abi.encodeWithSelector(CalderaMaterials1155.UnauthorizedBurner.selector, attacker);
        vm.prank(attacker);
        vm.expectRevert(expected);
        materials.burnFrom(player, slagId, 1);

        // Full operator approval moves tokens but still does not burn them.
        vm.prank(player);
        materials.setApprovalForAll(attacker, true);
        vm.prank(attacker);
        vm.expectRevert(expected);
        materials.burnFrom(player, slagId, 1);

        // Even the owner needs explicit burn authority.
        bytes memory ownerExpected =
            abi.encodeWithSelector(CalderaMaterials1155.UnauthorizedBurner.selector, owner);
        vm.prank(owner);
        vm.expectRevert(ownerExpected);
        materials.burnFrom(player, slagId, 1);

        // The arena has it, and holders may always burn their own.
        uint256 before = materials.balanceOf(player, slagId);
        vm.prank(address(arena));
        materials.burnFrom(player, slagId, 3);
        vm.prank(player);
        materials.burnFrom(player, slagId, 2);
        assertEq(materials.balanceOf(player, slagId), before - 5, "only authorised burns landed");
        assertEq(materials.totalBurned(slagId), 5, "supply accounting followed");
    }

    /* ================================================================== *
     * 4. Fuzzed action encoding: out-of-range tiles and opcodes
     * ================================================================== */

    function testRevertsIllegalCoordsAndOpcodes(uint16 rawTile, uint8 rawOp, uint16 param) public {
        uint16 tile = uint16(bound(uint256(rawTile), 0, 4095));
        uint8 op = uint8(bound(uint256(rawOp), 0, 15));
        uint32 packed =
            uint32((uint32(param & 0x3ff) << 14) | (uint32(op & 0xf) << 10) | uint32(tile & 0x3ff));

        uint32[] memory one = new uint32[](1);
        one[0] = packed;

        // The ten-bit tile field cannot express an out-of-range tile, which is
        // the point of the encoding: illegal coordinates are unrepresentable
        // rather than merely rejected.
        (uint16 dTile, uint8 dOp,,) = this.decode(packed);
        assertLt(dTile, 1024, "tile field is bounded by construction");

        if (dOp > L.OP_MAX) {
            vm.expectRevert(abi.encodeWithSelector(L.InvalidActionOpcode.selector, dOp));
            sim.validateOnly(one);
        } else {
            sim.validateOnly(one);
        }

        // Over-long logs are rejected outright.
        uint32[] memory tooMany = new uint32[](L.MAX_ACTIONS + 1);
        vm.expectRevert(L.MaxActionsExceeded.selector);
        sim.validateOnly(tooMany);
    }

    function decode(uint32 a) external pure returns (uint16, uint8, uint16, uint8) {
        return L.unpackAction(a);
    }

    /* ================================================================== *
     * 5. The golden vector — the number Node and the EVM must agree on
     * ================================================================== */

    function testDeterministicGoldenVector() public view {
        bytes32 seed = keccak256("CALDERA/GOLDEN/1");
        assertEq(seed, 0xa61cb578ccd26046913319f4775ff6d39516cce911eceecec9b7d77022817b2b, "seed derivation");

        L.Outcome memory o = sim.run(seed, SCENARIO, _goldenActions());

        // Produced by sim/caldera-sim.mjs and re-checked every CI run by
        // scripts/parity-check.mjs. If this line fails, the two runtimes have
        // drifted and every stored replay root is suspect.
        assertEq(
            o.stateHash,
            0x21573ee9c82fb830ba2972d8cd25f8bf56490acbfe338430e701d624f31d3431,
            "cross-runtime state hash"
        );
        assertEq(o.score, 4178, "score");
        assertEq(o.wavesCleared, 4, "waves cleared");
        assertEq(o.lavaTotal, 3601, "lava remaining");
        assertEq(o.costSlag, 4, "slag cost");
        assertEq(o.costCondenser, 3, "condenser cost");
        assertEq(o.costConduit, 2, "conduit cost");
        assertEq(
            o.monumentMask[1],
            0x100000000000000000000000000000000000000000000000010800000000000,
            "monument mask word 1"
        );
        assertEq(
            o.monumentMask[2],
            0x8000000080000000000000000000000800000000002000000000000000000,
            "monument mask word 2"
        );
    }

    /* ================================================================== *
     * Supporting tests
     * ================================================================== */

    /// @dev The two runtimes use different sqrt algorithms on purpose; this
    ///      checks they agree across every value a board can produce.
    function testIsqrtMatchesExactly() public pure {
        for (uint256 n = 0; n <= 2000; ++n) {
            uint256 r = L.isqrt(n);
            assertLe(r * r, n, "floor");
            assertGt((r + 1) * (r + 1), n, "tight");
        }
    }

    function testSimulationStaysWithinFieldBounds() public view {
        uint32[] memory actions = _goldenActions();
        (uint256 mh, uint256 ml, uint256 md, uint256 mp, uint256 mhp) =
            sim.bounds(keccak256("CALDERA/GOLDEN/1"), SCENARIO, actions);
        assertLe(mh, L.MAX_HEIGHT, "height cap");
        assertLe(ml, L.MAX_LAVA, "lava cap");
        assertLe(md, L.MAX_DIKE, "dike cap");
        assertLe(mp, L.MAX_PYLON, "pylon cap");
        assertLe(mhp, L.MAX_SPIRE_HP, "spire hp cap");
    }

    function testStarterClaimsAreOneShot() public {
        vm.prank(attacker);
        materials.claimStarterPouch();
        vm.prank(attacker);
        vm.expectRevert(abi.encodeWithSelector(CalderaMaterials1155.PouchAlreadyClaimed.selector, attacker));
        materials.claimStarterPouch();

        vm.prank(attacker);
        uint256 id = sectors.claimStarterSector();
        assertEq(sectors.ownerOf(id), attacker, "starter sector minted");
        vm.prank(attacker);
        vm.expectRevert(
            abi.encodeWithSelector(CalderaSector721.StarterSectorAlreadyClaimed.selector, attacker)
        );
        sectors.claimStarterSector();
    }

    function testOnlyArenaWritesSectorRecords() public {
        uint256 id = _mintSector(keccak256("sector/acl"));
        uint256[4] memory mask;
        vm.prank(attacker);
        vm.expectRevert(abi.encodeWithSelector(CalderaSector721.NotArena.selector, attacker));
        sectors.recordRun(id, attacker, 999999, 5, bytes32(uint256(1)), mask);

        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(CalderaSector721.NotArena.selector, owner));
        sectors.recordRun(id, owner, 999999, 5, bytes32(uint256(1)), mask);
    }

    function testWeakerRunDoesNotDisplaceTheRecord() public {
        uint256 id = _mintSector(keccak256("CALDERA/GOLDEN/1"));
        (uint32 strong,) = _commitAndSettle(id, _goldenActions());

        uint32[] memory none = new uint32[](0);
        _commitAndSettle(id, none);

        CalderaSector721.Sector memory s = sectors.sectorOf(id);
        assertEq(s.bestScore, strong, "best score is monotonic");
        assertEq(s.runsSettled, 2, "both runs counted");
    }

    function testTokenURIRendersOffline() public {
        uint256 id = _mintSector(keccak256("sector/render"));
        string memory uri = sectors.tokenURI(id);
        assertTrue(bytes(uri).length > 1000, "metadata produced");
        assertEq(
            keccak256(bytes(_slice(uri, 0, 29))),
            keccak256("data:application/json;base64,"),
            "data URI prefix"
        );
    }

    function testRevertsZeroAddressWiring() public {
        vm.expectRevert(CalderaArena.ZeroAddress.selector);
        new CalderaArena(address(0), address(sectors), SCENARIO, owner);
        vm.expectRevert(CalderaArena.ZeroAddress.selector);
        new CalderaArena(address(materials), address(0), SCENARIO, owner);
        vm.prank(owner);
        vm.expectRevert(CalderaSector721.ZeroAddress.selector);
        sectors.setArena(address(0));
    }

    function _slice(string memory src, uint256 from, uint256 len) private pure returns (string memory) {
        bytes memory b = bytes(src);
        bytes memory out = new bytes(len);
        for (uint256 i = 0; i < len; ++i) {
            out[i] = b[from + i];
        }
        return string(out);
    }
}
