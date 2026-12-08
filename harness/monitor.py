"""Formal bridge-balance monitors for RQ1 (lock-and-mint J and burn-and-mint J_burn).

In lock-and-mint (Equation 8 / Liu et al. [9] counterpart):
    J_lock := (bal_A(beta_A) == W_B + sum_{InF} amt) and (bal_B(beta_B) == 0)

In burn-and-mint (net cross-chain mints vs. burns at the bridge boundary):
    J_burn := (bridge_credits + bridge_refunds - bridge_debits + sum_{InF} amt == 0)
              and (bal_A(beta_A) == 0) and (bal_B(beta_B) == 0)

Both invariants observe only bridge-boundary inflows/outflows (plus escrow balances) and
remain blind to claim violations originating in off-bridge issuer mints (CE5 / G6) or
settlement on reorganised extinction evidence (CE3 / G4).
"""
from __future__ import annotations


def lock_bridge_monitor(escrow_a: int, bridge_b: int, wrapped_b: int, in_flight: int) -> bool:
    """Lock-and-mint escrow identity J."""
    return escrow_a == wrapped_b + in_flight and bridge_b == 0


def burn_bridge_monitor(
    bridge_debits: int,
    bridge_credits: int,
    bridge_refunds: int,
    in_flight: int,
    escrow_a: int = 0,
    bridge_b: int = 0,
) -> bool:
    """Burn-and-mint net bridge-flow identity J_burn: net mints/refunds minus burns == -in_flight."""
    return (bridge_credits + bridge_refunds - bridge_debits + in_flight == 0) and escrow_a == 0 and bridge_b == 0


def evaluate_bridge_monitor(
    mode: str,
    *,
    escrow_a: int,
    bridge_b: int,
    wrapped_b: int,
    in_flight: int,
    bridge_debits: int = 0,
    bridge_credits: int = 0,
    bridge_refunds: int = 0,
) -> bool:
    """Evaluate the conventional bridge-balance monitor for `mode` ('lock' or 'burn')."""
    if mode == "lock":
        return lock_bridge_monitor(escrow_a, bridge_b, wrapped_b, in_flight)
    return burn_bridge_monitor(bridge_debits, bridge_credits, bridge_refunds, in_flight, escrow_a, bridge_b)
