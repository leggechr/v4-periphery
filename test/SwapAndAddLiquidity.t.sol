// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "forge-std/interfaces/IERC20.sol";
import {IERC721} from "forge-std/interfaces/IERC721.sol";

import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";

import {PosmTestSetup} from "./shared/PosmTestSetup.sol";
import {SwapAndAddLiquidity} from "../src/SwapAndAddLiquidity.sol";

/// @notice Tests for the SwapAndAddLiquidity zap contract. Built up phase by phase per
///         docs/swap-and-add-plan.md. The full mint-first Add flow is covered here.
contract SwapAndAddLiquidityTest is PosmTestSetup {
    SwapAndAddLiquidity zap;
    PoolKey poolKey;

    address alice;
    uint256 aliceKey;

    function setUp() public {
        (alice, aliceKey) = makeAddrAndKey("ALICE");

        // Deploy the full v4 stack (PoolManager + test routers) and two ERC-20 currencies.
        deployFreshManagerAndRouters();
        deployMintAndApprove2Currencies();

        // Deploy PositionManager + Permit2 (and approve them for this test contract).
        deployAndApprovePosm(manager);

        // A vanilla pool at 1:1 with no hooks (fee 3000 => tickSpacing 60).
        (poolKey,) = initPool(currency0, currency1, IHooks(address(0)), 3000, SQRT_PRICE_1_1);

        // Seed the pool with liquidity so the zap's swap leg has depth to trade against.
        modifyLiquidityRouter.modifyLiquidity(
            poolKey,
            ModifyLiquidityParams({tickLower: -6000, tickUpper: 6000, liquidityDelta: int256(1e21), salt: bytes32(0)}),
            ""
        );

        // The contract under test.
        zap = new SwapAndAddLiquidity(manager, permit2, lpm);

        // Fund alice and have her approve the zap as a Permit2 spender for both tokens.
        seedBalance(alice);
        _approveZapFor(alice);
    }

    /// @dev User-side Permit2 two-step: approve permit2 on the token, then name the zap as spender.
    function _approveZapFor(address who) internal {
        vm.startPrank(who);
        IERC20(Currency.unwrap(currency0)).approve(address(permit2), type(uint256).max);
        IERC20(Currency.unwrap(currency1)).approve(address(permit2), type(uint256).max);
        permit2.approve(Currency.unwrap(currency0), address(zap), type(uint160).max, type(uint48).max);
        permit2.approve(Currency.unwrap(currency1), address(zap), type(uint160).max, type(uint48).max);
        vm.stopPrank();
    }

    function _addParams(Currency input, uint256 inputAmount, uint128 liquidity)
        internal
        view
        returns (SwapAndAddLiquidity.AddParams memory)
    {
        return SwapAndAddLiquidity.AddParams({
            poolKey: poolKey,
            tickLower: -600,
            tickUpper: 600,
            liquidity: liquidity,
            inputToken: input,
            inputAmount: inputAmount,
            amountInMax: inputAmount,
            recipient: alice,
            deadline: block.timestamp
        });
    }

    // ---------------------------------------------------------------------
    // Core properties (brief §10): user owns the NFT, no dust in the sourced
    // token, input is refunded. Verified for both swap directions.
    // ---------------------------------------------------------------------

    function test_add_coreProperties_inputCurrency0() public {
        _assertCoreProperties(currency0, currency1);
    }

    function test_add_coreProperties_inputCurrency1() public {
        _assertCoreProperties(currency1, currency0);
    }

    function _assertCoreProperties(Currency input, Currency sourced) internal {
        uint128 liquidity = 1e18;
        uint256 inputAmount = 100 ether;

        IERC20 inToken = IERC20(Currency.unwrap(input));
        IERC20 srcToken = IERC20(Currency.unwrap(sourced));

        uint256 nextId = lpm.nextTokenId();
        uint256 aliceInBefore = inToken.balanceOf(alice);
        uint256 aliceSrcBefore = srcToken.balanceOf(alice);

        vm.prank(alice);
        uint256 tokenId = zap.add(_addParams(input, inputAmount, liquidity));

        // (1) the user owns the newly minted POSM NFT
        assertEq(tokenId, nextId, "tokenId == nextTokenId");
        assertEq(IERC721(address(lpm)).ownerOf(tokenId), alice, "alice owns NFT");

        // (2) no dust in the sourced token, for the user or the contract
        assertEq(srcToken.balanceOf(address(zap)), 0, "zap holds no sourced dust");
        assertEq(srcToken.balanceOf(alice), aliceSrcBefore, "alice sourced balance unchanged");

        // (3) input is refunded: alice spent some, but less than she supplied; zap keeps nothing
        assertEq(inToken.balanceOf(address(zap)), 0, "zap holds no leftover input");
        uint256 spent = aliceInBefore - inToken.balanceOf(alice);
        assertGt(spent, 0, "alice spent some input");
        assertLt(spent, inputAmount, "alice received a refund");
    }

    // ---------------------------------------------------------------------
    // Edge cases: one-sided / out-of-range positions and slippage
    // ---------------------------------------------------------------------

    function _addParamsTicks(
        Currency input,
        uint256 inputAmount,
        uint128 liquidity,
        int24 tickLower,
        int24 tickUpper
    ) internal view returns (SwapAndAddLiquidity.AddParams memory p) {
        p = _addParams(input, inputAmount, liquidity);
        p.tickLower = tickLower;
        p.tickUpper = tickUpper;
    }

    /// Range entirely above the current tick (0): the position is all token0, so no token1 is
    /// sourced and no swap happens — a pure single-sided deposit of the input token.
    function test_add_oneSided_aboveRange_noSwap() public {
        uint256 inputAmount = 100 ether;
        IERC20 t0 = IERC20(Currency.unwrap(currency0));
        IERC20 t1 = IERC20(Currency.unwrap(currency1));

        uint256 aliceT0Before = t0.balanceOf(alice);
        uint256 aliceT1Before = t1.balanceOf(alice);

        vm.prank(alice);
        uint256 tokenId = zap.add(_addParamsTicks(currency0, inputAmount, 1e18, 600, 1200));

        assertEq(IERC721(address(lpm)).ownerOf(tokenId), alice, "alice owns NFT");
        assertEq(t1.balanceOf(address(zap)), 0, "no sourced dust in zap");
        assertEq(t1.balanceOf(alice), aliceT1Before, "alice token1 unchanged (no swap)");
        assertEq(t0.balanceOf(address(zap)), 0, "no leftover input in zap");
        uint256 spent = aliceT0Before - t0.balanceOf(alice);
        assertGt(spent, 0, "alice spent input");
        assertLt(spent, inputAmount, "alice refunded");
    }

    /// Range entirely below the current tick (0): the position is all token1, so the entire
    /// position must be sourced by swapping the input (token0). Exercises the a=0 path.
    function test_add_oneSided_belowRange_fullSwap() public {
        uint256 inputAmount = 100 ether;
        IERC20 t0 = IERC20(Currency.unwrap(currency0));
        IERC20 t1 = IERC20(Currency.unwrap(currency1));

        uint256 aliceT0Before = t0.balanceOf(alice);
        uint256 aliceT1Before = t1.balanceOf(alice);

        vm.prank(alice);
        uint256 tokenId = zap.add(_addParamsTicks(currency0, inputAmount, 1e18, -1200, -600));

        assertEq(IERC721(address(lpm)).ownerOf(tokenId), alice, "alice owns NFT");
        assertEq(t1.balanceOf(address(zap)), 0, "no sourced dust in zap");
        assertEq(t1.balanceOf(alice), aliceT1Before, "alice token1 unchanged");
        assertEq(t0.balanceOf(address(zap)), 0, "no leftover input in zap");
        uint256 spent = aliceT0Before - t0.balanceOf(alice);
        assertGt(spent, 0, "alice spent input to source token1");
        assertLt(spent, inputAmount, "alice refunded");
    }

    /// A tight slippage bound on the swap leg causes a revert rather than a bad fill.
    function test_add_revertsWhenSlippageExceeded() public {
        SwapAndAddLiquidity.AddParams memory params = _addParams(currency0, 100 ether, 1e18);
        params.amountInMax = 1; // 1 wei: far below what sourcing token1 actually costs

        vm.prank(alice);
        vm.expectPartialRevert(SwapAndAddLiquidity.TooMuchInputSpent.selector);
        zap.add(params);
    }

    // ---------------------------------------------------------------------
    // Guards
    // ---------------------------------------------------------------------

    function test_add_revertsOnExpiredDeadline() public {
        SwapAndAddLiquidity.AddParams memory params = _addParams(currency0, 100 ether, 1e18);
        params.deadline = block.timestamp - 1;

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(SwapAndAddLiquidity.DeadlinePassed.selector, params.deadline));
        zap.add(params);
    }

    function test_add_revertsOnUnexpectedEth() public {
        vm.deal(alice, 1 ether);
        vm.prank(alice);
        vm.expectRevert(SwapAndAddLiquidity.InvalidEthValue.selector);
        zap.add{value: 1 ether}(_addParams(currency0, 100 ether, 1e18));
    }
}
