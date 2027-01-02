#!/usr/bin/env python3
"""Gate on a claude-code-action execution log.

A green claude-code-action step is not proof Claude ran.

Every caller runs this as `/usr/bin/python3`: claude-code-action prepends
`/usr/bin` to the runner's PATH, so a bare `python3` depends on step order.

Environment:
  CONTEXT        label for the messages (default "Claude run")
  EXECUTION_FILE path to the claude-code-action execution log (required)
  GITHUB_OUTPUT  optional; when set, `permission_denials=<n>`,
                 `permission_denied_tools=<json array|null>`,
                 `permission_denials_by_file=<json object|null>`,
                 and `execution_reached_model=<true|false>` are appended

execution_reached_model is `false` ONLY where the log PROVES no inference was
billed. The consumer reads `false` as a grant to retry, and a wrong retry
spends a second paid run.
"""

import contextlib
import json
import os
import subprocess
import sys
from decimal import Decimal
from pathlib import Path
from typing import Any, NoReturn

# One decoded object of the execution log. Its keys differ by CLI version and by
# failure mode, so it is not a fixed record.
JsonObject = dict[str, Any]

# A cost is a Decimal, because a float would print the log's `0.10` as `0.1`.
_NUMBER = (int, Decimal)


def raw(value) -> str:
    """The text a raw JSON render prints for `value`: a string bare, everything
    else as JSON."""
    if isinstance(value, str):
        return value
    if isinstance(value, _NUMBER) and not isinstance(value, bool):
        return str(value)
    return json.dumps(value, separators=(",", ":"))


def alt(value: Any, default: Any) -> Any:
    """`value` unless it is absent or false, in which case `default`."""
    return default if value is None or value is False else value


def is_zero(value: Any) -> bool:
    """Whether a JSON value equals the number 0. `false` does not: reading it as a
    zero cost would report a billed run as unbilled."""
    return not isinstance(value, bool) and value == 0


def compact(value) -> str:
    return json.dumps(value, separators=(",", ":"))


def emit(name: str, value: str) -> None:
    """Append one `name=value` line to `$GITHUB_OUTPUT`, when a caller set it."""
    output = os.environ.get("GITHUB_OUTPUT") or ""
    if not output:
        return
    with open(output, "a", encoding="utf-8") as handle:
        handle.write(f"{name}={value}\n")


def publish(reached: str) -> None:
    emit("execution_reached_model", reached)


def bill(execution_file: str) -> None:
    """Add this attempt's spend to the run's Claude-usage ledger, best effort.

    A subprocess keeps this file free of repo-specific imports. It never raises:
    its bookkeeping must not fail a run whose Claude work succeeded."""
    recorder = Path(__file__).resolve().parent.parent / "record-claude-usage.py"
    # No RUNNER_TEMP means a local invocation or a test, which has no run to bill.
    if not os.environ.get("RUNNER_TEMP") or not recorder.is_file():
        return
    # `check=False` covers only a non-zero exit, not a hang or a failed spawn.
    with contextlib.suppress(OSError, subprocess.SubprocessError):
        subprocess.run(
            [sys.executable, str(recorder), execution_file], check=False, timeout=60
        )


def fail(message: str) -> NoReturn:
    """Report a red verdict on stderr, which callers read, and stop."""
    print(message, file=sys.stderr)
    sys.exit(1)


def load_result(path: Path, context: str) -> Any:
    """The run's outcome: the log itself when it is one result object, or the LAST
    result event when it is an array of events."""
    try:
        document = json.loads(path.read_text(encoding="utf-8"), parse_float=Decimal)
    except (OSError, ValueError):
        publish("true")
        fail(
            f"::error::{context} execution log is not parseable JSON — the action "
            "wrote a corrupt log; inspect it manually."
        )
    if not isinstance(document, list):
        return document
    events = [
        event
        for event in document
        if isinstance(event, dict) and event.get("type") == "result"
    ]
    return events[-1] if events else None


