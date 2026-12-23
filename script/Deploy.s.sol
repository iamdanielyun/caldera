// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console} from "forge-std/Script.sol";
import {CalderaSimLib} from "../contracts/CalderaSimLib.sol";
import {CalderaMaterials1155} from "../contracts/CalderaMaterials1155.sol";
import {CalderaSector721} from "../contracts/CalderaSector721.sol";
import {CalderaArena} from "../contracts/CalderaArena.sol";

/**
 * @title DeployCaldera
 * @notice Deploys the suite, wires the permissions, and seeds a starter
 *         sector and reagent pouch so a fresh chain is immediately playable.
 */
contract DeployCaldera is Script {
    /// @dev 4 waves, intensity 3, 5 ticks per wave, hazard class 2.
    uint32 public constant SEASON_SCENARIO = uint32((2 << 24) | (5 << 16) | (3 << 8) | 4);

    function run() external {
        uint256 pk = vm.envOr("PRIVATE_KEY", uint256(0));
        address deployer = pk == 0 ? msg.sender : vm.addr(pk);

        if (pk == 0) {
            vm.startBroadcast();
        } else {
            vm.startBroadcast(pk);
        }

        CalderaMaterials1155 materials =
            new CalderaMaterials1155("https://caldera.invalid/reagent/{id}.json", deployer);
        CalderaSector721 sectors = new CalderaSector721(deployer);
        CalderaArena arena = new CalderaArena(address(materials), address(sectors), SEASON_SCENARIO, deployer);

        // Only the arena may burn reagents or write season records.
        materials.setBurnAuthority(address(arena), true);
        sectors.setArena(address(arena));

        // Seed the deployer so the chain is playable straight away.
        materials.mint(deployer, materials.SLAG_BLOCK(), 512);
        materials.mint(deployer, materials.THERMAL_CONDENSER(), 192);
        materials.mint(deployer, materials.BASALT_CONDUIT(), 64);

        uint256 s1 = sectors.mintSector(deployer, keccak256("CALDERA/GENESIS/1"), 1);
        uint256 s2 = sectors.mintSector(deployer, keccak256("CALDERA/GENESIS/2"), 3);
        uint256 s3 = sectors.mintSector(deployer, keccak256("CALDERA/GENESIS/3"), 5);

        vm.stopBroadcast();

        console.log("== Caldera deployed ==");
        console.log("  CalderaMaterials1155:", address(materials));
        console.log("  CalderaSector721:    ", address(sectors));
        console.log("  CalderaArena:        ", address(arena));
        console.log("  season scenario:     ", SEASON_SCENARIO);
        console.log("  sectors minted:      ", s1, s2, s3);
    }
}
