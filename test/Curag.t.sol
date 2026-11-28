// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolManager} from "@uniswap/v4-core/src/PoolManager.sol";
import {PoolModifyLiquidityTest} from "@uniswap/v4-core/src/test/PoolModifyLiquidityTest.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {CustomRevert} from "@uniswap/v4-core/src/libraries/CustomRevert.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {CuragHook, ICuragPositionManager} from "../src/CuragHook.sol";
import {CuragHookFactory} from "../src/CuragHookFactory.sol";
import {CuragPositionManager} from "../src/CuragPositionManager.sol";
import {DemoToken} from "../src/DemoToken.sol";

contract CuragTest is Test {
    using StateLibrary for IPoolManager;

    uint128 constant LIQ = 1_000 ether;
    uint128 constant CAP = type(uint128).max;
    uint160 constant PRICE = 1 << 96;

    IPoolManager core;
    CuragHook hook;
    CuragHookFactory factory;
    CuragPositionManager manager;
    PoolKey key;
    PoolId pool;
    DemoToken token0;
    DemoToken token1;
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address curator = makeAddr("curator");
    address outsider = makeAddr("outsider");
    bytes32 aliceId;
    bytes32 bobId;

    function setUp() public {
        core = IPoolManager(address(new PoolManager(address(this))));
        manager = new CuragPositionManager(core);
        factory = new CuragHookFactory();
        hook = factory.deploy(core, manager, _mine(core, manager));
        manager.bindHook(hook);
        DemoToken a = new DemoToken("Demo A", "DA", address(this));
        DemoToken b = new DemoToken("Demo B", "DB", address(this));
        (token0, token1) = address(a) < address(b) ? (a, b) : (b, a);
        key = PoolKey(Currency.wrap(address(token0)), Currency.wrap(address(token1)), 3000, 60, IHooks(address(hook)));
        core.initialize(key, PRICE);
        pool = key.toId();

        _fund(alice);
        _fund(bob);
        aliceId = _open(alice, 0, 600, -1200, 1200);
        bobId = _open(bob, 0, 1200, -1200, 1200);
    }

    function testSameCuratorDifferentMandatesAndAtomicRollback() public {
        vm.prank(curator);
        uint128 result = manager.rebalance(key, aliceId, -420, 480, 1);
        (, int24 lower, int24 upper, uint128 liquidity) = manager.positions(pool, aliceId);
        assertEq(lower, -420);
        assertEq(upper, 480);
        assertEq(liquidity, result);
        assertEq(core.getPositionLiquidity(pool, keccak256(abi.encodePacked(address(manager), lower, upper, aliceId))), liquidity);

        vm.expectRevert(_wrapped(IHooks.beforeAddLiquidity.selector, CuragHook.RangeOutsideMandate.selector));
        vm.prank(curator);
        manager.rebalance(key, bobId, -420, 480, 1);
        (, lower, upper, liquidity) = manager.positions(pool, bobId);
        assertEq(lower, -1200);
        assertEq(upper, 1200);
        assertEq(liquidity, LIQ);
        assertEq(core.getPositionLiquidity(pool, keccak256(abi.encodePacked(address(manager), lower, upper, bobId))), LIQ);
    }

    function testRevocationPreservesExitAndOtherMandate() public {
        vm.prank(alice);
        hook.revokeCurator(pool, 0);
        vm.expectRevert(_wrapped(IHooks.beforeRemoveLiquidity.selector, CuragHook.UnauthorizedAction.selector));
        vm.prank(curator);
        manager.rebalance(key, aliceId, -420, 480, 1);

        vm.prank(curator);
        manager.rebalance(key, bobId, -660, 600, 1);
        uint256 balanceBefore = token0.balanceOf(alice);
        vm.prank(alice);
        manager.close(key, aliceId, 0, 0);
        (address owner,,,) = manager.positions(pool, aliceId);
        assertEq(owner, address(0));
        assertGt(token0.balanceOf(alice), balanceBefore);
        assertEq(token0.balanceOf(address(manager)), 0);
        assertEq(token1.balanceOf(address(manager)), 0);
    }

    function testMandateCanBeUpdatedButOnlyForCallersNonce() public {
        vm.prank(outsider);
        bytes32 otherId = hook.setMandate(key, 0, outsider, -1200, 1200, 60);
        assertNotEq(otherId, aliceId);
        (address originalOwner, address originalCurator,,,,,,,,) = hook.mandates(pool, aliceId);
        assertEq(originalOwner, alice);
        assertEq(originalCurator, curator);

        vm.prank(alice);
        assertEq(hook.setMandate(key, 0, bob, -1200, 1200, 600), aliceId);
        vm.expectRevert(_wrapped(IHooks.beforeRemoveLiquidity.selector, CuragHook.UnauthorizedAction.selector));
        vm.prank(curator);
        manager.rebalance(key, aliceId, -420, 480, 1);
        vm.prank(bob);
        manager.rebalance(key, aliceId, -420, 480, 1);
    }

    function testOwnerCanMoveOutsideTheirMandate() public {
        vm.prank(alice);
        manager.rebalance(key, aliceId, -180, 180, 1);
        (, int24 lower, int24 upper,) = manager.positions(pool, aliceId);
        assertEq(lower, -180);
        assertEq(upper, 180);
    }

    function testOnlyOwnerCanCollectOrClose() public {
        vm.startPrank(curator);
        vm.expectRevert(CuragPositionManager.OnlyOwner.selector);
        manager.close(key, aliceId, 0, 0);
        vm.expectRevert(CuragPositionManager.OnlyOwner.selector);
        manager.collectFees(key, aliceId);
        vm.stopPrank();
    }

    function testOrdinarySwapAndFeeWithdrawal() public {
        PoolSwapTest router = new PoolSwapTest(core);
        token0.approve(address(router), 1 ether);
        uint256 balanceBefore = token1.balanceOf(address(this));
        router.swap(key, SwapParams(true, -1 ether, TickMath.MIN_SQRT_PRICE + 1), PoolSwapTest.TestSettings(false, false), "");
        assertGt(token1.balanceOf(address(this)), balanceBefore);
        uint256 aliceBefore = token0.balanceOf(alice);
        vm.prank(alice);
        manager.collectFees(key, aliceId);
        assertGt(token0.balanceOf(alice), aliceBefore);
    }

    function testRebalancePaysFeesAndNoManagerCustody() public {
        PoolSwapTest router = new PoolSwapTest(core);
        token0.approve(address(router), 1 ether);
        router.swap(key, SwapParams(true, -1 ether, TickMath.MIN_SQRT_PRICE + 1), PoolSwapTest.TestSettings(false, false), "");
        uint256 aliceBefore = token0.balanceOf(alice);
        uint256 curatorBefore = token0.balanceOf(curator);
        vm.prank(curator);
        manager.rebalance(key, aliceId, -420, 480, 1);
        assertGt(token0.balanceOf(alice), aliceBefore);
        assertEq(token0.balanceOf(curator), curatorBefore);
        assertEq(token0.balanceOf(address(manager)), 0);
        assertEq(token1.balanceOf(address(manager)), 0);
        (address actor, bool rebalancing) = manager.liquidityActor(pool, aliceId);
        assertEq(actor, address(0));
        assertFalse(rebalancing);
        assertFalse(manager.inProgress(pool, aliceId));
    }

    function testCuratorControlsAndPayoutRecipient() public {
        vm.prank(alice);
        hook.setMandateWithControls(key, 0, curator, -1800, 1800, 600, LIQ, PRICE, PRICE, 1 days);

        vm.expectRevert(CuragPositionManager.InsufficientReinvestment.selector);
        vm.prank(curator);
        manager.rebalance(key, aliceId, -420, 480, 1);

        vm.prank(curator);
        manager.rebalance(key, aliceId, -420, 480, LIQ);
        vm.expectRevert(CuragHook.RebalanceCooldown.selector);
        vm.prank(curator);
        manager.rebalance(key, aliceId, -480, 480, LIQ);

        uint256 outsiderBefore = token0.balanceOf(outsider);
        vm.prank(alice);
        manager.setPayoutRecipient(key, aliceId, outsider);
        vm.prank(alice);
        manager.close(key, aliceId, 0, 0);
        assertGt(token0.balanceOf(outsider), outsiderBefore);
        assertEq(hook.mandateOwner(pool, aliceId), address(0));
        vm.expectRevert(CuragPositionManager.MissingMandate.selector);
        vm.prank(alice);
        manager.open(key, 0, -1200, 1200, LIQ, CAP, CAP);
    }

    function testCuratorPriceBandAndRecipientGuards() public {
        vm.prank(alice);
        hook.setMandateWithControls(key, 0, curator, -1800, 1800, 600, 1, PRICE + 1, type(uint160).max, 0);
        vm.expectRevert(CuragPositionManager.PriceOutsideMandate.selector);
        vm.prank(curator);
        manager.rebalance(key, aliceId, -420, 480, 1);

        vm.expectRevert(CuragPositionManager.InvalidRecipient.selector);
        vm.prank(alice);
        manager.setPayoutRecipient(key, aliceId, address(0));
        vm.expectRevert(CuragPositionManager.OnlyOwner.selector);
        vm.prank(outsider);
        manager.setPayoutRecipient(key, aliceId, outsider);
        vm.expectRevert(CuragPositionManager.UnknownPosition.selector);
        vm.prank(alice);
        manager.setPayoutRecipient(key, bytes32(uint256(99)), outsider);
    }

    function testFuzzRoundingLeavesNoManagerBalanceAndNoCuratorGain(int24 randomTick) public {
        int24 upper = int24(bound(int256(randomTick), 3, 30)) * 60;
        uint256 curator0 = token0.balanceOf(curator);
        uint256 curator1 = token1.balanceOf(curator);
        vm.prank(curator);
        manager.rebalance(key, aliceId, -420, upper, 1);
        assertEq(token0.balanceOf(address(manager)), 0);
        assertEq(token1.balanceOf(address(manager)), 0);
        assertEq(token0.balanceOf(curator), curator0);
        assertEq(token1.balanceOf(curator), curator1);
        assertFalse(manager.inProgress(pool, aliceId));
    }

    function testBadOpenRollsBackAndRetryWorks() public {
        vm.startPrank(alice);
        bytes32 id = hook.setMandate(key, 2, curator, -1800, 1800, 600);
        vm.expectRevert(CuragPositionManager.TokenLimit.selector);
        manager.open(key, 2, -1200, 1200, LIQ, 0, CAP);
        (address owner,,,) = manager.positions(pool, id);
        assertEq(owner, address(0));
        assertEq(manager.open(key, 2, -1200, 1200, LIQ, CAP, CAP), id);
        vm.expectRevert(CuragPositionManager.ExistingPosition.selector);
        manager.open(key, 2, -1200, 1200, LIQ, CAP, CAP);
        vm.stopPrank();
    }

    function testSingleSidedOpenAndClose() public {
        bytes32 id = _open(alice, 3, 600, 60, 1200);
        uint256 oldBalance = token1.balanceOf(alice);
        vm.prank(alice);
        manager.close(key, id, 0, 0);
        assertEq(token1.balanceOf(alice), oldBalance);
    }

    function testZeroLiquidityOrMissingMandateRejected() public {
        vm.expectRevert(CuragPositionManager.InvalidLiquidity.selector);
        manager.open(key, 7, -1200, 1200, 0, CAP, CAP);
        vm.expectRevert(CuragPositionManager.InvalidLiquidity.selector);
        manager.open(key, 7, -1200, 1200, CAP, CAP, CAP);
        vm.expectRevert(CuragPositionManager.MissingMandate.selector);
        manager.open(key, 7, -1200, 1200, LIQ, CAP, CAP);
    }

    function testBadRangeUnknownPositionAndSameRange() public {
        vm.expectRevert(CuragPositionManager.InvalidRange.selector);
        manager.rebalance(key, aliceId, -421, 480, 1);
        vm.expectRevert(CuragPositionManager.InvalidRange.selector);
        manager.rebalance(key, aliceId, 480, 480, 1);
        vm.expectRevert(CuragPositionManager.UnknownPosition.selector);
        manager.rebalance(key, bytes32(0), -420, 480, 1);
        vm.expectRevert(CuragPositionManager.SameRange.selector);
        manager.rebalance(key, aliceId, -1200, 1200, 1);
    }

    function testMinimumLiquidityAndWithdrawalLimitsRollback() public {
        vm.expectRevert(CuragPositionManager.InsufficientReinvestment.selector);
        vm.prank(curator);
        manager.rebalance(key, aliceId, -420, 480, CAP);
        vm.expectRevert(CuragPositionManager.TokenLimit.selector);
        vm.prank(alice);
        manager.close(key, aliceId, CAP, 0);
        (address owner, int24 lower, int24 upper, uint128 liquidity) = manager.positions(pool, aliceId);
        assertEq(owner, alice);
        assertEq(lower, -1200);
        assertEq(upper, 1200);
        assertEq(liquidity, LIQ);
    }

    function testZeroReinvestmentReverts() public {
        bytes32 id = _open(alice, 5, 600, 60, 1200);
        vm.expectRevert(CuragPositionManager.InsufficientReinvestment.selector);
        vm.prank(curator);
        manager.rebalance(key, id, -1200, -60, 0);
    }

    function testUnexpectedPoolAndCallbackCannotBeUsed() public {
        PoolKey memory alternate = key;
        alternate.hooks = IHooks(address(0));
        vm.expectRevert(CuragPositionManager.InvalidPool.selector);
        manager.close(alternate, aliceId, 0, 0);
        alternate = key;
        alternate.currency0 = Currency.wrap(address(0));
        vm.expectRevert(CuragPositionManager.InvalidPool.selector);
        manager.open(alternate, 0, -1200, 1200, LIQ, CAP, CAP);
        alternate = key;
        alternate.fee = 0x800000;
        vm.expectRevert(CuragPositionManager.InvalidPool.selector);
        manager.open(alternate, 0, -1200, 1200, LIQ, CAP, CAP);
        vm.expectRevert(CuragPositionManager.OnlyPoolManager.selector);
        manager.unlockCallback("");
        vm.expectRevert(CuragPositionManager.UnexpectedUnlock.selector);
        vm.prank(address(core));
        manager.unlockCallback("");
    }

    function testDirectCoreLiquidityUsesHookAndIsRejected() public {
        PoolModifyLiquidityTest router = new PoolModifyLiquidityTest(core);
        vm.expectRevert(_wrapped(IHooks.beforeAddLiquidity.selector, CuragHook.OnlyCuragManager.selector));
        router.modifyLiquidity(key, ModifyLiquidityParams(-600, 600, 1 ether, aliceId), "");
    }

    function testBindingIsOnceAndRequiresDeployer() public {
        vm.prank(outsider);
        vm.expectRevert(CuragPositionManager.OnlyDeployer.selector);
        manager.bindHook(hook);
        vm.expectRevert(CuragPositionManager.InvalidHook.selector);
        manager.bindHook(hook);
        CuragPositionManager fresh = new CuragPositionManager(core);
        vm.expectRevert(CuragPositionManager.InvalidHook.selector);
        fresh.bindHook(hook);
        vm.expectRevert(CuragPositionManager.InvalidHook.selector);
        fresh.bindHook(CuragHook(address(0)));
    }

    function testInvalidHookDeployments() public {
        vm.expectRevert(CuragHook.InvalidManager.selector);
        new CuragHook(IPoolManager(address(0)), manager);
        vm.expectRevert();
        factory.deploy(core, manager, bytes32(0));
    }

    function testInvalidPoliciesAndCallbacks() public {
        PoolKey memory other = key;
        other.hooks = IHooks(address(0));
        vm.expectRevert(CuragHook.WrongPoolHook.selector);
        hook.setMandate(other, 2, curator, -1200, 1200, 600);
        vm.expectRevert(CuragHook.InvalidRangePolicy.selector);
        hook.setMandate(key, 2, curator, -100, 1200, 600);
        vm.expectRevert(CuragHook.InvalidRangePolicy.selector);
        hook.setMandate(key, 2, curator, -1200, 1200, 0);
        vm.expectRevert(CuragHook.InvalidRangePolicy.selector);
        hook.setMandate(key, 2, curator, -1200, 1200, 2460);
        vm.expectRevert(CuragHook.InvalidRebalanceControls.selector);
        hook.setMandateWithControls(key, 2, curator, -1200, 1200, 600, 0, 1, type(uint160).max, 0);
        vm.expectRevert(CuragHook.UnknownPosition.selector);
        hook.revokeCurator(pool, 99);
        vm.expectRevert(CuragHook.UnknownPosition.selector);
        hook.curatorControls(pool, bytes32(uint256(99)));
        vm.expectRevert(CuragHook.OnlyCuragManager.selector);
        hook.consumeCuratorRebalance(pool, aliceId);
        vm.expectRevert(CuragHook.OnlyCuragManager.selector);
        hook.clearMandate(pool, aliceId);

        ModifyLiquidityParams memory p = ModifyLiquidityParams(-600, 600, 1, aliceId);
        vm.expectRevert(CuragHook.OnlyPoolManager.selector);
        hook.beforeAddLiquidity(address(manager), key, p, "");
        vm.expectRevert(CuragHook.OnlyCuragManager.selector);
        vm.prank(address(core));
        hook.beforeAddLiquidity(outsider, key, p, "");
        p.salt = bytes32(0);
        vm.expectRevert(CuragHook.UnknownPosition.selector);
        vm.prank(address(core));
        hook.beforeAddLiquidity(address(manager), key, p, "");
    }

    function testMandatesDoNotCrossPools() public {
        PoolKey memory other = key;
        other.fee = 500;
        core.initialize(other, PRICE);
        PoolId otherPool = other.toId();

        vm.startPrank(alice);
        vm.expectRevert(CuragPositionManager.MissingMandate.selector);
        manager.open(other, 0, -1200, 1200, LIQ, CAP, CAP);
        assertEq(hook.setMandate(other, 0, bob, -1800, 1800, 600), aliceId);
        manager.open(other, 0, -1200, 1200, LIQ, CAP, CAP);
        vm.stopPrank();

        vm.expectRevert(_wrapped(IHooks.beforeRemoveLiquidity.selector, CuragHook.UnauthorizedAction.selector));
        vm.prank(curator);
        manager.rebalance(other, aliceId, -420, 480, 1);
        vm.prank(bob);
        manager.rebalance(other, aliceId, -420, 480, 1);
        (, int24 originalLower,,) = manager.positions(pool, aliceId);
        (, int24 newLower,,) = manager.positions(otherPool, aliceId);
        assertEq(originalLower, -1200);
        assertEq(newLower, -420);
    }

    function testCuratorCannotCrossLowerBoundary() public {
        vm.expectRevert(_wrapped(IHooks.beforeAddLiquidity.selector, CuragHook.RangeOutsideMandate.selector));
        vm.prank(curator);
        manager.rebalance(key, aliceId, -1860, 480, 1);
    }

    function testInsufficientAllowanceRollsBackLiquidityAndManagerState() public {
        vm.startPrank(alice);
        bytes32 id = hook.setMandate(key, 6, curator, -1800, 1800, 600);
        token1.approve(address(manager), 0);
        uint256 balanceBefore = token0.balanceOf(alice);
        vm.expectRevert();
        manager.open(key, 6, -1200, 1200, LIQ, CAP, CAP);
        (address owner,,,) = manager.positions(pool, id);
        assertEq(owner, address(0));
        assertEq(token0.balanceOf(alice), balanceBefore);
        assertEq(core.getPositionLiquidity(pool, keccak256(abi.encodePacked(address(manager), int24(-1200), int24(1200), id))), 0);
        vm.stopPrank();
    }

    function testFuzzCuratorRespectsEachTickBoundary(int24 randomTick) public {
        int24 upper = int24(bound(int256(randomTick), 1, 60)) * 60;
        bool allowed = upper <= 1800 && upper + 420 >= 600;
        if (!allowed) {
            vm.expectRevert(_wrapped(IHooks.beforeAddLiquidity.selector, CuragHook.RangeOutsideMandate.selector));
        }
        vm.prank(curator);
        manager.rebalance(key, aliceId, -420, upper, 1);
    }

    function _open(address owner, uint256 nonce, int24 width, int24 lower, int24 upper) private returns (bytes32 id) {
        vm.startPrank(owner);
        id = hook.setMandate(key, nonce, curator, -1800, 1800, width);
        assertEq(manager.open(key, nonce, lower, upper, LIQ, CAP, CAP), id);
        vm.stopPrank();
    }

    function _fund(address owner) private {
        token0.transfer(owner, 10_000 ether);
        token1.transfer(owner, 10_000 ether);
        vm.startPrank(owner);
        token0.approve(address(manager), CAP);
        token1.approve(address(manager), CAP);
        vm.stopPrank();
    }

    function _wrapped(bytes4 callback, bytes4 cause) private view returns (bytes memory) {
        return abi.encodeWithSelector(
            CustomRevert.WrappedError.selector, address(hook), callback,
            abi.encodeWithSelector(cause), abi.encodeWithSelector(Hooks.HookCallFailed.selector)
        );
    }

    function _mine(IPoolManager poolManager, ICuragPositionManager positionManager) private view returns (bytes32) {
        bytes32 hash = factory.initCodeHash(poolManager, positionManager);
        for (uint256 i = 1; i < 200_000; ++i) {
            address candidate = address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), address(factory), i, hash)))));
            if ((uint160(candidate) & Hooks.ALL_HOOK_MASK) == 0x0a00) return bytes32(i);
        }
        revert("hook salt was not found");
    }
}