def report_api_refusal(result: JsonObject, context: str, api_status: str) -> NoReturn:
    """Report an is_error result whose log NAMES the API status, and stop.

    Only this field separates a spent usage allowance from a bad credential: both
    produce a zero cost."""
    # Only a stated zero cost proves that the model was never reached.
    reached = "false" if is_zero(result.get("total_cost_usd")) else "true"
    publish(reached)
    # Provider text comes from a run over untrusted PR-head content. Flattening the
    # newlines stops the runner from EXECUTING an embedded `::stop-commands::` line.
    message = alt(alt(result.get("error_text"), result.get("result")), None)
    # The render ends in a newline, which flattens to the trailing space. An EMPTY
    # text keeps that space; only an ABSENT one reads as no message.
    if message is None:
        error_text = "no message"
    else:
        error_text = (raw(message).replace("\n", " ").replace("\r", " ") + " ")[:2048]
    if api_status == "429":
        fail(
            f"::error::{context} was refused with HTTP 429 before any inference: "
            f"{error_text}. The credential is over its allowance, so a retry on the "
            "SAME credential cannot succeed until that window resets — only a "
            "different credential or a later run can. Nothing about the config or "
            "the merge state is implicated."
        )
    fail(
        f"::error::{context} was refused with HTTP {api_status}: {error_text}. The "
        "API declined the call, so the failure is on the API side rather than in "
        "this repo's config — read the status above before changing anything here."
    )


def classify_error(result: JsonObject, context: str) -> None:
    """Report an is_error result and stop."""
    if "timed_out_after_seconds" in result:
        # A run killed at its wall clock may have billed.
        publish("true")
        fail(
            f"::error::{context} hit its wall clock after "
            f"{raw(result['timed_out_after_seconds'])}s and was killed before it "
            "reported. No credential is implicated: raise the timeout or shrink the "
            "read, and expect a retry on any credential to hit the same wall."
        )
    api_status = raw(alt(result.get("api_error_status"), ""))
    if api_status:
        report_api_refusal(result, context, api_status)
    if "total_cost_usd" not in result:
        publish("true")
        fail(
            f"::error::{context} ended in error and its result carries no "
            "total_cost_usd field — cannot distinguish a credential failure from a "
            "run failure; read the execution log."
        )
    cost_value = result["total_cost_usd"]
    if is_zero(cost_value):
        # A zero cost proves only that the model was never invoked. The message lists
        # the candidates, because a wrong cause sends the reader to rotate a token
        # that works.
        publish("false")
        fail(
            f"::error::{context} errored with ZERO billed inference — the model was "
            "never reached. That proves no inference was billed; it does NOT prove "
            "which side failed. Candidates: (1) the action errored BEFORE it invoked "
            "Claude — read the claude-code-action step's own log for a "
            "'fatal:'/'Action failed' line, the common one being its fetch of the "
            "PR's base branch BY NAME, which 404s once that branch is deleted (a "
            "stacked PR whose parent merged); (2) credentials — "
            "CLAUDE_CODE_OAUTH_TOKEN is missing/expired or not a Claude Code OAuth "
            "token (sk-ant-oat01- prefix), or the requested model is not accessible "
            "to it; (3) an API-side outage that refused the first call before "
            "billing it — that recovers on its own, so retry before rotating "
            "anything."
        )
    cost = raw(cost_value)
    turns = raw(alt(result.get("num_turns"), 0))
    publish("true")
    # Under a cent across at most one turn, the log cannot say WHICH failure this was. A cent
    # buys about 10k Haiku input tokens, far past what a rejection can bill. The number test
    # keeps a null cost out.
    numeric = isinstance(cost_value, _NUMBER) and not isinstance(cost_value, bool)
    if (
        numeric
        and cost_value < Decimal("0.01")
        and alt(result.get("num_turns"), 0) <= 1
    ):
        fail(
            f"::error::{context} billed only ${cost} across {turns} turn(s) — the "
            "model was reached but returned no substantive output. Two causes "
            "produce that shape and this log cannot separate them: a provider "
            "rate/usage-limit rejection (429/529), which bills only its rejected "
            "attempts, or a real failure inside one cheap turn (a denied tool, a bad "
            "argument) on a caller whose prompt is small. Check the credential this "
            "attempt used: where the caller runs the credential ladder "
            "(claude-code-with-fallback) this log is its LAST attempt, reached only "
            "after every earlier tier errored, so read the per-tier attempt steps in "
            "this job's log for what each credential did; where the caller invokes "
            "claude-code-action directly this was the only attempt, so check that "
            "job's own key and its limits. Then read the run's own turn for a denial "
            "or an argument error."
        )
    fail(
        f"::error::{context} ran the model (cost ${cost}, {turns} turn(s)) and still "
        "ended in error — a genuine run failure, NOT a credential problem; read the "
        "execution log for the cause."
    )


