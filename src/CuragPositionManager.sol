// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {LiquidityAmounts} from "@uniswap/v4-periphery/src/libraries/LiquidityAmounts.sol";
import {CuragHook, ICuragPositionManager} from "./CuragHook.sol";

/// @notice Owns core positions, and returns all idle tokens and fees to their LPs.
contract CuragPositionManager is ICuragPositionManager, IUnlockCallback, ReentrancyGuard {
    using SafeERC20 for IERC20;
    using StateLibrary for IPoolManager;

    IPoolManager public immutable poolManager;
    address private immutable deployer;
    CuragHook public hook;

    enum Action { Open, Rebalance, Close, Collect }

    struct Position {
        address owner;
        int24 lower;
        int24 upper;
        uint128 liquidity;
    }

    struct Operation {
        Action action;
        PoolKey key;
        bytes32 id;
        Position position;
        int24 lower;
        int24 upper;
        uint128 liquidity;
        uint128 limit0;
        uint128 limit1;
    }

    struct Context {
        PoolId poolId;
        bytes32 positionId;
        address actor;
        bool rebalancing;
        bytes32 operationHash;
    }

    Context private active;
    mapping(PoolId => mapping(bytes32 => Position)) public positions;
    mapping(PoolId => mapping(bytes32 => address)) public payoutRecipients;
    mapping(PoolId => mapping(bytes32 => bool)) public inProgress;

    error OnlyDeployer();
    error InvalidHook();
    error OnlyPoolManager();
    error InvalidPool();
    error InvalidRange();
    error InvalidLiquidity();
    error ExistingPosition();
    error MissingMandate();
    error UnknownPosition();
    error OnlyOwner();
    error SameRange();
    error InsufficientReinvestment();
    error TokenLimit();
    error InvalidRecipient();
    error UnexpectedUnlock();
    error PriceOutsideMandate();

    event HookBound(address indexed hook);
    event PositionOpened(PoolId indexed pool, bytes32 indexed id, address indexed owner);
    event PositionRebalanced(PoolId indexed pool, bytes32 indexed id, int24 lower, int24 upper, uint128 liquidity);
    event PositionClosed(PoolId indexed pool, bytes32 indexed id);
    event FeesCollected(PoolId indexed pool, bytes32 indexed id);
    event PayoutRecipientSet(PoolId indexed pool, bytes32 indexed id, address indexed recipient);

    constructor(IPoolManager poolManager_) {
        poolManager = poolManager_;
        deployer = msg.sender;
    }

    function bindHook(CuragHook hook_) external {
        if (msg.sender != deployer) revert OnlyDeployer();
        if (
            address(hook) != address(0) || address(hook_).code.length == 0
                || address(hook_.poolManager()) != address(poolManager)
                || address(hook_.positionManager()) != address(this)
        ) revert InvalidHook();
        hook = hook_;
        emit HookBound(address(hook_));
    }

    function liquidityActor(PoolId poolId, bytes32 positionId)
        external view returns (address actor, bool rebalancing)
    {
        Context memory ctx = active;
        if (PoolId.unwrap(ctx.poolId) == PoolId.unwrap(poolId) && ctx.positionId == positionId) {
            return (ctx.actor, ctx.rebalancing);
        }
        return (address(0), false);
    }

    function open(
        PoolKey calldata key, uint256 nonce, int24 lower, int24 upper, uint128 liquidity,
        uint128 max0, uint128 max1
    ) external nonReentrant returns (bytes32 id) {
        PoolId pool = _pool(key);
        _validateRange(key, lower, upper);
        if (liquidity == 0 || liquidity > uint128(type(int128).max)) revert InvalidLiquidity();
        id = keccak256(abi.encode(msg.sender, nonce));
        if (positions[pool][id].owner != address(0)) revert ExistingPosition();
        address owner = hook.mandateOwner(pool, id);
        if (owner != msg.sender) revert MissingMandate();
        Position memory position = Position(owner, lower, upper, liquidity);
        positions[pool][id] = position;
        payoutRecipients[pool][id] = owner;
        _execute(pool, Operation(Action.Open, key, id, position, lower, upper, liquidity, max0, max1));
        emit PositionOpened(pool, id, owner);
    }

    /// @dev Reinvests principal without swaps or additional token approvals.
    function rebalance(
        PoolKey calldata key, bytes32 id, int24 lower, int24 upper, uint128 minLiquidity
    ) external nonReentrant returns (uint128 liquidity) {
        PoolId pool = _pool(key);
        _validateRange(key, lower, upper);
        Position memory position = _position(pool, id);
        if (position.lower == lower && position.upper == upper) revert SameRange();
        if (msg.sender != position.owner) {
            (uint128 policyMinimum, uint160 minPrice, uint160 maxPrice,,) = hook.curatorControls(pool, id);
            if (minLiquidity < policyMinimum) revert InsufficientReinvestment();
            (uint160 price,,,) = poolManager.getSlot0(pool);
            if (price < minPrice || price > maxPrice) revert PriceOutsideMandate();
            hook.consumeCuratorRebalance(pool, id);
        }
        liquidity = _execute(
            pool, Operation(Action.Rebalance, key, id, position, lower, upper, minLiquidity, 0, 0)
        );
        positions[pool][id] = Position(position.owner, lower, upper, liquidity);
        emit PositionRebalanced(pool, id, lower, upper, liquidity);
    }

    function close(PoolKey calldata key, bytes32 id, uint128 min0, uint128 min1) external nonReentrant {
        PoolId pool = _pool(key);
        Position memory position = _position(pool, id);
        if (position.owner != msg.sender) revert OnlyOwner();
        delete positions[pool][id];
        _execute(pool, Operation(Action.Close, key, id, position, 0, 0, 0, min0, min1));
        delete payoutRecipients[pool][id];
        hook.clearMandate(pool, id);
        emit PositionClosed(pool, id);
    }

    function setPayoutRecipient(PoolKey calldata key, bytes32 id, address recipient) external nonReentrant {
        if (recipient == address(0)) revert InvalidRecipient();
        PoolId pool = _pool(key);
        Position storage position = positions[pool][id];
        if (position.owner == address(0)) revert UnknownPosition();
        if (position.owner != msg.sender) revert OnlyOwner();
        payoutRecipients[pool][id] = recipient;
        emit PayoutRecipientSet(pool, id, recipient);
    }

    function collectFees(PoolKey calldata key, bytes32 id) external nonReentrant {
        PoolId pool = _pool(key);
        Position memory position = _position(pool, id);
        if (position.owner != msg.sender) revert OnlyOwner();
        _execute(pool, Operation(Action.Collect, key, id, position, 0, 0, 0, 0, 0));
        emit FeesCollected(pool, id);
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(poolManager)) revert OnlyPoolManager();
        Context memory ctx = active;
        if (ctx.actor == address(0) || keccak256(data) != ctx.operationHash) revert UnexpectedUnlock();
        Operation memory op = abi.decode(data, (Operation));
        if (
            PoolId.unwrap(op.key.toId()) != PoolId.unwrap(ctx.poolId) || op.id != ctx.positionId
            || !inProgress[ctx.poolId][ctx.positionId]
        ) revert UnexpectedUnlock();
        if (op.action == Action.Open) {
            (BalanceDelta cost,) = _modify(op, op.lower, op.upper, int256(uint256(op.liquidity)));
            _pay(op.key.currency0, op.position.owner, cost.amount0(), op.limit0);
            _pay(op.key.currency1, op.position.owner, cost.amount1(), op.limit1);
            return abi.encode(op.liquidity);
        }

        int256 change = op.action == Action.Collect ? int256(0) : -int256(uint256(op.position.liquidity));
        (BalanceDelta proceeds, BalanceDelta fees) = _modify(op, op.position.lower, op.position.upper, change);
        if (op.action == Action.Rebalance) {
            return abi.encode(_reinvest(op, proceeds, fees));
        }

        address recipient = payoutRecipients[op.key.toId()][op.id];
        _take(op.key.currency0, recipient, proceeds.amount0(), op.limit0);
        _take(op.key.currency1, recipient, proceeds.amount1(), op.limit1);
        return abi.encode(uint128(0));
    }

    function _reinvest(Operation memory op, BalanceDelta proceeds, BalanceDelta fees)
        private returns (uint128 liquidity)
    {
        BalanceDelta principal = proceeds - fees;
        (uint160 price,,,) = poolManager.getSlot0(op.key.toId());
        liquidity = LiquidityAmounts.getLiquidityForAmounts(
            price, TickMath.getSqrtPriceAtTick(op.lower), TickMath.getSqrtPriceAtTick(op.upper),
            uint128(principal.amount0()), uint128(principal.amount1())
        );
        if (liquidity == 0 || liquidity < op.liquidity || liquidity > uint128(type(int128).max)) {
            revert InsufficientReinvestment();
        }

        (BalanceDelta cost,) = _modify(op, op.lower, op.upper, int256(uint256(liquidity)));
        if (principal.amount0() + cost.amount0() < 0 || principal.amount1() + cost.amount1() < 0) {
            revert InsufficientReinvestment();
        }
        BalanceDelta residual = proceeds + cost;
        address recipient = payoutRecipients[op.key.toId()][op.id];
        _take(op.key.currency0, recipient, residual.amount0(), 0);
        _take(op.key.currency1, recipient, residual.amount1(), 0);
    }

    function _execute(PoolId pool, Operation memory op) private returns (uint128 result) {
        bytes memory data = abi.encode(op);
        inProgress[pool][op.id] = true;
        active = Context(pool, op.id, msg.sender, op.action == Action.Rebalance, keccak256(data));
        result = abi.decode(poolManager.unlock(data), (uint128));
        delete active;
        delete inProgress[pool][op.id];
    }

    function _modify(Operation memory op, int24 lower, int24 upper, int256 change)
        private returns (BalanceDelta delta, BalanceDelta fees)
    {
        return poolManager.modifyLiquidity(op.key, ModifyLiquidityParams(lower, upper, change, op.id), "");
    }

    function _pool(PoolKey calldata key) private view returns (PoolId) {
        address token0 = Currency.unwrap(key.currency0);
        address token1 = Currency.unwrap(key.currency1);
        if (
            address(hook) == address(0) || address(key.hooks) != address(hook)
                || token0 == address(0) || token0 >= token1 || key.fee > 1_000_000
        ) revert InvalidPool();
        return key.toId();
    }

    function _position(PoolId pool, bytes32 id) private view returns (Position memory position) {
        position = positions[pool][id];
        if (position.owner == address(0)) revert UnknownPosition();
    }

    function _validateRange(PoolKey calldata key, int24 lower, int24 upper) private pure {
        int24 spacing = key.tickSpacing;
        if (
            spacing < TickMath.MIN_TICK_SPACING || spacing > TickMath.MAX_TICK_SPACING
                || lower < TickMath.MIN_TICK || upper > TickMath.MAX_TICK || lower >= upper
                || lower % spacing != 0 || upper % spacing != 0
        ) revert InvalidRange();
    }

    function _pay(Currency token, address owner, int128 delta, uint128 maximum) private {
        if (delta > 0) revert TokenLimit();
        uint256 amount = uint256(-int256(delta));
        if (amount > maximum) revert TokenLimit();
        if (amount == 0) return;
        poolManager.sync(token);
        IERC20(Currency.unwrap(token)).safeTransferFrom(owner, address(poolManager), amount);
        poolManager.settle();
    }

    function _take(Currency token, address owner, int128 delta, uint128 minimum) private {
        if (delta < 0 || uint128(delta) < minimum) revert TokenLimit();
        if (delta != 0) poolManager.take(token, owner, uint128(delta));
    }
}
