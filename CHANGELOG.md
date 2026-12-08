# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/), and the project aims to
adhere to [Semantic Versioning](https://semver.org/).

Add user-facing changes under `## Unreleased` as you make them. On each push to
the default branch, `auto-version.yaml` publishes to npm and promotes the
`## Unreleased` block into a new dated `## [version]` section below it (see
`.github/scripts/version-bump.sh`); when `## Unreleased` is empty, Claude drafts
the prose from the release's commits.

## Unreleased

### Added

- Every pull request now gets an automated read, and no shortfall of the reviewer waits for a person. A diff too large for one read was already split into parts; there is no longer a size above which the reviewer posts a "needs a HUMAN review" thread instead. A diff that needs more than the 256 parts GitHub runs gets larger parts, and a pull request GitHub refuses to diff (more than 300 files) is diffed with git from its merge base and head, as data. When a part fails, a finding cannot be posted, or files go unread, the new `reviewer-defect-issue` input names an issue in your repository that gets one comment saying what fell short; empty, the job summary and a warning say it. The merge gate still holds such a pull request, so code nobody read cannot merge. A later complete read lifts the hold, and so does a written verdict on the hold thread the reviewer opens (see Changed). An author outside your repository may start at most `max-untrusted-read-legs` read parts, 4 by default. A larger diff from such an author gets no read, and the gate holds it, until somebody adds the `review-label` label. **Breaking:** the `max-shardable-lines` input is gone, so a caller that passes it must drop it, and the calling job must now grant `issues: write`, or the run ends in `startup_failure`. A pull request from an author outside your repository whose diff needs more than 4 read parts now waits for the label. An `[opus-review]` commit title now starts a read only for an author GitHub names `OWNER`, `MEMBER` or `COLLABORATOR`; any other author needs the label.

- A pull request typed `fix` or `perf` now gets a property read. The reviewer names the mechanism that produced the wrong answer, searches the whole base checkout for every site that mechanism reaches, and files a gating finding when a sibling site still breaks, a workaround the fix should remove stays, the PR body admits a gap, the base already closes the cause, or the fix covers only the cases it has met. The reviewer also reads the PR's resolved review threads, so a thread that named a gap and was resolved with no fix becomes a finding. Before, the reviewer judged only the diff, so it passed fixes that left the same defect live one file over.

- A caller can now add its own review instructions without replacing the reviewer's prompt. Pass a file in your repository as `extra-instructions`, and the reviewer follows it after its own prompt, with your file winning where the two conflict. A caller that copied the whole prompt into `review-prompt` to add a few rules kept the copy it made, and missed every later change to the reviewer's prompt. A path that names no file stops the read before it spends a credential.

- A review can now carry a system diagram. When a pull request changes how three or more components talk to each other, the reviewer writes a Mermaid flowchart, and the posted review shows it under the summary, where GitHub draws it. It costs no extra model call: the same read that writes the summary writes the diagram. A sharded read posts none, because each shard sees only part of the diff. A consumer that replaces the prompt with its own `review-prompt` gets a diagram only once that prompt asks for the `diagram` field; one that passes `extra-instructions` gets it with no change.

### Changed

- **Breaking:** no workflow in this repository runs on `pull_request_target` now. A `pull_request_target` run holds your secrets in the run that a pull request event starts, so one checkout of the head there gives the head's code your secrets. The reviewer now starts on `workflow_run`, after an unprivileged trigger workflow completes. GitHub reads the reviewer file from your default branch, and the reviewer runs no pull request code. The reviewer trusts nothing from the trigger run: it reads only the head commit, branch and repository that GitHub sets, and it reads the pull request from the API. `review.yaml`, `review-findings-gate.yaml` and `review-skipped-approval.yaml` all refuse any other event except a `workflow_dispatch` that names `pr-number`. A pull request that deletes or renames the trigger gets no review, and the gate holds it. Do these steps to migrate:
  1. Copy the trigger file from the README's "Call it" section to `.github/workflows/pr-review-trigger.yaml`. Keep its `name:`, `PR review trigger`, exactly as it is.
  2. In each caller of these workflows, replace the `pull_request_target` trigger with `workflow_run: { workflows: [PR review trigger], types: [completed] }`. Keep your `workflow_dispatch` and `schedule` triggers.
  3. Remove from each caller every `if:`, `concurrency:` key or `with:` value that reads `github.event.pull_request`. On `workflow_run` that object is empty. Key a caller's concurrency group on `github.event.workflow_run.head_sha` instead.
  4. Add `# zizmor: ignore[dangerous-triggers]` to each caller's `on:` line, because zizmor flags every `workflow_run` trigger.

- The review label and the `[opus-review]` commit title now buy one read per request, from the state of the pull request. The label buys one read each time a person adds it, and a read submitted after the latest add answers it. The `[opus-review]` title buys one read of the head it is on, and a review of that head answers it. A later trigger run on the same head buys nothing more. Before, each label event bought a read.

- The skipped-pull-request approval now checks who pushed the head, not who fired the event. It reads the push from the repository activity log, and a head that a person pushed gets a real read. The approval also posts once per head, so a second trigger run on the same head posts no second approval.

- A fix pull request now also gets a `Root cause:` finding when an open pull request in the evidence changes the same file and its title names the same defect. The finding names the one pull request that should own the fix.
- The root-cause evidence's open-PR section now reads every open pull request, up to 400, with its title, in one GraphQL call per 50. Before, it read only the 30 most recently updated, one REST call each, so in a repository with 190 open pull requests it missed most overlaps.
- The root-cause evidence now reads test files. A PR that fixes the same flaky test a third time gets the two earlier `fix` commits in section (a), and copies of its changed test lines in section (b). Before, the builder skipped `tests/`, `__tests__/`, `test_*`, `*_test.*`, `*.test.*` and `*.spec.*` files as "not a product defect", so the reviewer saw no history for a repeated test fix. Docs, changelog fragments and Markdown files are still skipped.
- The agent or person who drives a pull request may now settle the reviewer's hold thread, the pull request's author included. This is a deliberate owner decision. The thread clears once it is resolved AND has at least one reply after the reviewer's comment, whoever wrote the reply and whoever resolved it. A resolve with no reply still holds, so every cleared hold carries at least one written reply. A resolve GitHub attributes to the reviewer's login still holds. The same rule decides when `approve-if-reviewer-hold-clear.sh` approves: one thread from the latest hold must be resolved and replied to. Before, only a resolver other than the author cleared a hold, so an AI agent that posts under the author's account could never clear one. The hold thread now tells its reader to read what the reviewer missed, reply with a verdict and the evidence, then resolve. The `<!-- needs-human-resolver -->` marker is unchanged, so old hold threads follow the new rule.
- **Breaking:** the accumulated review is now off by default. `max-delta-reviews-per-pr` defaults to `0`, and so does `max_delta_reviews_per_pr` in the severity config. Each accumulated read could post findings whose fixes owed another read, so a pull request never settled. With `0` the merge gate goes green once the first read's findings are resolved, and its description names the commit the reading stopped at. A caller that wants the read back sets `max-delta-reviews-per-pr` and the config key to the same number.
- The reviewer now spends the paid Anthropic API key last, not first. A review tries every Claude Code subscription token before it bills real credits. The paid key moves from `rung_1` to `rung_8`, and rungs 1 to 7 hold the subscription tokens. No single rung is required any more: the review refuses to run only when no rung holds a paid key. A caller that still passes the paid key in `rung_1` keeps working: the reviewer tells a paid key from a subscription token by its prefix, authenticates it the right way, and tries it last. The free same-credential retry now runs only when one credential is configured.

### Fixed

- A review no longer posts an empty verdict when its reviewer sub-agents run in the background. The read's coordinating agent could launch its bug and convention reviewers in the background and end its turn. The CLI then forced the structured answer at once, so the review said it found nothing before most reviewers had reported. Every read now runs with `CLAUDE_CODE_DISABLE_BACKGROUND_TASKS=1`, and a read whose log still shows a background sub-agent counts as a failed attempt, not as a clean review.

- A review no longer fails when the pull request's base branch is deleted while the read job waits for a runner. The read and the merge-delta review now restore `CLAUDE.md` and `.claude/` from the trusted default-branch checkout. Before, they fetched the base branch named in the event, which failed every attempt with `couldn't find remote ref`. A stacked pull request also no longer runs on its base branch's `.claude/` config.

- A review no longer ends with a sentence about the input sanitizer when the sanitizer found nothing. The summary mentions the sanitizer only when it neutralized something in the diff or the metadata.

- A pull request whose checks are green now gets its accumulated review. When a workflow run cancelled an older run of itself, the cancelled run stayed beside the newer one on the commit, and the dispatcher read it as a failing check. The pull request then waited forever for a read nothing would ask for. The dispatcher now reads only the newest run of each check, as GitHub's merge box does. A same-named job in another workflow still counts as its own check.

- A warning found by the accumulated read no longer holds the merge. That read runs once every other check is green, so each of its warnings held a ready pull request for one more round, and a resolved thread fires no event that clears the gate. Its findings now carry a `<!-- read: delta -->` line, and the gate judges them by the new `delta_gating` severity list (`["blocking"]`), so its blocking findings still hold. Warnings from the first read still hold. A config with no `delta_gating` keeps the gate it had.

- The merge-queue leg and the pull-request leg of the review gate now read one accumulated-read budget, so the queue leg no longer fails a pull request its pull-request leg let in. The two legs are separate workflows, and each restated the budget. On the same pull request state, the gate passes at budget 1 and fails at budget 2, so a queue leg holding the higher number failed the merge group of a pull request that entered green, and each time that cost a queue slot and a full merge-group run. Both legs, the hold sweep and the event dispatcher now read `max_delta_reviews_per_pr` from `config/review-severities.json` when `MAX_DELTA_REVIEWS_PER_PR` is unset. A caller that still passes `max-delta-reviews-per-pr` to one leg overrides the key for that leg alone, so it must pass the same number to both. A consumer whose config names no budget keeps the gate it had.

- A pull request whose accumulated review kept crashing is no longer unmergeable forever. The merge gate holds while the live head is past the head a review covered and the accumulated budget still has room. A crashed read posts no review, so it advanced no coverage and spent no budget, and `dispatch-delta-review.sh` stops retrying after two failures by design — so the two together left the pull request blocked with no red check naming why. Reaching that bound now posts a stamped notice instead of skipping in silence, and re-posts the gate verdict the notice releases. The notice keeps the head the last real review covered, so the gate reports that the later pushes were not read rather than claiming it read them. Its stamp marks the read ABANDONED, and all three readers of that stamp treat it as terminal at any budget. The gate stops waiting on it: counted as one spent read, a `max-delta-reviews-per-pr` above 1 would leave the gate waiting for a read nothing will ask for again. The dispatcher stops asking on it, so one abandonment posts one notice rather than one per sweep until the budget runs out. Coverage ignores it, because folded in as the newest review it would move the window the failed runs are counted over and re-arm the bound that posted it. The dispatcher also re-reads coverage immediately before posting, so a read that lands while the decision is being made cancels the notice instead of abandoning a pull request that was just reviewed.

### Security

- Model-authored review text no longer opens an HTML comment: `post-pr-review.mjs` escapes `<!--` in the summary, in each finding's own text, in its path and in its suggestion. The reviewer reads its records back off the body it posts — the coverage stamp, the read markers, the severity marker the merge gate reads — and the model's text lands in the same body, derived from an untrusted diff. A pull request that talked the model into echoing one of those markers forged the record: a `review-coverage` stamp in the summary is captured ahead of the trusted one, so it could spend the accumulated budget or claim a head nobody read. A fenced suggestion is escaped too, because every reader matches the raw body.

### Added

- `check-review-caller-run-name.py`, a pre-commit check refusing a caller of `review.yaml` whose `run-name:` does not end with the pull request number. `dispatch-delta-review.sh` attributes a run to a pull request by that name alone, so a caller without it never reaches the two-failure bound and re-dispatches a dying read for the life of the pull request. Nothing goes red, so the waste is invisible. A caller passing `max-delta-reviews-per-pr: 0` asks for no accumulated read and is exempt.

- A coverage stamp on every review body, naming the head and base the review read, the reviewer commit that read them, whether the read was the first or the accumulated one, and its scope. `lib/pr-reviews.bash` is the only place that writes or parses it. Before this, a review said nothing about which revision it covered, so nobody could tell "findings the author has not resolved" from "pushes nobody read". A review that is never posted stamps nothing, so a failed or skipped read advances no coverage.

- One ACCUMULATED read per pull request, bounded by the new `max-delta-reviews-per-pr` input (default 1) and charged to its own budget, so it never spends a whole-diff read. It covers every push made since the head the last review read. `dispatch-delta-review.sh` asks for it: the pull request must be open and not a draft, a review must already cover an older head, the budget must have room, no unresolved reviewer finding may still hold the merge, and every check on the live head must have concluded successfully. `claude-delta-review-dispatch.yaml` runs it when one of the pull request's check workflows finishes, so the read starts on the event that can make a pull request ready rather than on a timer; the twice-hourly sweep in `claude-reviewer-hold-clear.yaml` runs it too, since a reviewer thread resolved with no push fires no event. The review gate is excluded from that last test, because it is red exactly while the read is owed. A burst of pushes coalesces with no timer, since each push reds the checks again. The read runs through a `workflow_dispatch` of the caller, so the new `pr-number` input carries the pull request a dispatch has no payload for.

- `build-review-context.py`, which gives the model the base tree's OTHER mentions of the identifiers a diff changes. The reviewer read the diff alone, so a change to one caller of a helper looked complete while the sibling caller with the same defect sat unread in the base tree. It runs in the trusted base checkout, emits a capped `context.txt` beside the diff, and judges nothing. Sharded reads share the one file, so it costs no extra model call.

- `review.yaml`, the PR reviewer as a REUSABLE workflow other repositories call by `uses:`. It carries the whole first-pass reviewer — the per-PR read budget, the per-file split for a diff that outgrows one model context, the input sanitizer, and the credential ladder — and runs its own scripts from `.github/reviewer/` at the commit the caller pinned. The `max-reviews-per-pr` input says how many whole-diff reads one pull request may spend, and defaults to 1. Raise it for a second automatic read, or pass 0 for none. The `[opus-review]` head-commit opt-in and the `needs-auto-review` label start a read whatever the count says, and a read either one posts still counts against the budget. This repository's own `claude-review.yaml` is now a caller of it, so a change to the reviewer reviews the pull request that makes it. Configure it through the inputs the README lists; `elide-command`, `post-review-command` and `log-redactor` are how a consumer keeps its own repository-specific pieces.

- `Automated review posted`, a **required** check that makes auto-merge wait for
  the automated reviewer AND for its findings to be handled. The cheap checks
  finish in about ninety seconds while an LLM review takes minutes, so a PR gated
  only on the cheap checks merged before the reviewer read it; and because the
  reviewer posts every review as a `COMMENT`, its findings carried no merge
  consequence at all. `review-gate.yaml` posts the verdict as a commit status on
  each PR head, RED until both halves hold: an undismissed review of the PR
  exists, and none of the reviewer's threads is both unresolved and gating.
  Gating means the thread's root carries a `blocking` or `warning` severity —
  `config/review-severities.json` is the SSOT the reviewer stamps from — so a
  🔵 nit never holds a merge. Two state changes reach the gate through a caller
  rather than an event: the reviewer re-posts the verdict itself
  (`post-review-command`), because a review posted with the workflow
  `GITHUB_TOKEN` starts no workflow run; and the twice-hourly sweep in
  `claude-reviewer-hold-clear.yaml` re-posts it for every open PR, which is what
  clears a PR whose author resolved the findings without pushing. The context name is registered by a never-firing job in
  `review-gate-context.yaml`, because a job sharing the name would report its own
  green check run under the same context and satisfy the gate while the status
  was still red.

- PreToolUse skill gates: opening a PR, writing a test file, or writing a plan is
  denied until the session has invoked `pr-creation`, `writing-tests`, or
  `explore-plan`. The rules already said to invoke them; the gates are what makes
  a session that skimmed past the rule notice. Each covers the CLI route and the
  MCP route, since locking one door only moves the session to the other, and each
  fails OPEN — an unusable session id or an unparsable payload costs the reminder,
  never the tool call.

- `shell-targets`, a decide-gate input that DERIVES a gate's watched paths from
  the shell entry point the job runs, instead of restating them in `paths-regex`
  where the copy drifts silently. `.github/scripts/shell-run-closure.py` walks
  every in-repo file the entry point can reach, following the paths it EXECUTES
  as well as those it sources, and reaching a target written as
  `"$root/path/to/x.sh"` through the token's path suffix. It over-approximates
  on purpose, so it combines with `paths-regex` rather than replacing it.
- Three skills ported from the downstream `agent-glovebox` tree: `git-workflow`
  (commit/push mechanics, who owns a merge conflict, auditing a bot's merge
  delta), `babysit-prs` (watch sets, mergeability and merge-queue state,
  re-arming auto-merge, which wake-ups deserve a reply), and `defect-to-guard`
  (turning a defect class into a guard PROPOSAL, and the arithmetic it must
  show). `CLAUDE.md` now points at them instead of carrying their rules inline.
- `.claude/rules/code-style.md`, which loads with any source file and carries the
  cross-language rules that used to sit in `CLAUDE.md` — plus asking the tool
  that owns a format, deleting a reimplementation once its replacement lands,
  "a change that makes a defect rarer is not a fix", the comment-block cap, and
  the no-drift-guard rule.
- A `Writing` section in `CLAUDE.md` governing every word a session produces, and
  an `End-of-session handoff` section covering what a session could not fix.
- The `decide` reusable workflow diffs the change range itself instead of calling
  `dorny/paths-filter`, and gains the inputs that go with it: `paths-regex`,
  `paths-regex-file` (an SSOT a local git hook can source too), `pytest-targets`
  (watched paths derived from a test's own import lines), `trigger-keyword`,
  `keyword-scope`, `skip-on-draft`, `ignore-comment-only-changes`,
  `shell-targets`, and `memoize-anchor-jobs`. It now gates `push`
  and `merge_group` events on their own ranges, re-anchors a stale webhook base
  to the live base tip so a merge commit stops over-triggering every gate, and
  fails loud on a gate configured with no trigger at all.
- A memo shadow on the decide job: `decide-memo-base.py` names the newest commit
  on the branch whose work job actually PASSED, and the gate logs what it would
  decide diffing from there. Logged only — nothing acts on it yet.

### Changed

- The review-findings gate now answers the coverage question. While the live head is past the head a review covered and an accumulated read is still affordable, the gate stays red and names what it waits for. Once that budget is spent, the gate goes green with a description naming the head it was last read at, so it never makes a silent claim of complete coverage.

### Fixed

- The automated reviewer's hold no longer clears when the pull request's own author resolved every one of the reviewer's conversations. GitHub lets an author resolve conversations on their own pull request, so `approve-if-reviewer-hold-clear.sh` could post its clearing approval, or dismiss the reviewer's `CHANGES_REQUESTED`, for an author who changed no code. It now reads each thread's `resolvedBy` login and requires one resolution from a login other than the author's, on a thread the reviewer's LATEST hold opened. Scoping to that hold is what stops one non-author resolution in an early review cycle from clearing every later hold on the same pull request.

- Template-sync no longer introduces `auto-version.yaml` into a repo that does
  not already have it (new `OPT_IN_PATHS` mechanism). A consumer with its own
  release workflow used to end up with two publishers on the default branch;
  their concurrency groups differ, so both computed the same semver bump and the
  loser died on an `npm error code E404 … PUT` that named no duplicate. Adopting
  the workflow is copying the file in once; opting out is deleting it.
- `version-bump.sh` recognizes losing that race instead of failing on it: it
  skips when the version's tag is already on the remote, and classifies a
  publish `E404` by re-probing the registry rather than by reading the message.
  A 404 on a version that is genuinely absent still fails loud.
- The release checkout accepts an optional `RELEASE_BYPASS_TOKEN` (an own-owner
  PAT registered as a ruleset bypass actor) and falls back to `GITHUB_TOKEN`, so
  a protected default branch no longer rejects the release commit and tag with
  GH013 and strands every release.

### Changed

- The template's own JavaScript is linted (`eslint.config.mjs`, wired into
  pre-commit) under the rule set a consumer running `eslint .` over its whole
  tree would apply. Template-owned files previously contributed dozens of errors
  to consumers' lint, blocking publishing where a release gates on it.

### Added

- `check-pipefail-sigpipe.py` pre-commit lint: under `set -o pipefail`, a pipe
  consumer that stops reading mid-stream (`head -N`, `grep -q/-l/-m`, `sed '5q'`)
  SIGPIPEs its still-writing producer, so the pipeline exits 141 and `set -e`
  aborts — on exactly the large inputs the cap exists for, and only on a slow
  enough machine to be invisible in local testing. Detection is a real bash AST
  (`tree-sitter-bash`), fires only in scripts that enable `pipefail`, and a
  provably-bounded producer opts out with `# sigpipe-ok: <reason>`.
- `drop-superseded-ci-events.mjs` UserPromptSubmit hook: when a subscribed PR
  delivers a red CI-failure webhook whose HeadSHA no longer heads any remote
  branch (a newer push already superseded that run), the turn is ended before
  the model runs instead of burning a full-context turn to conclude "ignore it".
  Fails open on any uncertainty (control-plane package unavailable during a cold
  start, unparsable payload, git unavailable, or the SHA still being a live head).
- Hooks now cross the agent boundary through the `agent-control-plane-core`
  package (added as a runtime dependency, provisioned by `session-setup.sh`'s
  existing `pnpm install`) via the new `.claude/hooks/lib-control-plane.mjs` and
  `lib-hook-io.mjs` helpers, so the Claude hook wire-format has one source of
  truth instead of being hand-rolled per hook.
