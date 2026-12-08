"""Realistic network, block-interval, clock-skew, and finality models (Section VIII-C, VIII-E, IX).

Replaces instant zero-interval assumptions with:
  - Non-zero chain block intervals (e.g. 12s L1 PoS, 2s L2 rollup)
  - Bounded/lognormal network propagation latency
  - Inter-chain clock skew (D4)
  - Probabilistic k-confirmation finality vs. Casper-FFG epoch-checkpoint finality [49]
"""
from __future__ import annotations

import math
import random
from dataclasses import dataclass


@dataclass(frozen=True)
class ChainProfile:
    name: str
    block_time_s: int = 12
    finality_model: str = "k_conf"  # "k_conf" | "casper_ffg"
    k_conf: int = 3
    epoch_blocks: int = 32          # Casper-FFG epoch length (finalized after 2 epochs = 2*epoch_blocks)
    adversarial_q: float = 0.1      # Nakamoto adversarial stake/hash share for probabilistic reorg hazard
    base_skew_s: int = 0            # clock offset relative to reference time (D4)

    def is_final(self, tx_block: int, head_block: int) -> bool:
        if head_block < tx_block:
            return False
        if self.finality_model == "casper_ffg":
            tx_epoch = tx_block // self.epoch_blocks
            head_epoch = head_block // self.epoch_blocks
            # Casper FFG justifies at epoch boundary e+1 and finalizes at e+2.
            return (head_epoch - tx_epoch) >= 2
        return (head_block - tx_block) >= self.k_conf

    def blocks_to_finality(self, tx_block: int, head_block: int) -> int:
        if self.is_final(tx_block, head_block):
            return 0
        if self.finality_model == "casper_ffg":
            target_block = ((tx_block // self.epoch_blocks) + 2) * self.epoch_blocks
            return max(0, target_block - head_block)
        return max(0, (tx_block + self.k_conf) - head_block)

    def prob_reorg_exceeds(self, depth: int) -> float:
        """Upper-bound Nakamoto reorg probability P(reorg > depth) ~= (q / (1 - q))^(depth + 1) for q < 0.5."""
        if self.finality_model == "casper_ffg":
            # Economic finality under Casper FFG holds deterministically unless >= 1/3 validator equivocation.
            return 0.0 if depth >= 2 * self.epoch_blocks else (self.adversarial_q / (1.0 - self.adversarial_q)) ** (depth + 1)
        if self.adversarial_q <= 0.0:
            return 0.0
        ratio = self.adversarial_q / (1.0 - self.adversarial_q)
        return min(1.0, ratio ** (depth + 1))


def sample_propagation_delay_s(rng: random.Random, median_s: float = 2.0, sigma: float = 0.75) -> int:
    """Sample positive integer propagation delay (seconds) from a lognormal network latency model."""
    val = rng.lognormvariate(math.log(max(0.1, median_s)), sigma)
    return max(1, int(round(val)))


def sample_probabilistic_reorg_depth(rng: random.Random, q: float, max_depth: int = 8) -> int:
    """Sample a fork depth from a geometric reorg-hazard distribution parameterized by `q`."""
    if q <= 0.0 or rng.random() >= q:
        return 0
    d = 1
    while d < max_depth and rng.random() < q:
        d += 1
    return d
