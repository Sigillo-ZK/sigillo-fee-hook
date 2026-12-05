// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {SafeCast} from "v4-core/src/libraries/SafeCast.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {BalanceDelta} from "v4-core/src/types/BalanceDelta.sol";
import {BeforeSwapDelta, BeforeSwapDeltaLibrary, toBeforeSwapDelta} from "v4-core/src/types/BeforeSwapDelta.sol";
import {Ownable2Step, Ownable} from "@openzeppelin/contracts/access/Ownable2Step.sol";

/// @title SigilloFeeHook
/// @notice Uniswap v4 hook that charges a share of the ETH side of every swap in a pool that
/// uses it, on buys and on sells, to fund development. The fee is split between three wallets.
///
/// What is fixed and what is not:
///   - The rate can never be above 5% (`MAX_FEE_BPS`). That ceiling is a constant.
///   - The owner can set the rate anywhere from zero up to that ceiling, can change how the fee
///     is divided between the three wallets, and can replace a wallet. Nothing else.
///   - Each wallet can also hand its own place to a new address.
///   - Nothing the owner or a wallet can do stops a swap: see "paying out" below.
///
/// The fee is always taken in ETH (currency0), never in the token, so a trader gives no approval
/// to this hook and a protected SGL holder gets no extra confirmation because of it. A hook can
/// only charge the currency its callback controls, so collection is split across two callbacks:
///   - ETH is the specified amount (exact-in buy, exact-out sell): charged in beforeSwap.
///   - ETH is the unspecified amount (exact-in sell, exact-out buy): charged in afterSwap.
/// Pools whose currency0 is not ETH pass through untaxed.
///
/// A swap only moves the fee into this contract and never calls a wallet. Paying it out is a
/// separate call, `distribute`, which anyone can make. So a wallet that cannot receive ETH, or
/// one replaced by a contract that reverts on purpose, cannot block a trade or the other
/// wallets: its part waits here until it can be paid.
///
/// The deployed address must carry the hook's permissions in its low 14 bits
/// (beforeSwap | afterSwap | beforeSwapReturnDelta | afterSwapReturnDelta = 0x00CC),
/// so deployment goes through CREATE2 with a mined salt.
contract SigilloFeeHook is IHooks, Ownable2Step {
    using SafeCast for uint256;

    /// @notice The highest the fee can ever be set: 5% of the ETH side.
    uint256 public constant MAX_FEE_BPS = 500;
    uint256 internal constant BPS = 10_000;
    uint256 internal constant WALLETS = 3;

    IPoolManager public immutable poolManager;

    /// @notice The fee, in basis points of the ETH side of a swap. Never above `MAX_FEE_BPS`.
    uint16 public feeBps;

    /// @notice The three wallets the fee is divided between.
    address[3] public recipients;
    /// @notice Each wallet's part of the fee, in basis points. Always sums to 10,000.
    uint16[3] public shares;
    /// @notice ETH already set aside for a wallet and not yet paid out.
    uint256[3] public owed;
    uint256 internal totalOwed;

    event FeeChanged(uint16 from, uint16 to);
    event SharesUpdated(uint16[3] shares);
    event RecipientChanged(uint256 indexed index, address indexed from, address indexed to);
    event Paid(uint256 indexed index, address indexed to, uint256 amount);

    error NotPoolManager();
    error ZeroAddress();
    error SharesMustSumTo100Pct();
    error FeeAboveMaximum();
    error HookNotImplemented();

    constructor(IPoolManager pm, address[3] memory recipients_, uint16[3] memory shares_, uint16 feeBps_, address owner_)
        Ownable(owner_)
    {
        if (feeBps_ > MAX_FEE_BPS) revert FeeAboveMaximum();
        feeBps = feeBps_;
        for (uint256 i; i < WALLETS; i++) {
            if (recipients_[i] == address(0)) revert ZeroAddress();
        }
        _checkShares(shares_);
        poolManager = pm;
        recipients = recipients_;
        shares = shares_;
        Hooks.validateHookPermissions(IHooks(address(this)), getHookPermissions());
    }

    /// @dev Fees arrive here as plain ETH from the pool manager.
    receive() external payable {}

    // ── paying out ──

    /// @notice Fees collected and not yet set aside for any wallet.
    function unassigned() public view returns (uint256) {
        return address(this).balance - totalOwed;
    }

    /// @notice What `distribute` would send each wallet right now.
    function pending() external view returns (uint256[3] memory out) {
        uint256[3] memory parts = _split(unassigned());
        for (uint256 i; i < WALLETS; i++) {
            out[i] = owed[i] + parts[i];
        }
    }

    /// @notice Pay every wallet what it is due. Anyone can call this. A wallet that refuses ETH
    /// is skipped and keeps its amount for a later call.
    function distribute() external {
        _assign();
        for (uint256 i; i < WALLETS; i++) {
            _pay(i);
        }
    }

    /// @notice Pay one wallet only. For when another wallet makes `distribute` fail as a whole,
    /// for example by using up all the gas it is given.
    function pay(uint256 index) external {
        _assign();
        _pay(index);
    }

    function _pay(uint256 i) private {
        uint256 amount = owed[i];
        if (amount == 0) return;
        owed[i] = 0;
        totalOwed -= amount;
        address to = recipients[i];
        (bool ok,) = to.call{value: amount}("");
        if (ok) {
            emit Paid(i, to, amount);
        } else {
            owed[i] += amount;
            totalOwed += amount;
        }
    }

    /// @notice Change the fee, anywhere from zero to `MAX_FEE_BPS`. It applies to swaps from the
    /// next one on. A trader's own price limit covers a change that lands just before their swap:
    /// the swap gives at least what they asked for, or it fails.
    function setFee(uint16 newFeeBps) external onlyOwner {
        if (newFeeBps > MAX_FEE_BPS) revert FeeAboveMaximum();
        emit FeeChanged(feeBps, newFeeBps);
        feeBps = newFeeBps;
    }

    /// @notice Change how the fee is divided. Fees collected so far are set aside at the old
    /// division first, so a change never reaches back.
    /// @param newShares Basis points per wallet; must sum to exactly 10,000. Zero is allowed.
    function setShares(uint16[3] calldata newShares) external onlyOwner {
        _checkShares(newShares);
        _assign();
        shares = newShares;
        emit SharesUpdated(newShares);
    }

    /// @notice Give one of the three places to a new address. The wallet holding the place can
    /// hand it on, and so can the owner (for a wallet whose key is lost, or a change of team).
    ///
    /// When the owner does it, the fees collected so far are settled first: the wallet being
    /// replaced is paid its part up to this moment, so a replacement never reaches back. If that
    /// wallet cannot receive ETH, its part stays with the place and goes to the new address.
    /// When a wallet hands on its own place, what is waiting for it follows to the new address.
    function setRecipient(uint256 index, address to) external {
        address from = recipients[index];
        if (msg.sender != from) {
            _checkOwner();
            _assign();
            _pay(index);
        }
        if (to == address(0)) revert ZeroAddress();
        recipients[index] = to;
        emit RecipientChanged(index, from, to);
    }

    function _checkShares(uint16[3] memory s) private pure {
        if (uint256(s[0]) + s[1] + s[2] != BPS) revert SharesMustSumTo100Pct();
    }

    /// @dev Divides `amount` by `shares`. Integer division can leave a few wei; they go to the
    /// last wallet with a non-zero share, so the parts always sum to `amount`.
    function _split(uint256 amount) private view returns (uint256[3] memory parts) {
        uint16[3] memory s = shares;
        uint256 last;
        for (uint256 i; i < WALLETS; i++) {
            if (s[i] > 0) last = i;
        }
        uint256 remaining = amount;
        for (uint256 i; i < WALLETS; i++) {
            if (s[i] == 0) continue;
            parts[i] = i == last ? remaining : (amount * s[i]) / BPS;
            remaining -= parts[i];
        }
    }

    /// @dev Sets aside everything collected so far, at the current division.
    function _assign() private {
        uint256 amount = unassigned();
        if (amount == 0) return;
        uint256[3] memory parts = _split(amount);
        for (uint256 i; i < WALLETS; i++) {
            owed[i] += parts[i];
        }
        totalOwed += amount;
    }

    // ── the hook ──

    modifier onlyPoolManager() {
        if (msg.sender != address(poolManager)) revert NotPoolManager();
        _;
    }

    function getHookPermissions() public pure returns (Hooks.Permissions memory) {
        return Hooks.Permissions({
            beforeInitialize: false,
            afterInitialize: false,
            beforeAddLiquidity: false,
            afterAddLiquidity: false,
            beforeRemoveLiquidity: false,
            afterRemoveLiquidity: false,
            beforeSwap: true,
            afterSwap: true,
            beforeDonate: false,
            afterDonate: false,
            beforeSwapReturnDelta: true,
            afterSwapReturnDelta: true,
            afterAddLiquidityReturnDelta: false,
            afterRemoveLiquidityReturnDelta: false
        });
    }

    /// @dev ETH (currency0) is the specified amount iff exactIn == zeroForOne: the input is ETH on
    /// exact-in buys, and the output is ETH on exact-out sells.
    function _ethSpecified(IPoolManager.SwapParams calldata p) private pure returns (bool) {
        return (p.amountSpecified < 0) == p.zeroForOne;
    }

    function beforeSwap(address, PoolKey calldata key, IPoolManager.SwapParams calldata params, bytes calldata)
        external
        override
        onlyPoolManager
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        if (!key.currency0.isAddressZero() || !_ethSpecified(params)) {
            return (IHooks.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, 0);
        }
        uint256 amount = params.amountSpecified < 0 ? uint256(-params.amountSpecified) : uint256(params.amountSpecified);
        uint256 fee = (amount * feeBps) / BPS;
        if (fee == 0) return (IHooks.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, 0);

        // The take puts the hook at -fee; the returned delta credits it +fee. Net zero for the
        // hook, and the trader's settlement covers the difference.
        poolManager.take(key.currency0, address(this), fee);
        return (IHooks.beforeSwap.selector, toBeforeSwapDelta(fee.toInt128(), 0), 0);
    }

    function afterSwap(address, PoolKey calldata key, IPoolManager.SwapParams calldata params, BalanceDelta delta, bytes calldata)
        external
        override
        onlyPoolManager
        returns (bytes4, int128)
    {
        if (!key.currency0.isAddressZero() || _ethSpecified(params)) {
            return (IHooks.afterSwap.selector, 0);
        }
        int128 a0 = delta.amount0();
        uint256 amount = a0 < 0 ? uint256(uint128(-a0)) : uint256(uint128(a0));
        uint256 fee = (amount * feeBps) / BPS;
        if (fee == 0) return (IHooks.afterSwap.selector, 0);

        poolManager.take(key.currency0, address(this), fee);
        return (IHooks.afterSwap.selector, fee.toInt128());
    }

    // Unused callbacks. The permission bits stop the pool manager from calling these; reverting
    // keeps a misconfigured deployment loud instead of silently skipping fees.

    function beforeInitialize(address, PoolKey calldata, uint160) external pure override returns (bytes4) {
        revert HookNotImplemented();
    }

    function afterInitialize(address, PoolKey calldata, uint160, int24) external pure override returns (bytes4) {
        revert HookNotImplemented();
    }

    function beforeAddLiquidity(address, PoolKey calldata, IPoolManager.ModifyLiquidityParams calldata, bytes calldata)
        external
        pure
        override
        returns (bytes4)
    {
        revert HookNotImplemented();
    }

    function afterAddLiquidity(
        address,
        PoolKey calldata,
        IPoolManager.ModifyLiquidityParams calldata,
        BalanceDelta,
        BalanceDelta,
        bytes calldata
    ) external pure override returns (bytes4, BalanceDelta) {
        revert HookNotImplemented();
    }

    function beforeRemoveLiquidity(address, PoolKey calldata, IPoolManager.ModifyLiquidityParams calldata, bytes calldata)
        external
        pure
        override
        returns (bytes4)
    {
        revert HookNotImplemented();
    }

    function afterRemoveLiquidity(
        address,
        PoolKey calldata,
        IPoolManager.ModifyLiquidityParams calldata,
        BalanceDelta,
        BalanceDelta,
        bytes calldata
    ) external pure override returns (bytes4, BalanceDelta) {
        revert HookNotImplemented();
    }

    function beforeDonate(address, PoolKey calldata, uint256, uint256, bytes calldata) external pure override returns (bytes4) {
        revert HookNotImplemented();
    }

    function afterDonate(address, PoolKey calldata, uint256, uint256, bytes calldata) external pure override returns (bytes4) {
        revert HookNotImplemented();
    }
}
