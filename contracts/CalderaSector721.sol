// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC721} from "@openzeppelin/contracts/token/ERC721/ERC721.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Strings} from "@openzeppelin/contracts/utils/Strings.sol";
import {Base64} from "@openzeppelin/contracts/utils/Base64.sol";
import {CalderaSimLib} from "./CalderaSimLib.sol";

/**
 * @title  CalderaSector721
 * @notice A procedurally seeded caldera, and the season record set on it.
 *
 * @dev    The seed is immutable; everything else is season progression that
 *         only CalderaArena may write, and only against a verified replay.
 *         `tokenURI` renders a topographic contour map from the seed alone,
 *         so the artwork survives every off-chain service being offline.
 */
contract CalderaSector721 is ERC721, Ownable {
    using Strings for uint256;

    /* ------------------------------------------------------------------ *
     * Types
     * ------------------------------------------------------------------ */

    struct Sector {
        bytes32 seed; // immutable terrain origin
        bytes32 bestReplayRoot; // commit hash of the run that set bestScore
        uint32 bestScore;
        uint16 wavesCleared;
        uint8 hazardClass; // 1 Dormant .. 5 Supervolcano
        uint32 runsSettled;
        address recordHolder;
    }

    uint8 public constant HAZARD_DORMANT = 1;
    uint8 public constant HAZARD_MAX = 5;
    uint256 public constant MAP_SAMPLE_STEP = 2; // 16 x 16 contour cells

    /* ------------------------------------------------------------------ *
     * State
     * ------------------------------------------------------------------ */

    mapping(uint256 tokenId => Sector) private _sectors;
    /// @dev Packed 1,024-bit mask of relay spires preserved by the best run.
    mapping(uint256 tokenId => uint256[4]) private _monumentMask;
    mapping(address account => bool claimed) public starterClaimed;

    address public arena;
    uint256 private _nextTokenId = 1;
    string private _externalBaseURI;

    /* ------------------------------------------------------------------ *
     * Events & errors
     * ------------------------------------------------------------------ */

    event SectorMinted(uint256 indexed tokenId, address indexed to, bytes32 seed, uint8 hazardClass);
    event SectorRecordUpdated(
        uint256 indexed tokenId, address indexed player, uint32 score, uint16 wavesCleared, bytes32 replayRoot
    );
    event HazardEscalated(uint256 indexed tokenId, uint8 fromClass, uint8 toClass);
    event ArenaUpdated(address indexed arena);
    event ExternalBaseURIUpdated(string uri);

    error ZeroAddress();
    error UnknownSector(uint256 tokenId);
    error NotArena(address caller);
    error InvalidHazardClass(uint8 hazardClass);
    error StarterSectorAlreadyClaimed(address account);

    constructor(address initialOwner) ERC721("Caldera Sector", "SECTOR") Ownable(initialOwner) {}

    /* ------------------------------------------------------------------ *
     * Administration
     * ------------------------------------------------------------------ */

    function setArena(address newArena) external onlyOwner {
        if (newArena == address(0)) revert ZeroAddress();
        arena = newArena;
        emit ArenaUpdated(newArena);
    }

    function setExternalBaseURI(string calldata uri) external onlyOwner {
        _externalBaseURI = uri;
        emit ExternalBaseURIUpdated(uri);
    }

    function mintSector(address to, bytes32 seed, uint8 hazardClass) external onlyOwner returns (uint256) {
        return _mintSector(to, seed, hazardClass);
    }

    /// @notice One-time sector so a visitor can play a ranked run.
    function claimStarterSector() external returns (uint256) {
        if (starterClaimed[msg.sender]) revert StarterSectorAlreadyClaimed(msg.sender);
        starterClaimed[msg.sender] = true;
        // Derived from the claimer and the token counter only — deliberately
        // not from a block value, which would look random without being
        // unpredictable. One claim per address, so there is nothing to grind.
        bytes32 seed = keccak256(abi.encodePacked(msg.sender, _nextTokenId, "CALDERA/SECTOR"));
        return _mintSector(msg.sender, seed, HAZARD_DORMANT);
    }

    /* ------------------------------------------------------------------ *
     * Arena-only record keeping
     * ------------------------------------------------------------------ */

    /**
     * @notice Record a verified run. Only ever called by CalderaArena, and
     *         only after it has re-executed the replay on-chain.
     * @dev    `bestScore` is strictly monotonic: a weaker run still counts
     *         toward `runsSettled` but leaves the record untouched.
     *         invariant_BestScoreMonotonic fuzzes exactly that.
     *
     *         Returns nothing on purpose. An earlier draft handed back a
     *         `bool improved`, but SectorRecordUpdated is emitted exactly
     *         when the record moves, so the flag was a second source of
     *         truth for something the log already states.
     */
    function recordRun(
        uint256 tokenId,
        address player,
        uint32 score,
        uint16 wavesCleared,
        bytes32 replayRoot,
        uint256[4] calldata monuments
    ) external {
        if (msg.sender != arena) revert NotArena(msg.sender);
        Sector storage s = _requireSector(tokenId);

        s.runsSettled += 1;
        if (score <= s.bestScore) return;

        s.bestScore = score;
        s.wavesCleared = wavesCleared;
        s.bestReplayRoot = replayRoot;
        s.recordHolder = player;
        _monumentMask[tokenId] = monuments;

        emit SectorRecordUpdated(tokenId, player, score, wavesCleared, replayRoot);

        // Clearing the whole scenario escalates the sector's hazard class,
        // which is what the next season's director reads.
        if (wavesCleared >= CalderaSimLib.MAX_WAVES && s.hazardClass < HAZARD_MAX) {
            uint8 from = s.hazardClass;
            s.hazardClass = from + 1;
            emit HazardEscalated(tokenId, from, s.hazardClass);
        }
    }

    /* ------------------------------------------------------------------ *
     * Views
     * ------------------------------------------------------------------ */

    function sectorOf(uint256 tokenId) external view returns (Sector memory) {
        return _requireSectorView(tokenId);
    }

    function monumentMaskOf(uint256 tokenId) external view returns (uint256[4] memory) {
        _requireSectorView(tokenId);
        return _monumentMask[tokenId];
    }

    function totalMinted() external view returns (uint256) {
        return _nextTokenId - 1;
    }

    function hazardName(uint8 hazardClass) public pure returns (string memory) {
        if (hazardClass == 1) return "Dormant";
        if (hazardClass == 2) return "Active";
        if (hazardClass == 3) return "Magma Surge";
        if (hazardClass == 4) return "Tectonic Rift";
        if (hazardClass == 5) return "Supervolcano";
        revert InvalidHazardClass(hazardClass);
    }

    /* ------------------------------------------------------------------ *
     * On-chain metadata
     * ------------------------------------------------------------------ */

    function tokenURI(uint256 tokenId) public view override returns (string memory) {
        Sector memory s = _requireSectorView(tokenId);
        string memory svg = _renderMap(s);
        string memory json = string.concat(
            '{"name":"Caldera Sector #',
            tokenId.toString(),
            '","description":"A deterministically seeded volcanic caldera. Terrain, hazard class and season record are rendered entirely on-chain from the sector seed.","image":"data:image/svg+xml;base64,',
            Base64.encode(bytes(svg)),
            '","attributes":',
            _attributes(s),
            "}"
        );
        return string.concat("data:application/json;base64,", Base64.encode(bytes(json)));
    }

    function _attributes(Sector memory s) private pure returns (string memory) {
        return string.concat(
            '[{"trait_type":"Hazard Class","value":"',
            hazardName(s.hazardClass),
            '"},{"trait_type":"Hazard Tier","value":',
            uint256(s.hazardClass).toString(),
            '},{"trait_type":"Best Score","value":',
            uint256(s.bestScore).toString(),
            '},{"trait_type":"Waves Cleared","value":',
            uint256(s.wavesCleared).toString(),
            '},{"trait_type":"Runs Settled","value":',
            uint256(s.runsSettled).toString(),
            '},{"trait_type":"Seed","value":"',
            uint256(s.seed).toHexString(32),
            '"}]'
        );
    }

    /// @dev Elevation band palette, dark basalt through to glowing rim.
    function _band(uint256 h) private pure returns (string memory) {
        if (h < 40) return "#0b1016";
        if (h < 70) return "#13202b";
        if (h < 100) return "#1d3340";
        if (h < 130) return "#2b4a4b";
        if (h < 160) return "#4a5c42";
        if (h < 185) return "#7a6338";
        if (h < 210) return "#a8662c";
        if (h < 232) return "#d4762a";
        return "#f6b73c";
    }

    /**
     * @dev Renders the contour map from the seed. Heavy for a view — it
     *      re-derives the terrain — but it is reached by `eth_call`, never by
     *      a transaction, and it means the token renders with no indexer, no
     *      gateway and no pinning service in the path.
     */
    function _renderMap(Sector memory s) private pure returns (string memory) {
        (uint256[] memory h, uint256 dim) = CalderaSimLib.coarseTerrain(s.seed, MAP_SAMPLE_STEP);
        // Enumerated, not 384 / dim: keeps a division out of the x/y maths
        // below and makes the three supported sampling rates explicit.
        uint256 cell = dim == 32 ? 12 : (dim == 16 ? 24 : 48);

        string memory cells = "";
        for (uint256 j = 0; j < dim; ++j) {
            string memory rowSvg = "";
            for (uint256 i = 0; i < dim; ++i) {
                rowSvg = string.concat(
                    rowSvg,
                    '<rect x="',
                    (24 + i * cell).toString(),
                    '" y="',
                    (84 + j * cell).toString(),
                    '" width="',
                    cell.toString(),
                    '" height="',
                    cell.toString(),
                    '" fill="',
                    _band(h[j * dim + i]),
                    '"/>'
                );
            }
            cells = string.concat(cells, rowSvg);
        }

        return string.concat(
            '<svg xmlns="http://www.w3.org/2000/svg" width="432" height="520" viewBox="0 0 432 520">',
            '<rect width="432" height="520" fill="#06080b"/>',
            '<text x="24" y="42" fill="#f6b73c" font-family="monospace" font-size="22" font-weight="bold">CALDERA SECTOR</text>',
            '<text x="24" y="66" fill="#6e8798" font-family="monospace" font-size="13">',
            hazardName(s.hazardClass),
            "  /  hazard ",
            uint256(s.hazardClass).toString(),
            " of 5</text>",
            cells,
            '<rect x="24" y="84" width="384" height="384" fill="none" stroke="#243441" stroke-width="2"/>',
            '<text x="24" y="498" fill="#9fb3c2" font-family="monospace" font-size="14">BEST ',
            uint256(s.bestScore).toString(),
            "   WAVES ",
            uint256(s.wavesCleared).toString(),
            "   RUNS ",
            uint256(s.runsSettled).toString(),
            "</text></svg>"
        );
    }

    /* ------------------------------------------------------------------ *
     * Internals
     * ------------------------------------------------------------------ */

    function _mintSector(address to, bytes32 seed, uint8 hazardClass) private returns (uint256) {
        if (to == address(0)) revert ZeroAddress();
        if (hazardClass == 0 || hazardClass > HAZARD_MAX) revert InvalidHazardClass(hazardClass);

        uint256 tokenId = _nextTokenId++;
        Sector storage s = _sectors[tokenId];
        s.seed = seed;
        s.hazardClass = hazardClass;

        // Emitted before `_safeMint`, which calls `onERC721Received` on
        // contract recipients; a reentrant receiver must not reorder this log.
        emit SectorMinted(tokenId, to, seed, hazardClass);
        _safeMint(to, tokenId);
        return tokenId;
    }

    function _requireSector(uint256 tokenId) private view returns (Sector storage s) {
        s = _sectors[tokenId];
        if (s.seed == bytes32(0) && _ownerOf(tokenId) == address(0)) revert UnknownSector(tokenId);
    }

    function _requireSectorView(uint256 tokenId) private view returns (Sector memory) {
        if (_ownerOf(tokenId) == address(0)) revert UnknownSector(tokenId);
        return _sectors[tokenId];
    }
}
