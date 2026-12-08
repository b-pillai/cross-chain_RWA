// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Fixture} from "../utils/Fixture.sol";
import {XTypes} from "../../src/libraries/XTypes.sol";
import {Guards} from "../../src/libraries/Guards.sol";

/// @notice RQ4 / H4 gas-cost comparisons across Unguarded (U = 0x00), Baseline (B = 0x47),
///         and Safeguarded (G = 0x7F) configurations, plus G6 batch amortization (n = 4, 8).
contract RQ4CostTest is Fixture {
    struct OpGas {
        uint256 debit;
        uint256 credit;
        uint256 xfer;
        uint256 settle;
        uint256 mint;
    }

    function _measureOps(bool lockMode, uint8 g) internal returns (OpGas memory r) {
        _deploy(lockMode, g);
        _issue("seed", alice, 1_000);

        uint64 dl = uint64(block.timestamp) + DL;
        uint256 g0;

        vm.prank(alice);
        g0 = gasleft();
        bytes32 id = bridgeA.debit(CH_B, bob, 100, dl);
        r.debit = g0 - gasleft();
        id;

        XTypes.Transfer memory t = XTypes.Transfer(CH_A, 0, CH_B, alice, bob, 100, dl);
        (XTypes.Attestation memory ad, bytes[] memory sd) = _attDebit(t, true);
        g0 = gasleft();
        bridgeB.credit(t, ad, sd);
        r.credit = g0 - gasleft();

        vm.prank(alice);
        g0 = gasleft();
        tokenA.transfer(bob, 50);
        r.xfer = g0 - gasleft();

        vm.prank(alice);
        tokenA.redeem(40);
        XTypes.Extinction memory req = XTypes.Extinction(CH_A, 0, alice, 40, XTypes.EXT_REDEEM);
        (XTypes.Attestation memory ae, bytes[] memory se) = _attExt(req, true);
        g0 = gasleft();
        registry.settle(req, ae, se);
        r.settle = g0 - gasleft();

        if (Guards.on(g, Guards.G6_ENTITLEMENT_MINT)) {
            registry.issueAuth("g6-single", 100);
            (XTypes.Attestation memory aa, bytes[] memory sa) = _attAuth("g6-single", 100, true);
            g0 = gasleft();
            tokenA.mintAuthorised("g6-single", dave, 100, aa, sa);
            r.mint = g0 - gasleft();
        } else {
            g0 = gasleft();
            tokenA.mintByRole(dave, 100);
            r.mint = g0 - gasleft();
        }
    }

    function test_RQ4_gasDelta_U_vs_B_vs_G_lockAndBurn() public {
        for (uint256 m = 0; m < 2; m++) {
            bool lockMode = (m == 1);
            OpGas memory u = _measureOps(lockMode, Guards.UNGUARDED);
            OpGas memory b = _measureOps(lockMode, Guards.BASELINE);
            OpGas memory g = _measureOps(lockMode, Guards.ALL);

            emit log_named_uint(lockMode ? "lock_Debit_U" : "burn_Debit_U", u.debit);
            emit log_named_uint(lockMode ? "lock_Debit_B" : "burn_Debit_B", b.debit);
            emit log_named_uint(lockMode ? "lock_Debit_G" : "burn_Debit_G", g.debit);
            emit log_named_uint(lockMode ? "lock_Credit_U" : "burn_Credit_U", u.credit);
            emit log_named_uint(lockMode ? "lock_Credit_B" : "burn_Credit_B", b.credit);
            emit log_named_uint(lockMode ? "lock_Credit_G" : "burn_Credit_G", g.credit);
            emit log_named_uint(lockMode ? "lock_Xfer_U" : "burn_Xfer_U", u.xfer);
            emit log_named_uint(lockMode ? "lock_Xfer_G" : "burn_Xfer_G", g.xfer);
            emit log_named_uint(lockMode ? "lock_Settle_U" : "burn_Settle_U", u.settle);
            emit log_named_uint(lockMode ? "lock_Settle_G" : "burn_Settle_G", g.settle);
            emit log_named_uint(lockMode ? "lock_Mint_B" : "burn_Mint_B", b.mint);
            emit log_named_uint(lockMode ? "lock_Mint_G" : "burn_Mint_G", g.mint);

            // G vs B: Debit & Credit overhead <= 500 gas (G1/G2/G7 already in B)
            assertLe(g.debit > b.debit ? g.debit - b.debit : 0, 500);
            assertLe(g.credit > b.credit ? g.credit - b.credit : 0, 500);
            // Xfer (G5) and Settle (G4) vs U/B stay tiny (< 1,000 gas)
            assertLt(g.xfer - b.xfer, 1_000);
            assertLt(g.xfer - u.xfer, 1_000);
            assertLt(g.settle - b.settle, 1_000);
            assertLt(g.settle - u.settle, 1_000);
            // Total G vs U per-transfer (Debit + Credit) pays only G1+G2 storage check (~25k-30k gas)
            assertGt(g.credit, u.credit);
            assertLt((g.debit + g.credit) - (u.debit + u.credit), 40_000);
            assertGt(g.mint, u.mint);
        }
    }

    function test_RQ4_batchMintAmortization_reducesPerHolderG6Cost() public {
        _deploy(false, Guards.ALL);

        // Single mintAuthorised cost
        registry.issueAuth("single-1", 100);
        (XTypes.Attestation memory a1, bytes[] memory s1) = _attAuth("single-1", 100, true);
        uint256 g0 = gasleft();
        tokenA.mintAuthorised("single-1", alice, 100, a1, s1);
        uint256 gasSingle = g0 - gasleft();

        // Batch of 8 holders shares one AttestationVerifier.verify call
        bytes32 batchId = keccak256("batch-8");
        bytes32[] memory alphas = new bytes32[](8);
        address[] memory tos = new address[](8);
        uint256[] memory amts = new uint256[](8);
        for (uint256 i = 0; i < 8; i++) {
            alphas[i] = keccak256(abi.encode("b8", i));
            tos[i] = alice;
            amts[i] = 50;
        }
        registry.issueAuthBatch(batchId, alphas, amts);
        XTypes.Attestation memory ab =
            XTypes.Attestation(CH_R, address(registry), XTypes.ATT_AUTH_BATCH, XTypes.authBatchHash(batchId, alphas, amts), true);
        bytes[] memory sb = _sign(verifierA, ab, THRESHOLD);
        g0 = gasleft();
        tokenA.mintAuthorisedBatch(batchId, alphas, tos, amts, ab, sb);
        uint256 gasBatch8 = (g0 - gasleft()) / 8;

        emit log_named_uint("G6_single_mintAuthorised", gasSingle);
        emit log_named_uint("G6_batch8_per_holder", gasBatch8);
        assertLt(gasBatch8, gasSingle / 2);
    }
}
