"""The credential ladder's rungs, as one ordered table.

PROBLEM CLASS — an ordered SET that GitHub Actions cannot express: a workflow
cannot loop `uses:` steps or index `secrets.*` by a computed name.

Standard library only: the review jobs run this on the system python3.
"""

import json
from dataclasses import dataclass
from pathlib import Path

_NAMES = json.loads(
    (Path(__file__).resolve().parent / "lib" / "shared-names.json").read_text(
        encoding="utf-8"
    )
)

# The wait before each attempt after the first. Without waits the whole ladder runs
# inside one provider outage of a few seconds.
BACKOFF_SECONDS = (10, 20, 30, 45, 60, 90, 90)

# The free same-credential retry is not a rung.
FREE_RETRY_BACKOFF_SECONDS = 10


@dataclass(frozen=True)
class RungSpec:
    """One credential slot: its 1-based number and the secret it reads."""

    index: int
    env_var: str


def rungs() -> tuple[RungSpec, ...]:
    """The ladder's slots, in slot order. INVARIANT — a table with more rungs than
    waits is refused."""
    order = _NAMES["oauth_ladder_vars"]
    if len(order) > len(BACKOFF_SECONDS) + 1:
        raise ValueError(
            f"{len(order)} rungs but only {len(BACKOFF_SECONDS)} waits in "
            "BACKOFF_SECONDS. Extend the schedule in lib_credential_ladder.py "
            "before adding the rung."
        )
    return tuple(
        RungSpec(index=index, env_var=env_var)
        for index, env_var in enumerate(order, start=1)
    )