def denial_count(result: JsonObject) -> Any:
    """How many permission denials the run recorded. The raw CLI reports no count,
    only the denials themselves."""
    return alt(
        result.get("permission_denials_count"),
        len(alt(result.get("permission_denials"), [])),
    )


def denied_tools(result: JsonObject) -> list[Any] | None:
    """The tool names behind those denials, or None when the log carries only a count.
    They show whether the run lost its WRITE path or only a probe."""
    if "permission_denied_tools" in result:
        return result["permission_denied_tools"]
    if "permission_denials" in result:
        return [
            alt(denial.get("tool_name"), "unnamed")
            for denial in result["permission_denials"]
        ]
    if alt(result.get("permission_denials_count"), 0) == 0:
        return []
    return None


def denials_by_file(result: JsonObject) -> dict[str, list[Any]] | None:
    """Which FILE's shard each denial belongs to, or None when the log cannot say.

    `denied_tools` is a set over the whole run, so it cannot name the denied shard.
    One shard without its own tool names makes the whole map None, because a
    partial map would read downstream as a complete one."""
    shards = result.get("shards")
    if not isinstance(shards, list) or not shards:
        return None
    # `.get`, not a subscript: a KeyError here would leave only two of
    # report_success's three outputs published.
    if not all(
        isinstance(shard, dict)
        and isinstance(shard.get("file"), str)
        and isinstance(shard.get("permission_denied_tools"), list)
        for shard in shards
    ):
        return None
    return {
        shard["file"]: shard["permission_denied_tools"]
        for shard in shards
        if shard["permission_denied_tools"]
    }


def report_success(result: JsonObject, context: str) -> None:
    """Publish the denial facts and warn when the run hit any."""
    publish("true")
    count = denial_count(result)
    tools = denied_tools(result)
    emit("permission_denials", raw(count))
    emit("permission_denied_tools", compact(tools))
    emit("permission_denials_by_file", compact(denials_by_file(result)))
    if isinstance(count, _NUMBER) and not isinstance(count, bool) and count > 0:
        names = (
            "unnamed tool(s)"
            if tools is None
            else ", ".join(sorted(set(map(raw, tools))))
        )
        print(
            f"::warning::{context} hit {raw(count)} permission denial(s) on {names} — "
            "an edit tool among them means edits were blocked; anything else left the "
            "run free to edit.",
            file=sys.stderr,
        )


def main() -> None:
    context = os.environ.get("CONTEXT") or "Claude run"
    execution_file = os.environ.get("EXECUTION_FILE") or ""
    if (
        not execution_file
        or not os.path.exists(execution_file)
        or os.path.getsize(execution_file) == 0
    ):
        # No log means the action stopped BEFORE invoking Claude. The actor gate leads
        # the list, because no reader would guess it from a missing log.
        publish("false")
        fail(
            f"::error::{context} produced no execution log — the action gave up "
            "before invoking Claude, so read the claude-code-action step's own log "
            "for the reason. Candidates: (1) the ACTOR gate refused the run — the "
            "TRIGGERING actor (whoever pushed or dispatched, which is a bot on a "
            "session-pushed head even when a human authored the PR) needs to be in "
            "allowed_bots, and an actor without write access needs "
            "allowed_non_write_users (credential-independent: no token retry can "
            "change it); (2) invalid action inputs/config; (3) credential plumbing "
            "(a missing/empty CLAUDE_CODE_OAUTH_TOKEN)."
        )

    # Before the verdict, because every arm below can end the process, and a run that
    # errored can still have spent.
    bill(execution_file)

    result = load_result(Path(execution_file), context)
    if result is None:
        publish("true")
        fail(
            f"::error::{context} execution log carries no result event — the run "
            "crashed before reporting an outcome."
        )

    if raw(alt(result.get("is_error"), False)) == "true":
        classify_error(result, context)
    report_success(result, context)


if __name__ == "__main__":
    main()
