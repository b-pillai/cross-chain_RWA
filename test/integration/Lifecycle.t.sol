// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Fixture} from "../utils/Fixture.sol";
import {XTypes} from "../../src/libraries/XTypes.sol";
import {Guards} from "../../src/libraries/Guards.sol";
import {BondToken} from "../../src/BondToken.sol";
import {CrossChainBridge} from "../../src/CrossChainBridge.sol";

/// @notice End-to-end lifecycle under the guarded model G. After every step the test checks
///         I1, I1= (Out + U = E) and, in lock-and-mint, the bridge identity J.
abstract contract LifecycleBase is Fixture {
    function _mode() internal pure virtual returns (bool);

    function setUp() public {
        _deploy(_mode(), Guards.ALL);
    }

    function test_fullLifecycle() public {
        // Registration and authorised issuance (a1, a2)
        registry.issueAuth("auth-1", 1_000);
        registry.issueAuth("auth-2", 500);
        _assertIntegrity(); // U = 1500, Out = 0
        _mintWithAuth("auth-1", alice, 1_000);
        _assertIntegrity();

        // Domestic transfer and freeze (a3, a4)
        vm.prank(alice);
        tokenA.transfer(bob, 200);
        tokenA.freezePartial(bob, 50);
        _assertIntegrity();

        // A -> B transfer (a7, a8)
        XTypes.Transfer memory t1 = _send(CH_A, alice, carol, 300);
        _assertIntegrity();
        _credit(t1, true);
        _assertIntegrity();
        assertEq(tokenB.balanceOf(carol), 300);

        // B -> A transfer back (a7 on B, a8 on A: release in lock mode)
        XTypes.Transfer memory t2 = _send(CH_B, carol, dave, 100);
        _assertIntegrity();
        _credit(t2, true);
        _assertIntegrity();
        assertEq(tokenA.balanceOf(dave), 100);

        // Failed transfer: ineligible recipient -> timeout abort -> refund (a9, a10)
        tokenB.setEligible(dave, false);
        XTypes.Transfer memory t3 = _send(CH_A, bob, dave, 100);
        (XTypes.Attestation memory a, bytes[] memory sigs) = _attDebit(t3, true);
        vm.expectRevert(abi.encodeWithSelector(BondToken.NotEligible.selector, dave));
        bridgeB.credit(t3, a, sigs);
        vm.warp(t3.deadline + 1);
        _abort(t3);
        _assertIntegrity();
        _refund(t3);
        _assertIntegrity();
        assertEq(tokenA.balanceOf(bob), 200);

        // Second issuance, forced transfer and recovery (a5, a6)
        _mintWithAuth("auth-2", bob, 500);
        tokenA.forcedTransfer(bob, alice, 120);
        tokenA.recoverWallet(dave, carol);
        tokenB.recoverWallet(carol, alice);
        _assertIntegrity();

        // Redemption and cancellation, then settlement (a11, a12)
        XTypes.Extinction memory r1 = _redeem(CH_A, alice, 250);
        _assertIntegrity(); // pending counted in Out
        XTypes.Extinction memory r2 = _cancel(CH_A, bob, 10);
        _assertIntegrity();
        _settle(r1, true);
        _settle(r2, true);
        _assertIntegrity();
        assertEq(registry.entitlement(), 1_500 - 260);
        assertEq(_U(), 0);
    }

    /// @notice Several transfers in flight, delivered out of order in both directions.
    function test_concurrentTransfersOutOfOrder() public {
        _issue("a1", alice, 100);
        _issue("a2", bob, 100);
        XTypes.Transfer memory t1 = _send(CH_A, alice, alice, 10);
        XTypes.Transfer memory t2 = _send(CH_A, bob, carol, 20);
        XTypes.Transfer memory t3 = _send(CH_A, alice, dave, 30);
        _assertIntegrity();
        _credit(t3, true);
        _credit(t1, true);
        _assertIntegrity();
        XTypes.Transfer memory t4 = _send(CH_B, dave, bob, 5);
        _credit(t4, true);
        _credit(t2, true);
        _assertIntegrity();
        assertEq(tokenB.balanceOf(dave), 25);
        assertEq(tokenA.balanceOf(bob), 85);
    }

    /// @notice Transfer-redemption race: the same free units cannot be both debited and redeemed.
    function test_transferRedemptionRace() public {
        _issue("a1", alice, 100);
        _send(CH_A, alice, alice, 100);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(BondToken.InsufficientFree.selector, 1, 0));
        tokenA.redeem(1);
        _assertIntegrity();
    }

    /// @notice Issuer freezes the recipient on B while the transfer is in flight. The credit
    ///         still lands (freeze is per chain); the units are then frozen on B.
    function test_freezeDuringSettlement() public {
        _issue("a1", alice, 100);
        XTypes.Transfer memory t = _send(CH_A, alice, bob, 60);
        _credit(t, true);
        tokenB.freezePartial(bob, 60);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(BondToken.InsufficientFree.selector, 1, 0));
        bridgeB.debit(CH_A, bob, 1, uint64(block.timestamp + DL));
        _assertIntegrity();
    }

    /// @notice Post-credit freeze hook bounds the in-flight freeze window (E6): when a recipient's
    ///         entire balance on B is frozen (or freezeIncoming is set for 0-balance accounts) while
    ///         a transfer is in flight, arriving units land frozen and cannot be moved.
    function test_inFlightFreezeBoundsArrivingUnits() public {
        _issue("a1", alice, 100);
        XTypes.Transfer memory tInit = _send(CH_A, alice, bob, 30);
        _credit(tInit, true);

        // Send a second transfer to bob and one to carol (0 balance on B), then freeze both on B while in flight.
        XTypes.Transfer memory tBob = _send(CH_A, alice, bob, 40);
        XTypes.Transfer memory tCarol = _send(CH_A, alice, carol, 30);
        tokenB.freezePartial(bob, 30);
        tokenB.setFreezeIncoming(carol, true);

        _credit(tBob, true);
        _credit(tCarol, true);

        assertEq(tokenB.balanceOf(bob), 70);
        assertEq(tokenB.frozen(bob), 70);
        assertEq(tokenB.freeBalanceOf(bob), 0);

        assertEq(tokenB.balanceOf(carol), 30);
        assertEq(tokenB.frozen(carol), 30);
        assertEq(tokenB.freeBalanceOf(carol), 0);

        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(BondToken.InsufficientFree.selector, 1, 0));
        tokenB.transfer(dave, 1);
        vm.prank(carol);
        vm.expectRevert(abi.encodeWithSelector(BondToken.InsufficientFree.selector, 1, 0));
        bridgeB.debit(CH_A, carol, 1, uint64(block.timestamp + DL));
        _assertIntegrity();
    }

    /// @notice Late credit after the deadline but before any abort is still valid (the
    ///         deadline only enables Abort); once aborted, a credit is impossible.
    function test_creditAbortExclusive() public {
        _issue("a1", alice, 100);
        XTypes.Transfer memory t = _send(CH_A, alice, bob, 10);
        vm.warp(t.deadline + 10);
        _credit(t, true);
        (XTypes.Attestation memory a, bytes[] memory sigs) = _attDebit(t, true);
        vm.expectRevert(CrossChainBridge.AlreadyProcessed.selector);
        bridgeB.abort(t, a, sigs);
        _assertIntegrity();
    }
}

