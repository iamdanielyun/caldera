// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {CalderaSimLib} from "./CalderaSimLib.sol";
import {CalderaMaterials1155} from "./CalderaMaterials1155.sol";
import {CalderaSector721} from "./CalderaSector721.sol";

/**
 * @title  CalderaArena
 * @notice Verified replay submission: commit, wait, reveal, re-execute.
 *
 * @dev    The contract never takes a player's word for a score. `settleRun`
 *         re-runs the entire replay through CalderaSimLib and scores what it
 *         computed, not what was submitted.
 *
 *         The two-step commit-reveal exists because the reveal transaction
 *         carries the full action log in calldata. Without a commit, anyone
 *         watching the mempool could copy a winning log and submit it first.
 *         Committing to `keccak256(player, sectorId, actions, salt)` binds the
 *         log to its author before it is visible, and the mandatory delay
 *         means a copied reveal cannot land in the same block.
 */
contract CalderaArena is Ownable {
    /* ------------------------------------------------------------------ *
     * Types
     * ------------------------------------------------------------------ */

    struct Commit {
        bytes32 hash;
        uint64 blockNumber;
        uint32 scenario; // snapshotted so a season change cannot alter a run
    }

    struct Record {
        address player;
        uint32 score;
        uint16 wavesCleared;
        bytes32 finalStateHash;
    }

    /// @notice Blocks that must pass before a commit may be revealed.
    uint64 public constant REVEAL_DELAY_BLOCKS = 1;
    /// @notice Blocks after which a commit expires and must be remade.
    uint64 public constant COMMIT_TTL_BLOCKS = 256;

    /* ------------------------------------------------------------------ *
     * State
     * ------------------------------------------------------------------ */

    CalderaMaterials1155 public immutable materials;
    CalderaSector721 public immutable sectors;

    /// @dev One open commit per (player, sector): a second overwrites the first.
    mapping(address player => mapping(uint256 sectorId => Commit)) public commits;
    mapping(uint256 sectorId => Record[]) private _leaderboard;
    mapping(uint256 sectorId => uint32) public seasonScenario;

    uint32 public defaultScenario;
    uint256 public totalRunsSettled;

    /* ------------------------------------------------------------------ *
     * Events & errors
     * ------------------------------------------------------------------ */

    event RunCommitted(address indexed player, uint256 indexed sectorId, bytes32 commitHash, uint32 scenario);
    event RunSettled(uint256 indexed sectorId, address indexed player, uint32 score, bytes32 finalStateHash);
    event ScenarioUpdated(uint256 indexed sectorId, uint32 scenario);
    event DefaultScenarioUpdated(uint32 scenario);

    error ZeroAddress();
    error CommitExpired();
    error CommitTooFresh();
    error InvalidRevealHash();
    error NoOpenCommit();
    error UnknownSector(uint256 sectorId);

    constructor(address materialsAddress, address sectorsAddress, uint32 scenario, address initialOwner)
        Ownable(initialOwner)
    {
        if (materialsAddress == address(0) || sectorsAddress == address(0)) revert ZeroAddress();
        materials = CalderaMaterials1155(materialsAddress);
        sectors = CalderaSector721(sectorsAddress);
        defaultScenario = scenario;
    }

    /* ------------------------------------------------------------------ *
     * Season configuration
     * ------------------------------------------------------------------ */

    function setDefaultScenario(uint32 scenario) external onlyOwner {
        defaultScenario = scenario;
        emit DefaultScenarioUpdated(scenario);
    }

    function setSeasonScenario(uint256 sectorId, uint32 scenario) external onlyOwner {
        seasonScenario[sectorId] = scenario;
        emit ScenarioUpdated(sectorId, scenario);
    }

    function scenarioFor(uint256 sectorId) public view returns (uint32) {
        uint32 s = seasonScenario[sectorId];
        return s == 0 ? defaultScenario : s;
    }

    /* ------------------------------------------------------------------ *
     * Step 1 — commit
     * ------------------------------------------------------------------ */

    /**
     * @notice Lock in a replay before revealing it.
     * @param  commitHash keccak256(abi.encodePacked(player, sectorId, actions, salt))
     * @dev    The active scenario is snapshotted here, so a season change
     *         between commit and reveal cannot invalidate a run in flight.
     */
    function commitRun(uint256 sectorId, bytes32 commitHash) external {
        if (sectors.ownerOf(sectorId) == address(0)) revert UnknownSector(sectorId);
        uint32 scenario = scenarioFor(sectorId);
        // `block.number` exceeding 2^64 is some 580 billion years away at
        // one block per second.
        // forge-lint: disable-next-line(unsafe-typecast)
        uint64 bn = uint64(block.number);
        commits[msg.sender][sectorId] = Commit({hash: commitHash, blockNumber: bn, scenario: scenario});
        emit RunCommitted(msg.sender, sectorId, commitHash, scenario);
    }

    /* ------------------------------------------------------------------ *
     * Step 2 — reveal, verify, settle
     * ------------------------------------------------------------------ */

    /**
     * @notice Reveal a committed replay; the contract re-executes it and
     *         records whatever it independently computed.
     * @dev    Order is deliberate. The commit is checked and cleared first,
     *         so a reentrant ERC-1155 or ERC-721 receiver hook cannot replay
     *         the same commit — that is what invariant_ZeroStuckCommitAfter-
     *         Settlement fuzzes. Reagent burns run last, after the record is
     *         written; a short balance still reverts the whole settlement.
     */
    function settleRun(uint256 sectorId, uint32[] calldata packedActions, bytes32 salt)
        external
        returns (uint32 score, bytes32 finalStateHash)
    {
        // --- checks -------------------------------------------------------
        Commit memory c = commits[msg.sender][sectorId];
        if (c.hash == bytes32(0)) revert NoOpenCommit();
        if (block.number < uint256(c.blockNumber) + REVEAL_DELAY_BLOCKS) revert CommitTooFresh();
        if (block.number > uint256(c.blockNumber) + COMMIT_TTL_BLOCKS) revert CommitExpired();

        bytes32 expected = keccak256(abi.encodePacked(msg.sender, sectorId, packedActions, salt));
        if (expected != c.hash) revert InvalidRevealHash();

        // --- effects ------------------------------------------------------
        // Cleared before any external call, so the commit cannot be reused.
        delete commits[msg.sender][sectorId];

        CalderaSector721.Sector memory s = sectors.sectorOf(sectorId);
        CalderaSimLib.Outcome memory o = CalderaSimLib.simulate(s.seed, c.scenario, packedActions);

        score = o.score;
        finalStateHash = o.stateHash;

        _leaderboard[sectorId].push(
            Record({
                player: msg.sender, score: o.score, wavesCleared: o.wavesCleared, finalStateHash: o.stateHash
            })
        );
        totalRunsSettled += 1;

        emit RunSettled(sectorId, msg.sender, o.score, o.stateHash);

        // --- interactions -------------------------------------------------
        sectors.recordRun(sectorId, msg.sender, o.score, o.wavesCleared, expected, o.monumentMask);
        _burnDeclared(o);
    }

    /// @dev Burn exactly what the replay consumed, as the simulation tallied it.
    function _burnDeclared(CalderaSimLib.Outcome memory o) private {
        if (o.costSlag > 0) {
            materials.burnFrom(msg.sender, materials.SLAG_BLOCK(), o.costSlag);
        }
        if (o.costCondenser > 0) {
            materials.burnFrom(msg.sender, materials.THERMAL_CONDENSER(), o.costCondenser);
        }
        if (o.costConduit > 0) {
            materials.burnFrom(msg.sender, materials.BASALT_CONDUIT(), o.costConduit);
        }
    }

    /* ------------------------------------------------------------------ *
     * Views
     * ------------------------------------------------------------------ */

    /// @notice Dry-run a replay without spending anything. Free via eth_call.
    function previewRun(uint256 sectorId, uint32[] calldata packedActions)
        external
        view
        returns (CalderaSimLib.Outcome memory)
    {
        CalderaSector721.Sector memory s = sectors.sectorOf(sectorId);
        return CalderaSimLib.simulate(s.seed, scenarioFor(sectorId), packedActions);
    }

    function leaderboardLength(uint256 sectorId) external view returns (uint256) {
        return _leaderboard[sectorId].length;
    }

    function leaderboardAt(uint256 sectorId, uint256 index) external view returns (Record memory) {
        return _leaderboard[sectorId][index];
    }

    function openCommit(address player, uint256 sectorId) external view returns (Commit memory) {
        return commits[player][sectorId];
    }

    /// @notice The commit hash a client must produce for `commitRun`.
    function commitHashFor(address player, uint256 sectorId, uint32[] calldata packedActions, bytes32 salt)
        external
        pure
        returns (bytes32)
    {
        return keccak256(abi.encodePacked(player, sectorId, packedActions, salt));
    }
}
