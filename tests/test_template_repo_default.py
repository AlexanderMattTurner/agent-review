"""Every workflow that reaches the template repo must name the same fallback owner.

A wrong fallback in `TEMPLATE_REPO` fails silently: the sync or phone-home stops
doing its job with no error. GitHub Actions shares no environment across workflow
files, so each must carry the literal.
"""

import re

import pytest

from tests._helpers import REPO_ROOT

WORKFLOWS = REPO_ROOT / ".github" / "workflows"

# The account that hosts this template; `vars.TEMPLATE_SYNC_ORG` overrides it.
EXPECTED_OWNER = "AlexanderMattTurner"

DECLARATION = re.compile(
    r"TEMPLATE_REPO:\s*\"\$\{\{\s*vars\.TEMPLATE_SYNC_ORG\s*\|\|\s*"
    r"'(?P<owner>[^']+)'\s*\}\}/(?P<repo>[^\"]+)\""
)


def _declarations() -> list[tuple[str, str, str]]:
    """(workflow name, owner, repo) for every TEMPLATE_REPO declaration."""
    found = []
    for path in sorted(WORKFLOWS.glob("*.yaml")):
        for match in DECLARATION.finditer(path.read_text(encoding="utf-8")):
            found.append((path.name, match["owner"], match["repo"]))
    return found


def test_the_declarations_are_still_here():
    # An empty list would make the parametrized test below pass by never running.
    names = {name for name, _, _ in _declarations()}
    assert {"phone-home.yaml"} <= names, (
        f"TEMPLATE_REPO declarations found in {names or 'no workflow'}"
    )


@pytest.mark.parametrize("workflow,owner,repo", _declarations())
def test_every_declaration_names_the_hosting_owner(workflow, owner, repo):
    assert owner == EXPECTED_OWNER, (
        f"{workflow} falls back to '{owner}', which does not host this template"
    )
    assert repo == "claude-automation-template"
