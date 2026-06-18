// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "forge-std/interfaces/IERC20.sol";
import {IERC721} from "forge-std/interfaces/IERC721.sol";

import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";

import {PosmTestSetup} from "./shared/PosmTestSetup.sol";
import {SwapAndAddLiquidity} from "../src/SwapAndAddLiquidity.sol";

/// @notice Tests for the SwapAndAddLiquidity zap contract. Built up phase by phase per
///         docs/swap-and-add-plan.md. The full mint-first Add flow is covered here.
contract SwapAndAddLiquidityTest is PosmTestSetup {
    using StateLibrary for IPoolManager;
    using PoolIdLibrary for PoolKey;

    SwapAndAddLiquidity zap;
    PoolKey poolKey;
    /// @dev A native pool: currency0 == native ETH (address(0)), currency1 == the ERC-20 `currency1`.
    PoolKey nativePoolKey;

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

        // A vanilla native pool: currency0 is native ETH (address(0)), currency1 is the ERC-20 `currency1`.
        // (native sorts first, so it is always currency0.) Seeded with deep liquidity; the router refunds
        // the unused forwarded ETH back to this contract.
        (nativePoolKey,) = initPool(CurrencyLibrary.ADDRESS_ZERO, currency1, IHooks(address(0)), 3000, SQRT_PRICE_1_1);
        vm.deal(address(this), 10_000 ether);
        modifyLiquidityRouter.modifyLiquidity{value: 1_000 ether}(
            nativePoolKey,
            ModifyLiquidityParams({tickLower: -6000, tickUpper: 6000, liquidityDelta: int256(1e21), salt: bytes32(0)}),
            ""
        );

        // The contract under test.
        zap = new SwapAndAddLiquidity(manager, permit2, lpm);

        // Fund alice (ERC-20s + native ETH for the native-input tests) and approve the zap as a Permit2 spender.
        seedBalance(alice);
        vm.deal(alice, 10_000 ether);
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
        return _addParamsForPool(poolKey, input, inputAmount, liquidity);
    }

    function _addParamsForPool(PoolKey memory key, Currency input, uint256 inputAmount, uint128 liquidity)
        internal
        view
        returns (SwapAndAddLiquidity.AddParams memory)
    {
        return SwapAndAddLiquidity.AddParams({
            poolKey: key,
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
    // Setup sanity (Phase 5a): the native pool exists, is priced 1:1, and is
    // seeded with liquidity for the zap's swap leg to trade against.
    // ---------------------------------------------------------------------

    function test_setup_nativePoolInitialized() public view {
        PoolId id = nativePoolKey.toId();
        (uint160 sqrtPriceX96,,,) = manager.getSlot0(id);
        assertEq(sqrtPriceX96, SQRT_PRICE_1_1, "native pool initialized at 1:1");
        assertGt(manager.getLiquidity(id), 0, "native pool seeded with liquidity");
        assertEq(Currency.unwrap(nativePoolKey.currency0), address(0), "currency0 is native");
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
    // Native ETH (Phase 5): a pool whose currency0 is native ETH. Two directions —
    // native sourced (ERC-20 in) and native input. The load-bearing assertion is
    // that no ETH is stuck in the zap or in POSM after the flow.
    // ---------------------------------------------------------------------

    /// Native is the SOURCED side: alice supplies the ERC-20 (currency1); the native side of the
    /// position is acquired via the swap. None of alice's ETH is touched.
    function test_add_native_sourced_coreProperties() public {
        uint128 liquidity = 1e18;
        uint256 inputAmount = 100 ether;
        IERC20 inToken = IERC20(Currency.unwrap(currency1));

        uint256 nextId = lpm.nextTokenId();
        uint256 aliceInBefore = inToken.balanceOf(alice);
        uint256 aliceEthBefore = alice.balance;

        vm.prank(alice);
        uint256 tokenId = zap.add(_addParamsForPool(nativePoolKey, currency1, inputAmount, liquidity));

        // (1) alice owns the newly minted POSM NFT
        assertEq(tokenId, nextId, "tokenId == nextTokenId");
        assertEq(IERC721(address(lpm)).ownerOf(tokenId), alice, "alice owns NFT");

        // (2) no native dust anywhere, and alice's own ETH is untouched (native came from the swap)
        assertEq(address(zap).balance, 0, "zap holds no native dust");
        assertEq(address(lpm).balance, 0, "posm holds no native dust");
        assertEq(alice.balance, aliceEthBefore, "alice native unchanged");

        // (3) ERC-20 input refunded: alice spent some, but less than supplied; zap keeps nothing
        assertEq(inToken.balanceOf(address(zap)), 0, "zap holds no leftover input");
        uint256 spent = aliceInBefore - inToken.balanceOf(alice);
        assertGt(spent, 0, "alice spent some input");
        assertLt(spent, inputAmount, "alice received a refund");
    }

    /// Native is the INPUT side: alice supplies ETH as msg.value; the ERC-20 (currency1) is sourced
    /// via the swap. Leftover native is refunded to alice.
    function test_add_native_input_coreProperties() public {
        uint128 liquidity = 1e18;
        uint256 inputAmount = 100 ether;
        IERC20 srcToken = IERC20(Currency.unwrap(currency1));

        uint256 nextId = lpm.nextTokenId();
        uint256 aliceEthBefore = alice.balance;
        uint256 aliceSrcBefore = srcToken.balanceOf(alice);

        vm.prank(alice);
        uint256 tokenId = zap.add{value: inputAmount}(
            _addParamsForPool(nativePoolKey, CurrencyLibrary.ADDRESS_ZERO, inputAmount, liquidity)
        );

        // (1) alice owns the newly minted POSM NFT
        assertEq(tokenId, nextId, "tokenId == nextTokenId");
        assertEq(IERC721(address(lpm)).ownerOf(tokenId), alice, "alice owns NFT");

        // (2) no dust in the sourced ERC-20, for the user or the contract
        assertEq(srcToken.balanceOf(address(zap)), 0, "zap holds no sourced dust");
        assertEq(srcToken.balanceOf(alice), aliceSrcBefore, "alice sourced balance unchanged");

        // (3) native input refunded and no stuck ETH: alice spent some, but less than supplied
        assertEq(address(zap).balance, 0, "zap holds no native dust");
        assertEq(address(lpm).balance, 0, "posm holds no native dust");
        uint256 spent = aliceEthBefore - alice.balance;
        assertGt(spent, 0, "alice spent some native");
        assertLt(spent, inputAmount, "alice received a native refund");
    }

    // ---------------------------------------------------------------------
    // Native edge cases (Phase 5e): one-sided ranges and guards, native pool.
    // ---------------------------------------------------------------------

    /// Range entirely above the current tick: an all-native position, so no currency1 is sourced and no
    /// swap happens — a pure single-sided native deposit. POSM settles native from the forwarded ETH.
    function test_add_native_oneSided_aboveRange_noSwap() public {
        uint256 inputAmount = 100 ether;
        IERC20 src = IERC20(Currency.unwrap(currency1));

        uint256 aliceEthBefore = alice.balance;
        uint256 aliceSrcBefore = src.balanceOf(alice);

        SwapAndAddLiquidity.AddParams memory p =
            _addParamsForPool(nativePoolKey, CurrencyLibrary.ADDRESS_ZERO, inputAmount, 1e18);
        p.tickLower = 600;
        p.tickUpper = 1200;

        vm.prank(alice);
        uint256 tokenId = zap.add{value: inputAmount}(p);

        assertEq(IERC721(address(lpm)).ownerOf(tokenId), alice, "alice owns NFT");
        assertEq(src.balanceOf(address(zap)), 0, "no sourced dust in zap");
        assertEq(src.balanceOf(alice), aliceSrcBefore, "alice currency1 unchanged (no swap)");
        assertEq(address(zap).balance, 0, "no native dust in zap");
        assertEq(address(lpm).balance, 0, "no native dust in posm");
        uint256 spent = aliceEthBefore - alice.balance;
        assertGt(spent, 0, "alice spent native");
        assertLt(spent, inputAmount, "alice refunded");
    }

    /// Range entirely below the current tick: an all-currency1 position, so the whole position is sourced
    /// by swapping the native input. Exercises the amount0 == 0 native-input path (forward 0 ETH, no SWEEP).
    function test_add_native_oneSided_belowRange_fullSwap() public {
        uint256 inputAmount = 100 ether;
        IERC20 src = IERC20(Currency.unwrap(currency1));

        uint256 aliceEthBefore = alice.balance;
        uint256 aliceSrcBefore = src.balanceOf(alice);

        SwapAndAddLiquidity.AddParams memory p =
            _addParamsForPool(nativePoolKey, CurrencyLibrary.ADDRESS_ZERO, inputAmount, 1e18);
        p.tickLower = -1200;
        p.tickUpper = -600;

        vm.prank(alice);
        uint256 tokenId = zap.add{value: inputAmount}(p);

        assertEq(IERC721(address(lpm)).ownerOf(tokenId), alice, "alice owns NFT");
        assertEq(src.balanceOf(address(zap)), 0, "no sourced dust in zap");
        assertEq(src.balanceOf(alice), aliceSrcBefore, "alice currency1 unchanged");
        assertEq(address(zap).balance, 0, "no native dust in zap");
        assertEq(address(lpm).balance, 0, "no native dust in posm");
        uint256 spent = aliceEthBefore - alice.balance;
        assertGt(spent, 0, "alice spent native to source currency1");
        assertLt(spent, inputAmount, "alice refunded");
    }

    /// A tight slippage bound on the swap leg reverts rather than overspending native input.
    function test_add_native_revertsWhenSlippageExceeded() public {
        SwapAndAddLiquidity.AddParams memory p =
            _addParamsForPool(nativePoolKey, CurrencyLibrary.ADDRESS_ZERO, 100 ether, 1e18);
        p.amountInMax = 1; // 1 wei: far below what sourcing currency1 actually costs

        vm.prank(alice);
        vm.expectPartialRevert(SwapAndAddLiquidity.TooMuchInputSpent.selector);
        zap.add{value: 100 ether}(p);
    }

    /// Native input requires msg.value to equal inputAmount exactly.
    function test_add_native_revertsOnEthMismatch() public {
        SwapAndAddLiquidity.AddParams memory p =
            _addParamsForPool(nativePoolKey, CurrencyLibrary.ADDRESS_ZERO, 100 ether, 1e18);

        vm.prank(alice);
        vm.expectRevert(SwapAndAddLiquidity.InvalidEthValue.selector);
        zap.add{value: 99 ether}(p);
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
