// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {SafeCast} from "@uniswap/v4-core/src/libraries/SafeCast.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {LiquidityAmounts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";

import {IAllowanceTransfer} from "permit2/src/interfaces/IAllowanceTransfer.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import {IPositionManager} from "./interfaces/IPositionManager.sol";
import {Actions} from "./libraries/Actions.sol";
import {ActionConstants} from "./libraries/ActionConstants.sol";
import {SafeCallback} from "./base/SafeCallback.sol";
import {DeltaResolver} from "./base/DeltaResolver.sol";
import {Permit2Forwarder} from "./base/Permit2Forwarder.sol";

/// @title SwapAndAddLiquidity
/// @notice Standalone v4 contract that lets a user supply one pool token (or any ratio) and, in a
///         single transaction, receive a standard PositionManager (POSM) ERC-721 position. The
///         contract sources the missing token via an exact-output swap, using the "mint-first" design.
/// @dev MVP / prototype. Optimizes for correct + simple, not gas. Vanilla pools only (static fee, no
///      swap-modifying or dynamic-fee hooks). Supports native ETH via the Currency type.
///      The orchestration runs inside a single `PoolManager.unlock` callback where this contract is the locker.
contract SwapAndAddLiquidity is SafeCallback, DeltaResolver, Permit2Forwarder {
    using CurrencyLibrary for Currency;
    using StateLibrary for IPoolManager;
    using PoolIdLibrary for PoolKey;
    using SafeCast for uint256;
    using SafeERC20 for IERC20;

    /// @notice Extra wei of the sourced token to flash-borrow so the mint never comes up short.
    /// @dev POSM computes mint amounts rounding UP while `LiquidityAmounts` rounds DOWN (differ by <=1 wei).
    ///      Any unused buffer is settled straight back to the pool, so it never becomes dust.
    uint256 private constant ROUNDING_BUFFER = 1;

    /// @notice Parameters for an `add` (single-token / any-ratio liquidity provision)
    /// @param poolKey The target pool to add liquidity to
    /// @param tickLower The lower tick of the position
    /// @param tickUpper The upper tick of the position
    /// @param liquidity The amount of liquidity L to mint
    /// @param inputToken The token the user is supplying (may be native, i.e. address(0))
    /// @param inputAmount The amount of inputToken supplied (must equal msg.value when inputToken is native)
    /// @param amountInMax The maximum amount of inputToken the swap leg may spend (slippage bound)
    /// @param recipient The address that receives the POSM NFT and any swept leftover input
    /// @param deadline The timestamp after which the call reverts
    struct AddParams {
        PoolKey poolKey;
        int24 tickLower;
        int24 tickUpper;
        uint256 liquidity;
        Currency inputToken;
        uint256 inputAmount;
        uint256 amountInMax;
        address recipient;
        uint256 deadline;
    }

    /// @notice The canonical v4 PositionManager that mints the user's NFT
    IPositionManager public immutable positionManager;

    /// @notice Tracks which ERC-20s this contract has already approved POSM to pull via Permit2
    mapping(address token => bool approved) private _posmApproved;

    /// @notice Thrown when msg.value does not match the native input amount (or is non-zero for ERC-20 input)
    error InvalidEthValue();
    /// @notice Thrown when the call is submitted after its deadline
    error DeadlinePassed(uint256 deadline);
    /// @notice Thrown when the swap leg would spend more input than the caller's slippage bound allows
    error TooMuchInputSpent(uint256 maxInput, uint256 actualInput);

    constructor(IPoolManager _poolManager, IAllowanceTransfer _permit2, IPositionManager _positionManager)
        SafeCallback(_poolManager)
        Permit2Forwarder(_permit2)
    {
        positionManager = _positionManager;
    }

    /// @notice Add liquidity to a pool while holding the two tokens in any ratio (including only one)
    /// @param params The add parameters
    /// @return tokenId The id of the newly minted POSM position
    function add(AddParams calldata params) external payable returns (uint256 tokenId) {
        if (block.timestamp > params.deadline) revert DeadlinePassed(params.deadline);

        // Pull the user's input token into this contract before acquiring the lock.
        _pullInput(params.inputToken, params.inputAmount);

        // Acquire the global v4 lock; the orchestration happens in `_unlockCallback`.
        bytes memory result = poolManager.unlock(abi.encode(params));
        tokenId = abi.decode(result, (uint256));
    }

    /// @notice Orchestrates the mint-first add flow while this contract holds the lock
    function _unlockCallback(bytes calldata data) internal override returns (bytes memory) {
        AddParams memory params = abi.decode(data, (AddParams));
        return abi.encode(_add(params));
    }

    /// @notice The mint-first add flow: borrow the sourced token, mint to the user, repay via swap, sweep
    function _add(AddParams memory p) internal returns (uint256 tokenId) {
        PoolKey memory key = p.poolKey;

        // Identify the input side (held) and the sourced side (must be acquired).
        bool inputIsCurrency0 = Currency.unwrap(p.inputToken) == Currency.unwrap(key.currency0);
        Currency sourced = inputIsCurrency0 ? key.currency1 : key.currency0;

        // Exact amounts POSM will require to mint `liquidity` at the live price.
        (uint160 sqrtPriceX96,,,) = poolManager.getSlot0(key.toId());
        (uint256 amount0, uint256 amount1) = LiquidityAmounts.getAmountsForLiquidity(
            sqrtPriceX96,
            TickMath.getSqrtPriceAtTick(p.tickLower),
            TickMath.getSqrtPriceAtTick(p.tickUpper),
            p.liquidity.toUint128()
        );
        uint256 neededSourced = inputIsCurrency0 ? amount1 : amount0;

        // 1. Flash-borrow the sourced token (plus buffer) so this contract can fund the mint.
        if (neededSourced > 0) _take(sourced, address(this), neededSourced + ROUNDING_BUFFER);

        // 2. Mint the position to the user. POSM pulls the ERC-20 side via Permit2 and settles the native
        //    side (always currency0) from its own balance, so we forward that ETH (plus buffer) and reclaim
        //    the unused remainder via a SWEEP appended inside the mint call.
        uint256 nativeToForward = (key.currency0.isAddressZero() && amount0 > 0) ? amount0 + ROUNDING_BUFFER : 0;
        tokenId = _mintToUser(key, p, nativeToForward);

        if (neededSourced > 0) {
            // 3. Return any unused buffer of the sourced token so zero dust remains in it.
            uint256 surplus = sourced.balanceOfSelf();
            _settle(sourced, address(this), surplus);

            // 4. Repay the remaining flash-borrow with an exact-output swap: input -> sourced.
            uint256 owed = _getFullDebt(sourced);
            _swapExactOutput(key, inputIsCurrency0, owed);
        }

        // 5. Settle the input spent by the swap; enforce the slippage bound.
        uint256 inputSpent = _getFullDebt(p.inputToken);
        if (inputSpent > p.amountInMax) revert TooMuchInputSpent(p.amountInMax, inputSpent);
        _settle(p.inputToken, address(this), inputSpent);

        // 6. Sweep leftover input back to the recipient.
        uint256 leftover = p.inputToken.balanceOfSelf();
        if (leftover > 0) p.inputToken.transfer(p.recipient, leftover);
    }

    /// @notice Mints the position to the user through POSM, settling the mint debt from this contract
    /// @dev `owner` is the user's literal address so the NFT goes to them, not this contract (the locker).
    ///      `nativeToForward` is the ETH sent with the mint to settle the native side; 0 for non-native pools.
    function _mintToUser(PoolKey memory key, AddParams memory p, uint256 nativeToForward)
        internal
        returns (uint256 tokenId)
    {
        _ensurePosmApproval(key.currency0);
        _ensurePosmApproval(key.currency1);

        tokenId = positionManager.nextTokenId();

        // When we forward native ETH for the mint we over-send by the buffer, so append a SWEEP that returns
        // POSM's unused native back to this contract (MSG_SENDER maps to the locker, i.e. this contract).
        bool sweepNative = nativeToForward > 0;

        bytes memory actions = sweepNative
            ? abi.encodePacked(uint8(Actions.MINT_POSITION), uint8(Actions.SETTLE_PAIR), uint8(Actions.SWEEP))
            : abi.encodePacked(uint8(Actions.MINT_POSITION), uint8(Actions.SETTLE_PAIR));
        bytes[] memory params = new bytes[](sweepNative ? 3 : 2);
        // amount maxes are unbounded: the price cannot move between the slot0 read and this mint (no
        // intervening swap), so the pulled amounts are deterministic. Slippage is enforced on the swap leg.
        params[0] = abi.encode(
            key, p.tickLower, p.tickUpper, p.liquidity, type(uint128).max, type(uint128).max, p.recipient, bytes("")
        );
        params[1] = abi.encode(key.currency0, key.currency1);
        if (sweepNative) params[2] = abi.encode(key.currency0, ActionConstants.MSG_SENDER);

        positionManager.modifyLiquiditiesWithoutUnlock{value: nativeToForward}(actions, params);
    }

    /// @notice Exact-output swap on the target pool to source exactly `amountOut` of the missing token
    function _swapExactOutput(PoolKey memory key, bool zeroForOne, uint256 amountOut) internal {
        poolManager.swap(
            key,
            SwapParams({
                zeroForOne: zeroForOne,
                // positive amountSpecified => exact output
                amountSpecified: amountOut.toInt256(),
                sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            bytes("")
        );
    }

    /// @notice Pulls the user's input token into this contract
    /// @dev Native ETH arrives as msg.value; ERC-20 is pulled via Permit2 (user must have approved this contract)
    function _pullInput(Currency inputToken, uint256 inputAmount) internal {
        if (inputToken.isAddressZero()) {
            if (msg.value != inputAmount) revert InvalidEthValue();
        } else {
            if (msg.value != 0) revert InvalidEthValue();
            permit2.transferFrom(msg.sender, address(this), inputAmount.toUint160(), Currency.unwrap(inputToken));
        }
    }

    /// @notice Grants POSM a one-time Permit2 allowance to pull `currency` from this contract during settle
    /// @dev Native currency needs no allowance (POSM settles native from forwarded msg.value).
    function _ensurePosmApproval(Currency currency) internal {
        if (currency.isAddressZero()) return;
        address token = Currency.unwrap(currency);
        if (_posmApproved[token]) return;
        // Mark approved before the external approve calls (checks-effects-interactions). The flag is an
        // idempotent cache; setting it first means a reentrant token's approve() cannot re-enter this with
        // the flag unset, and if either call reverts the whole tx reverts so the flag never persists.
        _posmApproved[token] = true;
        IERC20(token).forceApprove(address(permit2), type(uint256).max);
        permit2.approve(token, address(positionManager), type(uint160).max, type(uint48).max);
    }

    /// @notice Implementation of DeltaResolver._pay: pays tokens owed to the PoolManager
    /// @dev When the payer is this contract we hold the tokens directly; otherwise pull via Permit2.
    function _pay(Currency token, address payer, uint256 amount) internal override {
        if (payer == address(this)) {
            token.transfer(address(poolManager), amount);
        } else {
            permit2.transferFrom(payer, address(poolManager), amount.toUint160(), Currency.unwrap(token));
        }
    }

    /// @notice Accept native ETH delivered by `poolManager.take` during the flow
    receive() external payable {}
}
