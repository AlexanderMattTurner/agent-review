"""The credential ladder's retry policy, as one function over recorded rung outcomes.

PROBLEM CLASS — a retry policy written as N copies of a workflow step.

Standard library only: the review jobs run this on the system python3.
"""

from dataclasses import dataclass


@dataclass(frozen=True)
class RungOutcome:
    """What a rung that RAN reported. `errored` includes a missing log and a run
    that answered nothing. The other two are true only when PROVEN."""

    errored: bool
    zero_cost: bool
    wall_clock_only: bool = False


def advances(index: int, outcome: RungOutcome, next_configured: bool) -> bool:
    """True when the ladder runs the rung after `index` (0-based).

    Only the second attempt may reuse the same credential, and only when the first
    billed nothing. A wall-clock failure never advances: a fresh credential meets
    the same wall."""
    if not outcome.errored:
        return False
    if outcome.wall_clock_only:
        return False
    if index == 0:
        return next_configured or outcome.zero_cost
    return next_configured
