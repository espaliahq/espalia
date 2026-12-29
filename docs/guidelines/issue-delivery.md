# Delivering One Issue, End to End

> Read this when: opening or updating any PR, and before handing a single
> GitHub issue to an agent (or picking one up yourself) to be taken from "open"
> to "PR green and reviewed" without supervision. It is the delivery contract —
> the process rules that sit around whatever the issue actually asks for.

The rules below are the ones that, when skipped, produce work that has to be
redone: an issue nobody knew was being worked, a branch off the wrong base, a
PR that looks reviewed and isn't. Everything else — how to write a controller,
a view, a test — lives in the layer guidelines that
[AGENTS.md](../../AGENTS.md) points at. Read those for every layer the issue
touches **before** writing code; do not rely on defaults.

## Ground rules

1. **Claim the issue before touching anything.** `gh issue edit <n> --add-label
   in-progress` and a comment saying which branch you're on. Nothing in this
   repo manages labels declaratively, so `in-progress` may have been deleted
   since you last used it — if the edit fails with "not found", recreate it
   (`gh label create in-progress --color FBCA04 --description "Being actively
   worked on (agent or human)"`) and retry. Comment the PR link on the issue
   once the PR exists, so the issue is a complete record on its own.
2. **Branch from the stated base, not habitually from `main`.** If the work
   stacks on an unmerged branch, branch from that and open the PR with
   `--base <that branch>`; say in the PR body which PRs it stacks on. As each
   lands, retarget with `gh pr edit <n> --base <next>`. Before opening the PR,
   check `git log <base>..HEAD` shows only your commits — a stack that has
   absorbed someone else's work is very hard to unpick later.
3. **Don't make the routine calls into questions.** The delegator is not
   watching. Decide, do it, and state the assumption in the PR body.
