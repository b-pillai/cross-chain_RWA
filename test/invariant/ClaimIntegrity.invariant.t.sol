// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {StdInvariant} from "forge-std/StdInvariant.sol";
import {Guards} from "../../src/libraries/Guards.sol";
import {ClaimHandler} from "./ClaimHandler.sol";

/// @notice Stateful fuzzing of the guarded model G. Each invariant is checked after every
///         handler call. This is bounded random testing of the implementation, not a proof;
///         its role is implementation conformance (assumption T4), complementing TLC.
abstract contract ClaimIntegrityBase is StdInvariant, Test {
    ClaimHandler internal handler;

    function _mode() internal pure virtual returns (bool);

    function setUp() public {
        // FUZZ_GUARDS lets scripts/run_ablation_fuzz.sh run the same suite against G\g and B,
        // where failures are expected; the default is the guarded model G.
        uint8 g = uint8(vm.envOr("FUZZ_GUARDS", uint256(Guards.ALL)));
        handler = new ClaimHandler(_mode(), g);
        targetContract(address(handler));
    }

    /// @notice With RECORD_COVERAGE=true, append the per-action success counts to a CSV so that coverage
    ///         (non-vacuity) can be reported; see scripts/summarise_invariant_coverage.py.
    function afterInvariant() public {
        string memory line = _mode() ? "lock" : "burn";
        uint256 n = handler.actionCount();
        for (uint256 i = 0; i < n; i++) {
            string memory a = handler.actionName(i);
            line = string.concat(line, ",", a, "=", vm.toString(handler.ok(a)));
        }
        if (vm.envOr("RECORD_COVERAGE", false) && vm.envOr("FUZZ_GUARDS", uint256(Guards.ALL)) == Guards.ALL) {
            vm.writeLine(string.concat("results/invariant_coverage_", _mode() ? "lock" : "burn", ".csv"), line);
        }
    }

    function invariant_I1_claimConservation() public view {
        assertLe(handler.out(), handler.E(), "I1");
    }

    function invariant_I1eq_noLoss() public view {
        assertEq(handler.out() + handler.U(), handler.E(), "I1=");
    }

    function invariant_I2_uniqueness() public view {
        assertTrue(handler.uniqueness(), "I2");
    }

    function invariant_I3_ownershipConsistency() public view {
        assertTrue(handler.ownershipConsistency(), "I3");
    }

    function invariant_W3_settledCanonical() public view {
        assertTrue(handler.settledAreCanonical(), "W3/I5");
    }

    function invariant_bridgeAccounting() public view {
        if (handler.isLock()) assertTrue(handler.J(), "J");
        else assertTrue(handler.bridgesEmpty(), "burn: bridge accounts empty");
    }

    function invariant_frozenWithinBalance() public view {
        assertTrue(handler.frozenWithinBalance(), "frz <= bal");
    }
}

contract ClaimIntegrityBurnInvariant is ClaimIntegrityBase {
    function _mode() internal pure override returns (bool) {
        return false;
    }
}

contract ClaimIntegrityLockInvariant is ClaimIntegrityBase {
    function _mode() internal pure override returns (bool) {
        return true;
    }
}
