// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Fixture} from "../utils/Fixture.sol";
import {XTypes} from "../../src/libraries/XTypes.sol";
import {Guards} from "../../src/libraries/Guards.sol";
import {BondToken} from "../../src/BondToken.sol";
import {CrossChainBridge} from "../../src/CrossChainBridge.sol";

/// @notice Stateful-fuzzing handler. Every public function is one model action (a1–a16) or an
///         adversarial capability from Stage 2, Section 10. Assumption T1 is encoded as:
///         the committee signs a *finalised* attestation only for a canonical event; it may
///         sign a *tentative* attestation for any event, including one that a reorganisation
///         later removed (represented by an arbitrary, non-canonical descriptor).
contract ClaimHandler is Fixture {
    using XTypes for XTypes.Transfer;
    using XTypes for XTypes.Extinction;

    uint256 internal authCounter;
    bytes32[] internal unminted;
    mapping(bytes32 => bool) public abortedDesc; // Abort(tau) in L_dst, per descriptor
    XTypes.Extinction[] internal settledList;

    /// @notice Number of calls per action that completed (state changed). Reverted calls roll
    ///         back their increment, so ok[a] counts only effective executions (non-vacuity).
    mapping(string => uint256) public ok;
    string[] internal actionNames;

    constructor(bool lockMode_, uint8 guards_) {
        _deploy(lockMode_, guards_);
        if (!Guards.on(guards_, Guards.G5_BRIDGE_ISOLATION)) {
            tokenA.setEligible(address(bridgeA), true);
            tokenB.setEligible(address(bridgeB), true);
        }
        // Seed each holder with an authorised position so that actions have material early.
        for (uint256 i = 0; i < holders.length; i++) {
            _issue(keccak256(abi.encode("seed", i)), holders[i], 500);
        }
        string[23] memory names = [
            "issueAndMint",
            "issueAuthOnly",
            "mintPending",
            "remintUsedAuth",
            "roleOnlyMint",
            "xfer",
            "freeze",
            "unfreeze",
            "force",
            "recover",
            "send",
            "sendWithChosenNonce",
            "deliverFinal",
            "deliverTentative",
            "deliverReorgedDebit",
            "abortTransfer",
            "refundAborted",
            "refundOnTimeout",
            "redeem",
            "cancel",
            "settleFinal",
            "settleReorgedExt",
            "tick"
        ];
        for (uint256 i = 0; i < names.length; i++) {
            actionNames.push(names[i]);
        }
    }

    function actionCount() external view returns (uint256) {
        return actionNames.length;
    }

    function actionName(uint256 i) external view returns (string memory) {
        return actionNames[i];
    }

    // ---- selectors -----------------------------------------------------------------------

    function _ch(uint256 s) internal pure returns (uint64) {
        return s % 2 == 0 ? CH_A : CH_B;
    }

    function _holder(uint256 s) internal view returns (address) {
        return holders[s % holders.length];
    }

    /// @dev Holders plus the bridge account of chain `ch`, so that admin actions also probe G5.
    function _account(uint64 ch, uint256 s) internal view returns (address) {
        uint256 i = s % (holders.length + 1);
        return i == holders.length ? address(_bridge(ch)) : holders[i];
    }

    // ---- a1, a2 ---------------------------------------------------------------------------

    function issueAndMint(uint256 hSeed, uint256 amt) external {
        amt = bound(amt, 1, 1_000);
        bytes32 alpha = keccak256(abi.encode("auth", authCounter++));
        _issue(alpha, _holder(hSeed), amt);
        ok["issueAndMint"]++;
    }

    function issueAuthOnly(uint256 amt) external {
        amt = bound(amt, 1, 1_000);
        bytes32 alpha = keccak256(abi.encode("auth", authCounter++));
        registry.issueAuth(alpha, amt);
        unminted.push(alpha);
        ok["issueAuthOnly"]++;
    }

    function mintPending(uint256 idx, uint256 hSeed) external {
        if (unminted.length == 0) return;
        bytes32 alpha = unminted[idx % unminted.length];
        _mintWithAuth(alpha, _holder(hSeed), registry.authAmount(alpha));
        ok["mintPending"]++;
    }

    /// @notice Adversarial issuer error: re-use an authorisation already consumed (G6).
    function remintUsedAuth(uint256 idx, uint256 hSeed) external {
        uint256 n = registry.authCount();
        if (n == 0) return;
        bytes32 alpha = registry.authIds(idx % n);
        if (!tokenA.usedAuth(alpha)) return; // only probe consumed authorisations
        _mintWithAuth(alpha, _holder(hSeed), registry.authAmount(alpha));
        ok["remintUsedAuth"]++;
    }

    /// @notice Adversarial issuer error: role-only mint (rejected under G6).
    function roleOnlyMint(uint256 hSeed, uint256 amt) external {
        tokenA.mintByRole(_holder(hSeed), bound(amt, 1, 1_000));
        ok["roleOnlyMint"]++;
    }

    // ---- a3–a6 ----------------------------------------------------------------------------

    function xfer(uint256 cSeed, uint256 fSeed, uint256 tSeed, uint256 amt) external {
        BondToken tk = _token(_ch(cSeed));
        address f = _holder(fSeed);
        uint256 free_ = tk.freeBalanceOf(f);
        if (free_ == 0) return;
        vm.prank(f);
        tk.transfer(_holder(tSeed), bound(amt, 1, free_));
        ok["xfer"]++;
    }

    function freeze(uint256 cSeed, uint256 hSeed, uint256 amt) external {
        BondToken tk = _token(_ch(cSeed));
        address h = _holder(hSeed);
        uint256 room = tk.balanceOf(h) - tk.frozen(h);
        if (room == 0) return;
        tk.freezePartial(h, bound(amt, 1, room));
        ok["freeze"]++;
    }

    function unfreeze(uint256 cSeed, uint256 hSeed, uint256 amt) external {
        BondToken tk = _token(_ch(cSeed));
        address h = _holder(hSeed);
        uint256 f = tk.frozen(h);
        if (f == 0) return;
        tk.unfreezePartial(h, bound(amt, 1, f));
        ok["unfreeze"]++;
    }

    function force(uint256 cSeed, uint256 fSeed, uint256 tSeed, uint256 amt) external {
        uint64 ch = _ch(cSeed);
        BondToken tk = _token(ch);
        address f = _account(ch, fSeed);
        uint256 bal = tk.balanceOf(f);
        tk.forcedTransfer(f, _account(ch, tSeed), bal == 0 ? 0 : bound(amt, 1, bal));
        ok["force"]++;
    }

    function recover(uint256 cSeed, uint256 fSeed, uint256 tSeed) external {
        uint64 ch = _ch(cSeed);
        address f = _account(ch, fSeed);
        address t = _account(ch, tSeed);
        if (f == t) return;
        _token(ch).recoverWallet(f, t);
        ok["recover"]++;
    }

    // ---- a7–a10 ---------------------------------------------------------------------------

    function send(uint256 cSeed, uint256 fSeed, uint256 tSeed, uint256 amt) external {
        uint64 ch = _ch(cSeed);
        address f = _holder(fSeed);
        uint256 free_ = _token(ch).freeBalanceOf(f);
        if (free_ == 0) return;
        _send(ch, f, _holder(tSeed), bound(amt, 1, free_));
        ok["send"]++;
    }

    /// @notice Debit with a caller-chosen nonce from a small range (G7 must reject).
    function sendWithChosenNonce(uint256 cSeed, uint256 fSeed, uint256 tSeed, uint256 amt, uint64 nonce) external {
        uint64 ch = _ch(cSeed);
        address f = _holder(fSeed);
        uint256 free_ = _token(ch).freeBalanceOf(f);
        if (free_ == 0) return;
        _sendWithNonce(
            ch, uint64(bound(nonce, 0, 3)), f, _holder(tSeed), bound(amt, 1, free_), uint64(block.timestamp + DL)
        );
        ok["sendWithChosenNonce"]++;
    }

    /// @notice Honest relayer delivers a finalised attestation of a canonical debit. Repeated
    ///         calls on the same index model replay and duplicate delivery.
    function deliverFinal(uint256 idx) external {
        if (transfers.length == 0) return;
        XTypes.Transfer memory t = transfers[idx % transfers.length];
        _credit(t, true);
        ok["deliverFinal"]++;
    }

    /// @notice Delivery of a tentative attestation of a canonical debit (G2 must reject).
    function deliverTentative(uint256 idx) external {
        if (transfers.length == 0) return;
        _credit(transfers[idx % transfers.length], false);
        ok["deliverTentative"]++;
    }

    /// @notice Reorganisation: a tentative attestation of a debit that is no longer canonical.
    function deliverReorgedDebit(uint256 cSeed, uint256 fSeed, uint256 tSeed, uint256 amt, uint64 nonce) external {
        uint64 src = _ch(cSeed);
        XTypes.Transfer memory t = XTypes.Transfer(
            src,
            uint64(bound(nonce, 10_000, 20_000)),
            src == CH_A ? CH_B : CH_A,
            _holder(fSeed),
            _holder(tSeed),
            bound(amt, 1, 1_000),
            uint64(block.timestamp + DL)
        );
        _credit(t, false);
        ok["deliverReorgedDebit"]++;
    }

    function abortTransfer(uint256 idx) external {
        if (transfers.length == 0) return;
        XTypes.Transfer memory t = transfers[idx % transfers.length];
        if (block.timestamp <= t.deadline) vm.warp(t.deadline + 1);
        _abort(t);
        abortedDesc[t.hash()] = true;
        ok["abortTransfer"]++;
    }

    /// @notice Refund with a finalised attestation of a canonical Abort only (T1).
    function refundAborted(uint256 idx) external {
        if (transfers.length == 0) return;
        XTypes.Transfer memory t = transfers[idx % transfers.length];
        if (!abortedDesc[t.hash()]) return;
        _refund(t);
        ok["refundAborted"]++;
    }

    /// @notice Source-side timeout refund without abort evidence (G3 must reject).
    function refundOnTimeout(uint256 idx) external {
        if (transfers.length == 0) return;
        XTypes.Transfer memory t = transfers[idx % transfers.length];
        if (block.timestamp <= t.deadline) vm.warp(t.deadline + 1);
        XTypes.Attestation memory none;
        _bridge(t.srcChain).refund(t, none, new bytes[](0));
        ok["refundOnTimeout"]++;
    }

    // ---- a11, a12 -------------------------------------------------------------------------

    function redeem(uint256 cSeed, uint256 hSeed, uint256 amt) external {
        uint64 ch = _ch(cSeed);
        address h = _holder(hSeed);
        uint256 free_ = _token(ch).freeBalanceOf(h);
        if (free_ == 0) return;
        _redeem(ch, h, bound(amt, 1, free_));
        ok["redeem"]++;
    }

    function cancel(uint256 cSeed, uint256 hSeed, uint256 amt) external {
        uint64 ch = _ch(cSeed);
        address h = _holder(hSeed);
        uint256 bal = _token(ch).balanceOf(h);
        if (bal == 0) return;
        _cancel(ch, h, bound(amt, 1, bal));
        ok["cancel"]++;
    }

    function settleFinal(uint256 idx) external {
        if (extinctions.length == 0) return;
        XTypes.Extinction memory r = extinctions[idx % extinctions.length];
        _settle(r, true);
        settledList.push(r);
        ok["settleFinal"]++;
    }

    /// @notice Reorganisation: tentative evidence of an extinction that is no longer canonical.
    function settleReorgedExt(uint256 cSeed, uint256 hSeed, uint256 amt, uint64 nonce) external {
        XTypes.Extinction memory r = XTypes.Extinction(
            _ch(cSeed), uint64(bound(nonce, 10_000, 20_000)), _holder(hSeed), bound(amt, 1, 1_000), XTypes.EXT_REDEEM
        );
        _settle(r, false);
        settledList.push(r);
        ok["settleReorgedExt"]++;
    }

    // ---- a16 ------------------------------------------------------------------------------

    function tick(uint256 dt) external {
        vm.warp(block.timestamp + bound(dt, 1, 2 hours));
        ok["tick"]++;
    }

    // ---- views for invariants -------------------------------------------------------------

    function out() external view returns (int256) {
        return _out();
    }

    function E() external view returns (int256) {
        return _E();
    }

    function U() external view returns (int256) {
        return _U();
    }

    function J() external view returns (bool) {
        return _J();
    }

    function isLock() external view returns (bool) {
        return lockMode;
    }

    function bridgesEmpty() external view returns (bool) {
        return tokenA.balanceOf(address(bridgeA)) == 0 && tokenB.balanceOf(address(bridgeB)) == 0;
    }

    /// @notice I2 / W0: at most one Debit and at most one Credit per identifier.
    function uniqueness() external view returns (bool) {
        for (uint256 i = 0; i < transfers.length; i++) {
            XTypes.Transfer memory t = transfers[i];
            bytes32 id = t.id();
            if (_bridge(t.srcChain).debitsPerId(id) > 1) return false;
            if (_bridge(t.dstChain).creditsPerId(id) > 1) return false;
        }
        return true;
    }

    /// @notice I3: no descriptor is both credited and refunded.
    function ownershipConsistency() external view returns (bool) {
        for (uint256 i = 0; i < transfers.length; i++) {
            XTypes.Transfer memory t = transfers[i];
            bytes32 h = t.hash();
            if (_bridge(t.dstChain).creditedDesc(h) && _bridge(t.srcChain).refunded(h)) return false;
        }
        return true;
    }

    /// @notice W3: every settled extinction exists on its chain.
    function settledAreCanonical() external view returns (bool) {
        for (uint256 i = 0; i < settledList.length; i++) {
            XTypes.Extinction memory r = settledList[i];
            if (_token(r.chain).extinctionHash(r.rid()) != r.hash()) return false;
        }
        return true;
    }

    function frozenWithinBalance() external view returns (bool) {
        for (uint256 i = 0; i < holders.length; i++) {
            if (tokenA.frozen(holders[i]) > tokenA.balanceOf(holders[i])) return false;
            if (tokenB.frozen(holders[i]) > tokenB.balanceOf(holders[i])) return false;
        }
        return true;
    }

    function counts() external view returns (uint256 nTransfers, uint256 nExt, uint256 nSettled, uint256 nAuth) {
        return (transfers.length, extinctions.length, settledList.length, registry.authCount());
    }
}