4. **Stay inside the issue's scope.** Neighbouring problems usually have their
   own issues; one of the same class may belong in your PR (see
   [Grouping related issues into one PR](#grouping-related-issues-into-one-pr)
   and [Folding follow-ups into the PR in flight](#folding-follow-ups-into-the-pr-in-flight)). If you must touch shared code, keep the change minimal and say
   so in the PR. Drift you find but don't fix waits as
   [Folding follow-ups](#folding-follow-ups-into-the-pr-in-flight) says, which
   keeps a security fault out of public view.
5. **Commit each discrete change the moment it is complete and verified** —
   stacked commits, one PR, conventional messages that say what value was
   created. This is the repo-wide rule in
   [AGENTS.md](../../AGENTS.md#behaviours-and-practices); it matters more when
   nobody is reviewing the working tree as you go.
6. **Every behaviour change gets a test.** A system test (both viewports for
   anything responsive), and for a new controller action a controller test
   including the denied-access path. Follow
   [testing.md](testing.md) — especially the JS-dispatch helpers; the
   `SystemTests/FlakeProneClick` cop fails CI on the worst patterns.
7. **A front-end change needs the Chrome MCP visual pass too**, and it is not
   discharged by the test suite. Delegate the driving to the `chrome-driver`
   agent, then read the screenshots and judge them yourself — see
   [chrome-mcp.md](chrome-mcp.md) for the URL, credentials, viewports and
   gotchas. One browser driver at a time.
8. **Refresh the README screenshots your change makes stale**, before the
   gates below so the new images and any test fix go through them. If the
   PR adds functionality to a screen the [README](../../README.md) shows, or
   changes what a reader sees there — a panel, column, control, label or
   layout — run `README_SCREENSHOTS=1 bin/rails test
   test/system/marketing_flows_system_test.rb` (with `pngquant` installed)
   and commit the images of the screens you changed. The test rewrites all
   of them, so `git restore` the rest: their diff is run-to-run churn. When
   the test can no longer frame a screen, fix its `capture_*` step. Details:
   [docs/screenshots/README.md](../screenshots/README.md).
9. **`bin/rails development:precommit` must be fully green before the PR.** Run
   it directly, never piped, as a foreground call with a long timeout. Fix
   everything it reports, including what looks unrelated. **From a second
   worktree, never run it:** it resets the shared `growth_os_test` database.
   Run its steps one by one under the worktree's own test database, as
   [dev-environment.md → A second worktree](dev-environment.md#a-second-worktree)
   lists them, and say in the PR that you did. Where a merge condition below
   asks for a precommit at a head, every required CI check green at that
   exact head meets it, as the maintainer ruled on 28 December 2026.
10. **Run `/code-review` on the branch diff before opening the PR.** Verify each
    finding against the code, land the real ones as their own stacked commits,
    and say in your final report which you skipped and why, a security fault
    only as a count. Reject a false
    finding with its reason on the PR. A real one may be left for later only as
    [Folding follow-ups](#folding-follow-ups-into-the-pr-in-flight) allows. Whether this pass
    is enough to merge is set by the `/code-review` bar in
    [Closing CodeRabbit's threads yourself](#closing-coderabbits-threads-yourself).
11. **Update the guidelines your change falsifies** — in the same PR, not as a
    follow-up. If the change adds or changes a user-facing read/write surface,
    either route it through `Operations::*` or state in the PR why MCP exposure
    doesn't apply ([mcp-server.md](mcp-server.md)).
12. **Open the PR with the full body**: Why / What / Measured (real numbers
    where the issue asked for them) / MCP note / Tests / Docs / Screenshots,
    `Closes #<n>`, and the Claude Code footer. Screenshots need the PR's
    number, so open the PR first, then run `bin/pr-screenshots <n> <files…>`
    and edit the printed links into the Screenshots section. Seeded dev data
    only — see [Screenshots in the PR body](#screenshots-in-the-pr-body).
    When a PR merges into `main`, GitHub closes any issue named after
    `closes`, `fixes` or `resolves` anywhere in its body, so a PR that only
    advances an issue names it `Refs #n` and puts no closing word before its
    number.
13. **Track CI, then track the review.** `gh pr checks <n> --watch` in the
    foreground. Then read CodeRabbit's *unresolved review threads* over
    GraphQL — `gh pr checks` does not reveal findings, and on a **stacked** PR
    CodeRabbit skips auto-review entirely (see
    [Reading a PR's review](#reading-a-prs-review-what-coderabbit-can-hide)). Fix each
    real finding as its own commit, unless
    [Folding follow-ups](#folding-follow-ups-into-the-pr-in-flight) says it
    waits. Push, re-watch, and repeat until CI is green and nothing unresolved
    is left unanswered.
14. **Never merge, force-push, rewrite pushed history, delete branches, or
    touch production.** Writes to the dev tenant during verification are fine;
    keep them recognisable.

## Grouping related issues into one PR

Each PR costs a full test run, a merge of `main` for every PR that lands before
it, and its own review rounds. Issues of one class share that cost when they
ship together.

- **Look before you start.** Search the open issues for the rule or method yours
  changes (`gh issue list --state open --search "<term>"`), and read the issues
  yours links. Group those that change the same rule in the same place: the same
  method, handler, cop or notice.
- **One PR, one commit per issue.** Claim every issue in the group (rule 1). The
  PR body carries `Closes #n` for each and says in one line what they share.
- **Keep a group to one rule in one aggregate or module.** A group that spans two
  aggregates, or two rules in one, is two PRs. Review finds more in a larger diff,
  so a group that touches an aggregate, a policy or a migration stays small.
- **Leave out** an issue that changes behaviour in its own right, and a security
  fix: each ships alone, the security fix first, once the maintainer has
  scheduled it. A fault the PR itself introduces is always fixed in the PR. A security fault no one has reported goes privately, as
  [Folding follow-ups](#folding-follow-ups-into-the-pr-in-flight) says.
- **When a group outgrows that limit mid-build, split it** and say so on the
  issues that move out.

## Folding follow-ups into the PR in flight

A follow-up on the rule your PR already changes costs less in that PR than in a
new one. The maintainer asked for these to be folded in and closed.

- **Fix every fault the PR introduces before it merges,** whatever kind it is.
  It is never filed.
- **Fix a fault on your PR's own rule in that PR,** as its own commit, when any
  review or your testing turns it up and the PR didn't introduce it, unless the
  list below says it waits.
- **Fold in an open follow-up on the same rule in the same place,** unless the
  list below says it waits. Claim it first (rule 1). Then add one commit per
  issue, and a `Closes #n` for each in the PR body. The limits in
  [Grouping related issues into one PR](#grouping-related-issues-into-one-pr)
  apply to a fold too.
- **A fault the PR didn't introduce, or an open follow-up, waits with a record
  only when one of these fits.** Take the first that fits. Anything else is
  fixed or folded in as above.
  - a security fault no one has reported: describe it in no issue, PR, commit
    or comment. Tell the maintainer privately, or report it as
    [SECURITY.md](../../SECURITY.md) says. On the PR, count it as one finding
    reported privately, answer any public thread on it with only that, and
    leave the fix to the maintainer;
  - a security fault already reported: count it on the PR as one finding
    already reported, and leave the fix to ship alone once the maintainer
    schedules it, as [Grouping](#grouping-related-issues-into-one-pr) says;
  - tracked by an open issue that another branch has in progress, or that is a
    P3 without the coordinator's agreement (see
    [Issue priorities](#issue-priorities)): leave the issue to wait, with a
    comment on it for any new finding;
  - on a different rule or module, a change of behaviour in its own right, a
    decision that is the maintainer's to make, or work that needs a new event
    type or a production step: comment it on the open issue that tracks it,
    or file it as its own issue if none does.
- **A fold never skips the gate.** A folded commit is a new commit, so the
  `/code-review` bar in
  [Closing CodeRabbit's threads yourself](#closing-coderabbits-threads-yourself)
  applies again at the head after it.

A real finding is left for later only in one of those ways.

## Issue priorities

Every open issue carries one priority label:

- **P0:** in flight now, wrong data, or work that blocks other work.
- **P1:** next. Reachable in real use with a real effect, or a decided change.
- **P2:** later. Rare or low harm, or a worthwhile enhancement.
- **P3:** someday. Speculative, cosmetic, or waiting on a measurement.

How to use them:

- **Name the priority whenever you mention an issue,** in a message, a PR body
  or a report: "#123 (P1)".
- **Propose a priority when you file an issue.** Say which label you'd give it
  to whoever hands out the work; they set it.
- **Work is handed out by priority,** P0 before P1 before P2. A P3 is taken up
  only with the coordinator's agreement.

## Reading a PR's review: what CodeRabbit can hide

**`gh pr checks` does NOT reveal CodeRabbit findings.** Its CodeRabbit row reports the *check* status (e.g. "Review skipped" / "pass") which is independent of the review CodeRabbit posts as PR *review comments*. A green/"skipped" row can still hide actionable findings. Never conclude "no findings" from `gh pr checks` alone. Extraction rules (each learned the hard way):

- **Read every CodeRabbit review *body*, not just the threads.** Findings on lines outside the PR's diff cannot be posted inline; CodeRabbit puts them in the review body under "Outside diff range comments" (`gh pr view <n> --json reviews --jq '.reviews[] | select(.author.login=="coderabbitai") | .body'`). They are real findings with no thread to resolve — address them and say so in a PR comment. One was once missed by reading threads alone.
- **The source of truth for OPEN findings is GraphQL review threads, not the REST comment list.** `isResolved` only exists there: `gh api graphql -f query='query { repository(owner:"OWNER", name:"REPO") { pullRequest(number: N) { reviewThreads(first: 100) { nodes { isResolved isOutdated path line comments(first: 10) { nodes { author { login } body databaseId } } } } } } }'` and filter `isResolved == false`. That returns one page of 100 threads: add `pageInfo { hasNextPage endCursor }` and page with `after:` before calling a long-running PR clean. CodeRabbit auto-resolves threads it verifies as fixed, so unresolved == still owed a fix or a reply.
- **Never time-window filter (`created_at > <timestamp>`) to find "new" comments** — a review that lands seconds before your guessed cutoff vanishes silently (this exact miss has happened). Ask for unresolved threads instead.
- **Always `--paginate`** on `gh api repos/{owner}/{repo}/pulls/<n>/comments` — the default page is 30 and a multi-round PR exceeds it quietly.
- `gh pr view <n> --json reviews --jq '…coderabbitai…'` still covers review-level bodies (walkthrough, "actionable comments posted: N").
- Replying does NOT resolve a thread; a fix push usually gets auto-resolved by CodeRabbit once verified. Check the unresolved count again after replies/pushes rather than assuming.
- **An open thread or a standing "changes requested" blocks the merge; CodeRabbit's approval does not gate it.** Main requires no approving review. It does require every conversation resolved, and a standing "changes requested" review blocks the merge even with no approval required. `reviews.auto_approvals.enabled: true` in `.coderabbit.yaml` makes CodeRabbit submit "changes requested" while any of its threads is unresolved. It approves once every thread is resolved, the latest commit has been reviewed and no pre-merge check is failing. A thread left open is a merge you are waiting on; [Closing CodeRabbit's threads yourself](#closing-coderabbits-threads-yourself) says when you may close one, and when you may close them all. Main stopped requiring an approval on 11 Dec 2026: CodeRabbit's free plan reviews about one push an hour, and every push dismissed the approval, so finished work queued for a review slot.
- **After a base retarget, only `@coderabbitai full review` gets the PR reviewed again.** GitHub drops every approving review when `gh pr edit --base` moves the base. That approval no longer gates the merge, but the diff against the new base still needs a review. So post `@coderabbitai full review` after each retarget in a stacked landing; a plain `@coderabbitai review` answers "Already reviewed the last commit" and changes nothing. Its "Review rate limited" refusal can last hours on a large PR (one was refused for three hours on 2026-10-21 while a smaller PR got through). When CodeRabbit is rate limited, don't wait: take the `/code-review` fallback below.

CodeRabbit can also post no review at all and still show a green row. Check for each skip before reading silence as clean:

- **CodeRabbit's rate limit also refuses the manual `@coderabbitai review` trigger, and its "wait N minutes" is not reliable.** A limited PR shows a "Review limit reached" comment and `gh pr checks` reports the CodeRabbit row as `pass` with "Review rate limited" — a green row, no review. Posting `@coderabbitai review` inside the limit answers "Action not completed — Review rate limited" (one PR was refused 22 minutes after a "wait 7 minutes" notice; a later retry got "Review triggered"). So never read a rate-limited PR as clean, and don't keep posting the trigger: take the fallback in the next bullet. The rule is one review request per push, skipped while CodeRabbit is rate limited, as [Closing CodeRabbit's threads yourself](#closing-coderabbits-threads-yourself) says. After a request, look for the summary comment ("No actionable comments…" / "Actionable comments posted: N") and the GraphQL unresolved-thread count. The "Run on-demand review" checkbox draws on paid capacity after the free window; leave that to a human.
- **When CodeRabbit is rate-limited, meet the `/code-review` bar and land the
  findings before merging.** A "Review rate limited" reply means no review
  happened, and the retry can keep failing for hours. Run the pass the
  `/code-review` bar in
  [Closing CodeRabbit's threads yourself](#closing-coderabbits-threads-yourself)
  sets for a commit CodeRabbit has not reviewed. It verifies its findings
  against the code and reports them rather than editing. The branch owner
  lands the real findings as stacked commits and says in the PR which were
  rejected and why, and which wait as
  [Folding follow-ups](#folding-follow-ups-into-the-pr-in-flight) allows, a
  security fault only as a count. The pass creates no GitHub review, and main requires
  none. If an
  earlier CodeRabbit review left open threads, close them with
  `@coderabbitai resolve` when the conditions in
  [Closing CodeRabbit's threads yourself](#closing-coderabbits-threads-yourself)
  hold. A "changes requested" verdict that stays goes through the
  `@coderabbitai approve` rule there. Once the limit lifts, one plain
  `@coderabbitai review` is welcome but does not gate the merge.
- **CodeRabbit does not auto-review a PR whose base is not the default branch.** It posts "Review skipped — Auto reviews are disabled on base/target branches other than the default branch" and nothing else, which reads exactly like a clean review. This bites every stacked PR (base = the branch below it), which is the shape this repo asks for when work is split across issues. Two remedies: comment `@coderabbitai review` to trigger a single review while the PR is still stacked, and re-check after `gh pr edit <n> --base <next>` retargets it as the stack lands. Never treat the absence of CodeRabbit comments on a stacked PR as "no findings" — check for the skip notice first (`gh pr view <n> --json comments -q '.comments[]|select(.author.login=="coderabbitai")|.body'`). Repo-wide auto-review on other bases would need `reviews.auto_review.base_branches` in `.coderabbit.yaml`; it is deliberately not set today.
- **A PR opened by a bot gets no review.** Every Dependabot PR is unreviewed; see [dependencies.md](dependencies.md).

## Closing CodeRabbit's threads yourself

`allow_author_approval: true` in `.coderabbit.yaml` (flipped 2026-11-07 after a
PR deadlocked) lets a PR's author run CodeRabbit's commands on their own PR.
Two of them close review threads, and they are not the same thing.

- **Resolving one thread by hand is ordinary.** Once you have answered a
  thread, with a fix or a reply that says why not, resolve it
  (`resolveReviewThread` over GraphQL, or the button). CodeRabbit resolves the
  ones it sees fixed on its own. Doing it by hand clears the thread, but not a
  stale "changes requested" verdict.
- **`@coderabbitai resolve` closes every open thread at once. It may also
  approve the PR when CodeRabbit has reviewed the latest commit and no
  pre-merge check is failing; when it does not, a "changes requested"
  verdict stays.** Use it whether CodeRabbit has reviewed the latest commit
  or is rate limited, when all three of these hold:
  1. Every CodeRabbit comment has been answered in full, with a fix or a
     stated reason, including any in a review body.
  2. The fixes, and the reasons for leaving any finding for later, have met
     the `/code-review` bar below on the branch at its latest commit, and no
     finding from it is left open, except one left for later under 3. A
     commit after that pass needs it again.
     A clean merge of main carries the pass forward (see the `approve` rule
     below).
  3. Every finding left for later is left as
     [Folding follow-ups](#folding-follow-ups-into-the-pr-in-flight) allows.

  CI must also be green, and CodeRabbit's check must not still be pending on
  the head: a review still running can post new threads after the resolve.
  Say on the PR that all three conditions hold before you post it.
- **Post the two comments in one exact form.** `.claude/settings.json` allows
  `gh pr comment <n> --body "@coderabbitai resolve"` and the same with
  `approve`, so a session posts them without a permission prompt. Any other
  form (`-b`, a body file, extra text, `gh api`) is not allowed there and
  prompts. `ask` rules make `--edit-last` and `--delete-last` prompt, and so
  does any argument with a hyphen before `--body` (a flag such as `-R` or
  `--attach`, or a branch name), so give the PR by number. The allowance covers the command only: the conditions
  here and in the `approve` rule below still decide when to post.
- **One review request per push, skipped while CodeRabbit is rate limited.**
  After each push, post one plain `@coderabbitai review` (`@coderabbitai full
  review` after a base retarget). While CodeRabbit is rate limited, post
  nothing and take the fallback in
  [Reading a PR's review](#reading-a-prs-review-what-coderabbit-can-hide).
  Don't wait on the answer to merge; the `/code-review` bar covers a commit
  CodeRabbit has not reviewed.
- **The `/code-review` bar.** Every PR gets the single pass of step 10 before
  it opens. If CodeRabbit has reviewed the latest commit and left nothing
  open, that pass is enough. To merge on a commit CodeRabbit has not
  reviewed, run one pass at `high` effort on the latest commit, on an Opus 5.5
  agent (since 11 Dec 2026). A clean merge of main carries the pass forward
  (see the `approve` rule below).
  A finding rejected with its reason stated on the PR counts as not left open.
- **A PR is ready to merge when** it has no conflict with main, CI is green,
  no thread is unresolved, no "changes requested" stands, and it meets the
  `/code-review` bar with no finding left open, except one that waits as
  [Folding follow-ups](#folding-follow-ups-into-the-pr-in-flight) allows. A maintainer merges it through
  GitHub's merge queue, never its author. The queue builds the PR on main and
  the PRs queued ahead of it, and merges it only once the required checks pass
  on that build; checks that skip in a group, such as `mcp-cli-test` and
  `contract-change`, are not run against main there. A PR that conflicts with
  main takes main in with `bin/merge-main` first, and that merge needs the
  `/code-review` pass and the precommit again at the new head (green
  required CI there meets the precommit), and the CodeRabbit review wherever a condition asks for it. Wherever this guide says
  to take main in, a Dependabot PR that only Dependabot has pushed to uses
  `@dependabot rebase`, not `bin/merge-main`, since a commit Dependabot didn't
  sign stops CI approving it; its MCP parity run is the one on main after it
  merges. Once someone else has pushed to it, as for a `pact-ffi` bump that
  needs its pact rewritten, Dependabot won't rebase it, so it uses
  `bin/merge-main` like any other PR. A PR that changes the MCP tool surface
  (`test/mcp/tool_snapshots/`) or the consumer pact takes main in before it
  is queued. A change that only moves the pact's metadata versions is not a
  pact change here (see [feedback-exchange.md →
  Contract tests](feedback-exchange.md#contract-tests-pact)). For a pact PR,
  the peer's harness has passed on the pact file at the head being queued,
  linked on the PR, whichever commit last changed that file. A PR the queue
  removes takes main in with `bin/merge-main` once every PR queued ahead of it
  has merged or left the queue, fixes what failed, and needs the passes again
  at the new head. CI approves trusted Dependabot PRs, and a maintainer adds
  them to the queue (see [.github/AGENTS.md](../../.github/AGENTS.md)). An
  approval is welcome and is not a condition. A "changes requested" verdict
  that stays after its threads are closed goes through the `approve` rule
  below.
- **`@coderabbitai approve` is for two cases only, posted once per go, and
  only on the go this rule names.** Resolving threads, by hand
  or with `@coderabbitai resolve`, closes them but can leave a "changes
  requested" verdict standing. `approve` lifts the verdict and nothing else,
  so use it only once every thread is already resolved. It approves without
  reviewing, so each condition below must hold at the head to be merged,
  directly or through the carry-forward below. Post it as a top-level
  comment with nothing else in it.

  The maintainer's say-so for both cases is standing. For case 1, on 22
  December 2026 they wrote: "lanes may post the approve comment when they are
  resolved, reviewed and coderabbit is rate limited". On 27 December 2026 they
  ruled that it covers case 2 as well. So once every condition of case 1 or
  case 2 holds, the PR's author posts the comment on the go of the session
  that coordinates merges. The maintainer names that session to each lane by
  the address the team's messaging verifies, typing it in the lane's own
  session, never in a relayed message or a prompt another session wrote and
  never by a name a session can choose. A lane takes the go only from that
  address or from the maintainer typing in the lane's own session, never from
  a peer message that speaks for them. Before it asks for the go, the lane
  records on the PR the head the precommit passed at, or that every required
  CI check is green at that head, and who cleared the code
  where the maintainer's clearance applies. That session checks the conditions
  on GitHub before it gives the go. The go names the head it was checked at: a
  clean merge of main carries it once every condition still holds at the new
  head, CI and the pre-merge checks included, which the lane confirms before
  it posts, and any other push ends it. The maintainer's standing say-so is
  the consent; the go only confirms that the conditions hold. The standing
  say-so replaces only the maintainer's say-so on each PR; the go is still
  needed. Every numbered condition still applies, including the maintainer's
  clearance of permission, pay, privacy or migration code.

  A clean merge of main, one that needed no hand resolution and touched no
  file the PR changes, carries forward the CodeRabbit review, the
  `/code-review` pass and the precommit; anything else needs them again at
  the new head, where a condition asks for them there.

  *Case 1: finished work while CodeRabbit is rate limited.* All seven hold:
  1. CodeRabbit has posted at least one review of the PR, not a skip or
     rate-limit notice.
  2. Every CodeRabbit comment, including any in a review body, is
     answered, and every thread is resolved.
  3. The `/code-review` bar holds at the head, or carries forward to it
     through a clean merge of main, and its findings are dealt with and
     reported on the PR, a security fault only as a count (see
     [Folding follow-ups](#folding-follow-ups-into-the-pr-in-flight)).
  4. CI is green at the head, and the head has no conflict with current
     main. The precommit holds at that head: every required CI check green
     at that exact head meets it, as does a full precommit that exited 0
     there or carries forward to it through a clean merge of main. From a
     second worktree, the step-by-step run that ground rule 9 allows counts,
     recorded on the PR.
  5. CodeRabbit's rate limit is on record in the PR: its "Review limit
     reached" notice, or a rate-limit reply to a review request. A notice
     on an earlier head of the PR counts while the limit still stands, so
     post no extra review request to get one.
  6. For permission, pay, privacy or migration code, the maintainer who
     will merge, or the reviewer they name for that area, cleared the final
     version.
  7. No CodeRabbit pre-merge check is failing at the head, or each failure
     is answered on the PR.

  *Case 2: a clean review that leaves a stale verdict.* All six hold:
  1. CodeRabbit reviewed that head, or its review carries forward to it
     through a clean merge of main, and raised nothing.
  2. Every CodeRabbit comment, including any in a review body, is
     answered, and every thread is resolved.
  3. Case 1's condition 3.
  4. Case 1's condition 4.
  5. Case 1's condition 6.
  6. Case 1's condition 7.

  In case 2, wait a few minutes first: an approval held back after a clean
  review often arrives by itself.

  In both cases, post once per go and never retry on the same go. A push other
  than a clean merge of main ends the go, as when the queue removes the PR for
  a conflict and it takes main in by hand, so posting again needs a fresh go
  at the new head. If no approval arrives within a few minutes, stop and ask
  the maintainer. The merge still goes through *A PR is ready to merge when*
  above. Never merge as an admin, dismiss a review or change branch protection
  to get past it. Record each use on the PR, naming the case and the
  conditions it meets.

## Screenshots in the PR body

**Include screenshots in PR descriptions to demonstrate new or changed user-facing functionality, when appropriate.** Any PR that adds or changes a front-end surface should show the result in its description — a `## Screenshots` section with the new/changed UI (both viewports when the change is responsive; before/after when it changes existing UI). The mandatory Chrome MCP visual pass already captures these under `tmp/visual/<task>/` (see [chrome-mcp.md](chrome-mcp.md)). GitHub has no image-upload API, so publish them to this repo's orphan **`screenshots` branch** with `bin/pr-screenshots <pr-number> tmp/visual/<task>/<file>.png …` and paste the markdown it prints into the PR body. It needs the PR's number, so open the PR first, then publish and edit the links in. Each image lands under `pr-<n>/` on that branch, which shares no history with `main`. The commit is built with git plumbing and a throwaway index, so the working tree and the current branch are never touched. The links are pinned to the upload's commit, so a later upload can't change an old PR. Because the repo is private, the images render only for people signed in to GitHub with read access. Never commit these PR screenshots to `main` or a feature branch; `tmp/visual/` stays gitignored. The README's images under `docs/screenshots/` are the one exception: they are committed, and *Refresh the README screenshots your change makes stale* under [Ground rules](#ground-rules) says when to refresh them. **`bin/pr-screenshots` is pre-authorized** via `.claude/settings.json`, so use it by default without asking. The branch is visible to everyone with repo access and is never cleaned up, so publish seeded or demo data only; dev names are whimsified pseudonyms, so dev-tenant screenshots qualify. Never upload a screenshot showing real customer data, credentials or tokens, by this script or by dragging it into the PR editor, which uploads it to GitHub just the same. Redact it or recapture it on seeded data, and leave it out if you can't. Name files for what they show (`desktop-1400-feed-end.png`, not `05b.png`), since the file name, without its extension, becomes the alt text. Skip screenshots entirely for purely backend/internal changes with no visible surface.

## Long-running work: block, don't poll

Precommit, the test suite and `gh pr checks --watch` run as **foreground**
calls with a long timeout so the call blocks. Anything genuinely backgrounded
(a subagent, a `/code-review` angle) reports back by notification — do other
work or end your turn and wait. Never `sleep`, tail a file in a loop, or
re-check for a result that will arrive on its own.

CodeRabbit is the exception: its review arrives with no notification, so it has
to be checked for. Once CI is green, wait a few minutes, then read the
unresolved threads and the review bodies; re-check once after each push. Make
one review request per push, skipped while CodeRabbit is rate limited, as
[Closing CodeRabbit's threads yourself](#closing-coderabbits-threads-yourself)
says; while it is rate limited, take the fallback instead (see
[Reading a PR's review](#reading-a-prs-review-what-coderabbit-can-hide)).

## Working alongside other agents

Subagents share your checkout, your dev database and your dev server on
port 6600 (AGENTS.md → Learnings). While one is working, don't switch branches
or reset seed data underneath it, and don't start a second browser driver.

## What the delegator owes you

An issue body carrying the problem, the measurements or reproduction, the files
in play, the acceptance criteria, and the intended approach; plus the base
branch if it isn't `main`. If any of that is missing, the first action is
usually a comment on the issue pinning down what you assumed.

## The final report

Whoever delegated the issue sees only your closing message. Include: the PR
link, the commits, before/after numbers, what the visual pass showed, findings
you skipped and why (a security fault only as a count), anything deliberately
left out of scope, and the branch name.
