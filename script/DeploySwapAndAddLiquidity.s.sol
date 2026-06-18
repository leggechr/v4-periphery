// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/console2.sol";
import "forge-std/Script.sol";

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IAllowanceTransfer} from "permit2/src/interfaces/IAllowanceTransfer.sol";
import {IPositionManager} from "../src/interfaces/IPositionManager.sol";
import {SwapAndAddLiquidity} from "../src/SwapAndAddLiquidity.sol";

/// @notice Deploys the SwapAndAddLiquidity zap, wiring it to an existing PoolManager, Permit2, and POSM.
/// @dev All three dependencies are canonical, pre-deployed contracts on the target chain — pass their
///      verified addresses (do not deploy fresh copies). Permit2 is the same address on every chain
///      (0x000000000022D473030F116dDEE9F6B43aC78BA3). Verified per-chain addresses (incl. Sepolia) and a
///      ready-to-run command live in docs/deployments.md.
contract DeploySwapAndAddLiquidity is Script {
    function setUp() public {}

    // forge script --broadcast --sig 'run(address,address,address)' --rpc-url <RPC_URL> --private-key <PRIV_KEY> \
    //   --verify script/DeploySwapAndAddLiquidity.s.sol:DeploySwapAndAddLiquidity \
    //   <POOL_MANAGER> <PERMIT2> <POSITION_MANAGER>
    function run(address poolManager, address permit2, address positionManager)
        public
        returns (SwapAndAddLiquidity zap)
    {
        vm.startBroadcast();

        zap = new SwapAndAddLiquidity(
            IPoolManager(poolManager), IAllowanceTransfer(permit2), IPositionManager(positionManager)
        );

        vm.stopBroadcast();

        console2.log("SwapAndAddLiquidity", address(zap));
        // Echo the wired immutables so the broadcast log doubles as a post-deploy sanity check.
        console2.log("  poolManager", address(zap.poolManager()));
        console2.log("  permit2", address(zap.permit2()));
        console2.log("  positionManager", address(zap.positionManager()));
    }
}
