// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import { Script, console2 } from "forge-std/Script.sol";
import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { DynamicVolatilityFeeHook } from "../src/DynamicVolatilityFeeHook.sol";
import { HookMiner } from "../test/utils/HookMiner.sol";

/// @notice Deploys a DynamicVolatilityFeeHook to a deterministic CREATE2 address with the
///         required Uniswap v4 hook permission flags.
/// @dev Required env var: POOL_MANAGER. Optional: OWNER.
///
///   POOL_MANAGER=0x... OWNER=0x... \
///   forge script script/Deploy.s.sol:Deploy --rpc-url $RPC_URL --broadcast
///
/// The hook is deployed through the canonical deterministic-deployment proxy
/// (0x4e59b44847b379578588920cA78FbF26c0B4956C) so the mined address matches exactly.
contract Deploy is Script {
    function run() external returns (DynamicVolatilityFeeHook hook) {
        address poolManager = vm.envAddress("POOL_MANAGER");
        address owner = vm.envOr("OWNER", msg.sender);

        bytes memory args = abi.encode(IPoolManager(poolManager), owner);
        bytes memory initCode = abi.encodePacked(type(DynamicVolatilityFeeHook).creationCode, args);
        (address expected, bytes32 salt) =
            HookMiner.find(CREATE2_FACTORY, 0x10C0, type(DynamicVolatilityFeeHook).creationCode, args);

        vm.startBroadcast();
        (bool ok,) = CREATE2_FACTORY.call(abi.encodePacked(salt, initCode));
        require(ok, "CREATE2 deployment failed");
        vm.stopBroadcast();

        hook = DynamicVolatilityFeeHook(expected);
        require(address(hook).code.length > 0, "hook not deployed");
        require(address(hook) == expected, "hook address mismatch");

        console2.log("DynamicVolatilityFeeHook:", address(hook));
        console2.log("PoolManager:", poolManager);
        console2.log("Owner:", owner);
        console2.log("Flags:", uint256(uint160(address(hook)) & 0x3FFF));
    }
}
