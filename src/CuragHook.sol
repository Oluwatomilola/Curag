// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";

interface ICuragPositionManager {
    // Return the authenticated caller for this active pool and position.
    // Return address(0) if this pool and position have no active operation.
    function liquidityActor(PoolId poolId, bytes32 positionId)
        external view returns (address actor, bool rebalancing);
}

contract CuragHook {
    IPoolManager public immutable poolManager; // The only callback caller.
    ICuragPositionManager public immutable positionManager; // Executes liquidity changes.

    struct Mandate {
        address owner;   // LP who controls this mandate.
        address curator; // Zero means delegation is disabled.
        int24 minTick;   // Lowest permitted lower tick.
        int24 maxTick;   // Highest permitted upper tick.
        int24 minWidth;  // Minimum distance between the two ticks.
    }

    // Each pool and managed position has an independent policy.
    mapping(PoolId => mapping(bytes32 => Mandate)) public mandates;

    error InvalidManager();
    error InvalidHookAddress();
    error WrongPoolHook();
    error InvalidRangePolicy();
    error OnlyPoolManager();
    error OnlyCuragManager();
    error UnknownPosition();
    error UnauthorizedAction();
    error RangeOutsideMandate();

    constructor(IPoolManager poolManager_, ICuragPositionManager positionManager_) {
        if (address(poolManager_) == address(0) || address(positionManager_) == address(0)) {
            revert InvalidManager();
        }

        // v4 reads callback permissions from the low bits of the deployed address.
        uint160 flags = Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG;
        if ((uint160(address(this)) & Hooks.ALL_HOOK_MASK) != flags) revert InvalidHookAddress();

        poolManager = poolManager_;
        positionManager = positionManager_;
    }

    function setMandate(
        PoolKey calldata key,
        uint256 nonce,
        address curator,
        int24 minTick,
        int24 maxTick,
        int24 minWidth
    ) external returns (bytes32 positionId) {
        if (address(key.hooks) != address(this)) revert WrongPoolHook();

        // Require valid, usable endpoints and enough room for the minimum width.
        int24 spacing = key.tickSpacing;
        if (
            spacing < TickMath.MIN_TICK_SPACING || spacing > TickMath.MAX_TICK_SPACING ||
            minTick < TickMath.MIN_TICK || maxTick > TickMath.MAX_TICK ||
            minTick % spacing != 0 || maxTick % spacing != 0 ||
            minWidth <= 0 || int256(maxTick) - int256(minTick) < int256(minWidth)
        ) revert InvalidRangePolicy();

        // The caller owns this nonce space. The ID stays fixed when the ticks move.
        positionId = keccak256(abi.encode(msg.sender, nonce));
        mandates[key.toId()][positionId] = Mandate(msg.sender, curator, minTick, maxTick, minWidth);
    }

    function revokeCurator(PoolId poolId, uint256 nonce) external {
        // Deriving the ID from msg.sender limits this update to the caller's position.
        bytes32 positionId = keccak256(abi.encode(msg.sender, nonce));
        Mandate storage mandate = mandates[poolId][positionId];
        if (mandate.owner != msg.sender) revert UnknownPosition();
        mandate.curator = address(0); // The LP keeps their owner access.
    }

    function beforeAddLiquidity(
        address sender, // The contract that called PoolManager.modifyLiquidity.
        PoolKey calldata key,
        ModifyLiquidityParams calldata params,
        bytes calldata // Callback data has no role in authorization.
    ) external view returns (bytes4) {
        (Mandate storage mandate, bool isOwner) = _authorize(sender, key.toId(), params);

        // The mandate limits the curator. An owner can choose their own range.
        if (!isOwner) {
            int256 width = int256(params.tickUpper) - int256(params.tickLower);
            if (
                params.tickLower < mandate.minTick ||
                params.tickUpper > mandate.maxTick ||
                width < int256(mandate.minWidth)
            ) revert RangeOutsideMandate();
        }

        return IHooks.beforeAddLiquidity.selector; // Accept the liquidity addition.
    }

    function beforeRemoveLiquidity(
        address sender,
        PoolKey calldata key,
        ModifyLiquidityParams calldata params,
        bytes calldata
    ) external view returns (bytes4) {
        // Covers both an LP exit and removal of the old range during a rebalance.
        _authorize(sender, key.toId(), params);
        return IHooks.beforeRemoveLiquidity.selector;
    }

    function _authorize(address sender, PoolId poolId, ModifyLiquidityParams calldata params)
        private view returns (Mandate storage mandate, bool isOwner)
    {
        if (msg.sender != address(poolManager)) revert OnlyPoolManager();
        if (sender != address(positionManager)) revert OnlyCuragManager();

        // The manager passes Curag's stable position ID as the v4 position salt.
        mandate = mandates[poolId][params.salt];
        if (mandate.owner == address(0)) revert UnknownPosition();

        (address actor, bool rebalancing) = positionManager.liquidityActor(poolId, params.salt);
        if (actor == mandate.owner) return (mandate, true);

        // A curator can move liquidity through a rebalance. A zero delta can collect fees.
        if (actor == address(0) || actor != mandate.curator || !rebalancing || params.liquidityDelta == 0) {
            revert UnauthorizedAction();
        }
        return (mandate, false);
    }
}