contract LifecycleBurnTest is LifecycleBase {
    function _mode() internal pure override returns (bool) {
        return false;
    }

    /// @notice Burn-and-mint admits redemption on B as well.
    function test_redeemOnSecondaryChain() public {
        _issue("a1", alice, 100);
        XTypes.Transfer memory t = _send(CH_A, alice, alice, 40);
        _credit(t, true);
        XTypes.Extinction memory r = _redeem(CH_B, alice, 40);
        _assertIntegrity();
        _settle(r, true);
        _assertIntegrity();
        assertEq(registry.entitlement(), 60);
    }
}

contract LifecycleLockTest is LifecycleBase {
    function _mode() internal pure override returns (bool) {
        return true;
    }

    /// @notice Proposition 1 (lock-and-mint): Sup_A + Sup_B = Out - Pend + W_B under J.
    function test_prop1_supplySumOvercounts() public {
        _issue("a1", alice, 100);
        XTypes.Transfer memory t = _send(CH_A, alice, alice, 70);
        _credit(t, true);
        _redeem(CH_A, alice, 10);
        uint256 supSum = tokenA.totalSupply() + tokenB.totalSupply();
        assertEq(int256(supSum), _out() - int256(_pending()) + int256(_wrappedB()));
        assertEq(supSum, 160); // 90 on A incl. escrow 70, plus 70 wrapped on B
        assertEq(_out(), 100);
    }
}
