// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC1155} from "@openzeppelin/contracts/token/ERC1155/ERC1155.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Strings} from "@openzeppelin/contracts/utils/Strings.sol";

/**
 * @title  CalderaMaterials1155
 * @notice Fortification reagents spent to reshape the caldera.
 *
 * @dev    Three supply-tracked token ids. The contract deliberately separates
 *         *transfer* approval from *burn* authority: an ERC-1155 operator can
 *         move a player's reagents, but only an address on the burn allowlist
 *         — in practice CalderaArena — can destroy them during settlement.
 *         Collapsing the two would let any marketplace approval a player has
 *         ever granted double as permission to consume their stock.
 */
contract CalderaMaterials1155 is ERC1155, Ownable {
    /* ------------------------------------------------------------------ *
     * Reagents
     * ------------------------------------------------------------------ */

    uint256 public constant SLAG_BLOCK = 1;
    uint256 public constant THERMAL_CONDENSER = 2;
    uint256 public constant BASALT_CONDUIT = 3;
    uint256 public constant MAX_MATERIAL_ID = 3;

    uint256 public constant POUCH_SLAG = 96;
    uint256 public constant POUCH_CONDENSERS = 32;
    uint256 public constant POUCH_CONDUITS = 12;

    // forge-lint: disable-next-line(screaming-snake-case-const)
    string public constant name = "Caldera Fortification Reagents";
    // forge-lint: disable-next-line(screaming-snake-case-const)
    string public constant symbol = "CALDR";

    /* ------------------------------------------------------------------ *
     * State
     * ------------------------------------------------------------------ */

    mapping(address account => bool authorized) public burnAuthority;
    mapping(address account => bool claimed) public pouchClaimed;

    /// @dev Running totals, maintained in `_update` so they cannot drift from
    ///      the balances they summarise. invariant_MaterialSupplyConservation
    ///      checks `minted - burned == sum(balances)` against these.
    mapping(uint256 id => uint256 amount) public totalMinted;
    mapping(uint256 id => uint256 amount) public totalBurned;

    /* ------------------------------------------------------------------ *
     * Events & errors
     * ------------------------------------------------------------------ */

    event BurnAuthoritySet(address indexed account, bool authorized);
    event StarterPouchClaimed(address indexed account);

    error UnauthorizedBurner(address caller);
    error InvalidMaterial(uint256 id);
    error ZeroAddress();
    error PouchAlreadyClaimed(address account);
    error LengthMismatch();

    constructor(string memory baseUri, address initialOwner) ERC1155(baseUri) Ownable(initialOwner) {
        // A zero `initialOwner` is rejected by Ownable with OwnableInvalidOwner,
        // so a second check here would be unreachable.
    }

    /* ------------------------------------------------------------------ *
     * Supply accounting — OpenZeppelin v5 unified hook
     * ------------------------------------------------------------------ */

    /**
     * @dev v5 routes mints, burns and transfers through a single `_update`.
     *      Tracking supply here rather than inside each entry point means a
     *      new mint path cannot forget to account for itself.
     */
    function _update(address from, address to, uint256[] memory ids, uint256[] memory values)
        internal
        override
    {
        super._update(from, to, ids, values);
        for (uint256 i = 0; i < ids.length; ++i) {
            if (from == address(0)) totalMinted[ids[i]] += values[i];
            if (to == address(0)) totalBurned[ids[i]] += values[i];
        }
    }

    /* ------------------------------------------------------------------ *
     * Administration
     * ------------------------------------------------------------------ */

    function setBurnAuthority(address account, bool authorized) external onlyOwner {
        if (account == address(0)) revert ZeroAddress();
        burnAuthority[account] = authorized;
        emit BurnAuthoritySet(account, authorized);
    }

    function setURI(string calldata newUri) external onlyOwner {
        _setURI(newUri);
    }

    function mint(address to, uint256 id, uint256 amount) external onlyOwner {
        if (to == address(0)) revert ZeroAddress();
        _requireValidMaterial(id);
        _mint(to, id, amount, "");
    }

    function mintBatch(address to, uint256[] calldata ids, uint256[] calldata amounts) external onlyOwner {
        if (to == address(0)) revert ZeroAddress();
        if (ids.length != amounts.length) revert LengthMismatch();
        for (uint256 i = 0; i < ids.length; ++i) {
            _requireValidMaterial(ids[i]);
        }
        _mintBatch(to, ids, amounts, "");
    }

    /* ------------------------------------------------------------------ *
     * Player entry point
     * ------------------------------------------------------------------ */

    /// @notice One-time reagent pouch so a visitor can play a ranked run.
    function claimStarterPouch() external {
        if (pouchClaimed[msg.sender]) revert PouchAlreadyClaimed(msg.sender);
        pouchClaimed[msg.sender] = true;

        uint256[] memory ids = new uint256[](3);
        uint256[] memory amounts = new uint256[](3);
        (ids[0], ids[1], ids[2]) = (SLAG_BLOCK, THERMAL_CONDENSER, BASALT_CONDUIT);
        (amounts[0], amounts[1], amounts[2]) = (POUCH_SLAG, POUCH_CONDENSERS, POUCH_CONDUITS);

        // Emitted before `_mintBatch`, which calls `onERC1155BatchReceived` on
        // contract recipients; a reentrant receiver must not reorder this log.
        emit StarterPouchClaimed(msg.sender);
        _mintBatch(msg.sender, ids, amounts, "");
    }

    /* ------------------------------------------------------------------ *
     * Burning — allowlist only
     * ------------------------------------------------------------------ */

    function burnFrom(address from, uint256 id, uint256 amount) external {
        _requireBurnAuthority(from);
        _requireValidMaterial(id);
        _burn(from, id, amount);
    }

    function burnBatchFrom(address from, uint256[] calldata ids, uint256[] calldata amounts) external {
        _requireBurnAuthority(from);
        if (ids.length != amounts.length) revert LengthMismatch();
        for (uint256 i = 0; i < ids.length; ++i) {
            _requireValidMaterial(ids[i]);
        }
        _burnBatch(from, ids, amounts);
    }

    /* ------------------------------------------------------------------ *
     * Views
     * ------------------------------------------------------------------ */

    function inventoryOf(address account)
        external
        view
        returns (uint256 slag, uint256 condensers, uint256 conduits)
    {
        slag = balanceOf(account, SLAG_BLOCK);
        condensers = balanceOf(account, THERMAL_CONDENSER);
        conduits = balanceOf(account, BASALT_CONDUIT);
    }

    function materialName(uint256 id) public pure returns (string memory) {
        if (id == SLAG_BLOCK) return "Slag Block";
        if (id == THERMAL_CONDENSER) return "Thermal Condenser";
        if (id == BASALT_CONDUIT) return "Basalt Conduit";
        revert InvalidMaterial(id);
    }

    /// @notice Supply still in circulation for a reagent.
    function circulating(uint256 id) external view returns (uint256) {
        return totalMinted[id] - totalBurned[id];
    }

    /* ------------------------------------------------------------------ *
     * Internals
     * ------------------------------------------------------------------ */

    /// @dev Operator approval moves reagents; it does not destroy them.
    function _requireBurnAuthority(address from) private view {
        if (msg.sender != from && !burnAuthority[msg.sender]) {
            revert UnauthorizedBurner(msg.sender);
        }
    }

    function _requireValidMaterial(uint256 id) private pure {
        // Batch callers validate every id before any state changes, so
        // rejecting the first invalid entry is the intended behaviour; array
        // length is caller-chosen and bounded by the block gas limit.
        // forge-lint: disable-next-line(require-revert-in-loop)
        if (id == 0 || id > MAX_MATERIAL_ID) revert InvalidMaterial(id);
    }
}
