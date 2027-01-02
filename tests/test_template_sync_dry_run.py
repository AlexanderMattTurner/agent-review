"""template-sync's `dry-run` input must be compared as a boolean.

GitHub casts across types to a number, so `true == 'true'` compares 1 with NaN and
never matches. A "dry run" would then silently open a real pull request.
"""

import yaml

from tests._helpers import REPO_ROOT

WORKFLOW = REPO_ROOT / ".github" / "workflows" / "template-sync.yaml"
INPUT_NAME = "dry-run"

# YAML 1.1 reads the unquoted key `on` as the boolean True.
ON_KEY = True


def _workflow() -> dict:
    return yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))


def test_the_input_is_declared_boolean():
    spec = _workflow()[ON_KEY]["workflow_dispatch"]["inputs"][INPUT_NAME]
    assert spec["type"] == "boolean"


def test_the_default_is_a_boolean_not_a_string():
    # A quoted "false" is truthy wherever a caller forwards it verbatim.
    spec = _workflow()[ON_KEY]["workflow_dispatch"]["inputs"][INPUT_NAME]
    assert spec["default"] is False, f"default is {spec['default']!r}, not a boolean"


def test_the_caller_forwards_a_boolean():
    # A scheduled run carries no inputs, so a bare `inputs.dry-run` forwards null.
    forwarded = _workflow()["jobs"]["sync"]["with"][INPUT_NAME]
    assert forwarded == "${{ inputs.dry-run == true }}"
