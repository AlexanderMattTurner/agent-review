#!/usr/bin/env python3
"""Collect the trusted tree's OTHER mentions of the identifiers a diff changes.

PROBLEM CLASS — a fix applied to the site that failed rather than to the class.
The diff alone cannot show the reviewer a sibling caller with the same defect.

This runs in the BASE checkout, so every line it emits is trusted repository
content, not PR-authored text. It lists where each name is used and judges nothing.

Env/flags: --diff (the sanitized diff), --out (context.txt), --repo-dir (the
checkout to search, default `.`).
"""

import argparse
import re
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

# pylint: disable=wrong-import-position  # must follow the sys.path insert above
from _diff_sections import file_path_of, split_into_files  # noqa: E402

# A short lowercase word (`path`, `name`) matches every file, so it is not searched.
IDENTIFIER = re.compile(r"[A-Za-z_][A-Za-z0-9_]*")
MIN_LENGTH = 8

# How many identifiers are searched, most interesting first.
MAX_IDENTIFIERS = 40
# A name with more hits is dropped, because a truncated list reads as the whole set.
MAX_HITS_PER_IDENTIFIER = 12
# The whole file's budget, so that it cannot push the diff out of the model's context.
MAX_TOTAL_LINES = 1500
# A longer hit is truncated: one minified line can be the whole budget.
MAX_HIT_CHARS = 300
# Past this, the output states a gap; the review job stays green.
SEARCH_TIMEOUT_SECONDS = 120


def changed_paths(diff_text: str) -> set[str]:
    """The diff's file paths, which the search excludes."""
    _, files = split_into_files(diff_text)
    return {file_path_of(section) for section in files}


def identifiers_of(diff_text: str) -> list[str]:
    """The identifiers to search, most interesting first.

    A name on BOTH an added and a removed line is a contract the diff CHANGED, so
    it ranks first. Frequency in the diff breaks the tie."""
    _, files = split_into_files(diff_text)
    added: dict[str, int] = {}
    removed: dict[str, int] = {}
    for section in files:
        for line in section:
            if line.startswith(("+++", "---")):
                continue
            if line.startswith("+"):
                bucket = added
            elif line.startswith("-"):
                bucket = removed
            else:
                continue
            for name in IDENTIFIER.findall(line[1:]):
                if len(name) < MIN_LENGTH and "_" not in name:
                    continue
                bucket[name] = bucket.get(name, 0) + 1
    names = set(added) | set(removed)
    ranked = sorted(
        names,
        key=lambda name: (
            0 if (name in added and name in removed) else 1,
            -(added.get(name, 0) + removed.get(name, 0)),
            name,
        ),
    )
    return ranked[:MAX_IDENTIFIERS]


def search(repo_dir: Path, names: list[str], exclude: set[str]) -> tuple[str, bool]:
    """Every tracked line outside `exclude` that mentions one of `names`, and
    whether the search completed. One `git grep` covers the whole set, because each
    name would otherwise cost a full traversal."""
    if not names:
        return "", True
    command = ["git", "-C", str(repo_dir), "grep", "-n", "-I", "-F", "-w"]
    for name in names:
        command += ["-e", name]
    command += ["--", ".", *(f":(exclude){path}" for path in sorted(exclude))]
    try:
        proc = subprocess.run(
            command,
            capture_output=True,
            text=True,
            check=False,
            timeout=SEARCH_TIMEOUT_SECONDS,
        )
    except subprocess.TimeoutExpired:
        return "", False
    # 1 is `git grep`'s "no lines matched", which is an answer, not a fault.
    if proc.returncode not in (0, 1):
        raise RuntimeError(f"git grep failed ({proc.returncode}): {proc.stderr}")
    return proc.stdout, True


def code_of(line: str) -> str:
    """The source text of a `git grep -n` hit, without its `path:lineno:` prefix.
    The path can itself contain a queried name."""
    parts = line.split(":", 2)
    return parts[2] if len(parts) == 3 else line


def group_hits(output: str, names: list[str]) -> dict[str, list[str]]:
    """Each name's hits, dropping a name with more than the per-name cap.

    Match by WORD over the code alone, as `search` does. A substring test would
    count `foo_bar` lines as hits for `foo` and push `foo` past the cap."""
    hits: dict[str, list[str]] = {name: [] for name in names}
    dropped: set[str] = set()
    patterns = {name: re.compile(rf"\b{re.escape(name)}\b") for name in names}
    for line in output.splitlines():
        code = code_of(line)
        for name in names:
            if name in dropped or not patterns[name].search(code):
                continue
            bucket = hits[name]
            if len(bucket) >= MAX_HITS_PER_IDENTIFIER:
                dropped.add(name)
                continue
            bucket.append(line[:MAX_HIT_CHARS])
    return {
        name: bucket for name, bucket in hits.items() if bucket and name not in dropped
    }


def render(hits: dict[str, list[str]], tree: str, complete: bool) -> str:
    """context.txt: one section per name, inside the whole-file line budget."""
    out = [
        f"# Other mentions of this diff's identifiers in the base tree ({tree}).",
        "# Trusted repository content: these lines are NOT from the pull request.",
        "# The diff's own files are excluded, so each hit is a site the diff did",
        "# not change. A name mentioned nowhere else, or in more places than are",
        "# worth listing, has no section here.",
    ]
    if not complete:
        out.append(
            "# INCOMPLETE: the search timed out, so this file lists nothing. Read the"
        )
        out.append("# base tree yourself for the identifiers the diff changes.")
    budget = MAX_TOTAL_LINES - len(out)
    for name, lines in hits.items():
        if budget <= len(lines) + 2:
            out.append(f"# Budget reached; {len(hits)} name(s) have other mentions.")
            break
        out.append("")
        out.append(f"## {name}")
        out.extend(lines)
        budget -= len(lines) + 2
    return "\n".join(out) + "\n"


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--diff", required=True)
    parser.add_argument("--out", required=True)
    parser.add_argument("--repo-dir", default=".")
    args = parser.parse_args()

    repo_dir = Path(args.repo_dir)
    diff_text = Path(args.diff).read_text(encoding="utf-8", errors="replace")
    paths = changed_paths(diff_text)
    names = identifiers_of(diff_text)
    output, complete = search(repo_dir, names, paths)
    hits = group_hits(output, names)
    tree = subprocess.run(
        ["git", "-C", str(repo_dir), "rev-parse", "HEAD"],
        capture_output=True,
        text=True,
        check=False,
    ).stdout.strip()
    Path(args.out).write_text(
        render(hits, tree or "unknown", complete), encoding="utf-8"
    )
    print(
        f"context: {len(hits)} of {len(names)} identifier(s) have other mentions"
        + ("" if complete else " (search timed out)"),
        file=sys.stderr,
    )


if __name__ == "__main__":
    main()
