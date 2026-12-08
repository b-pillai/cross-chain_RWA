// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

/// @title Guards
/// @notice Bit flags for the seven protocol guards G1–G7 of the Stage 2 model.
///         As in the TLA+ specification, the guarded model G, the baseline B and every
///         ablation G\g are configurations of the same contracts; only these flags differ.
library Guards {
    uint8 internal constant G1_REPLAY = 1 << 0; // destination processes each id at most once
    uint8 internal constant G2_FINAL_CREDIT = 1 << 1; // credit only on a finalised debit
    uint8 internal constant G3_ABORT_BEFORE_REFUND = 1 << 2; // refund only on a finalised destination abort
    uint8 internal constant G4_FINAL_SETTLE = 1 << 3; // registry settles only finalised extinctions
    uint8 internal constant G5_BRIDGE_ISOLATION = 1 << 4; // admin/user moves cannot touch the bridge account
    uint8 internal constant G6_ENTITLEMENT_MINT = 1 << 5; // mint consumes a fresh registry authorisation
    uint8 internal constant G7_SOURCE_NONCE = 1 << 6; // source assigns identifiers from a monotone nonce

    /// @notice Guarded model G.
    uint8 internal constant ALL = 0x7F;

    /// @notice Baseline B: conventional bridge hygiene (G1, G2, G3, G7) without G4, G5, G6.
    uint8 internal constant BASELINE = G1_REPLAY | G2_FINAL_CREDIT | G3_ABORT_BEFORE_REFUND | G7_SOURCE_NONCE;

    /// @notice Unguarded baseline U: all seven protocol guards G1–G7 disabled (0x00).
    uint8 internal constant UNGUARDED = 0x00;

    function on(uint8 flags, uint8 g) internal pure returns (bool) {
        return flags & g != 0;
    }
}
