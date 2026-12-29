# Assessments — Feedback / Evidence

> Part of the [assessments.md](../assessments.md) guide set. Read this when: changing evidence recording, linking, valence, linkage threads, the evidence modal, proactive feedback, the Feedback / Evidence page, placement suggestions, requesting evidence, or comment notifications.

## Evidence-link valence — "what does this say about the behaviour?"

Every evidence link carries a **valence** — the linker's judgment of what the
evidence says about the behaviour at that capability × level — on a 4-point
forced-choice scale (no neutral midpoint, mirroring the frequency vocabulary):

| Event value (frozen forever) | UI label (changeable) |
|---|---|
| `strongly_demonstrated` | Strongly demonstrates |
| `demonstrated` | Demonstrates |
| `growth_area` | Growth area |
| `significant_growth_area` | Significant growth area |

Design rules — all deliberate, don't relitigate piecemeal:

- **Valence lives on the LINK, not the item.** One piece of feedback can be
  positive evidence for one behaviour and constructive for another.
  `EvidenceLink.valence` is asserted by whoever creates that link
  (`linked_by_id`) — including a non-author link editor.
- **Required on every NEW link; never retro-forced.** The aggregate
  (`record_evidence` / `add_evidence_link`), the Operations, and the modal's
  `required` controls all demand it. Links created before valence existed stay
  nil forever (events are immutable; intent can't be backfilled) and pass
  through content edits untouched — no backfill-by-attrition. Reclassifying is
  an explicit affordance (the link row's select in the edit modal / the
  `assessments_set_evidence_link_valence` tool) emitting
  `EvidenceLinkRevalenced`: link identity and `linked_at` preserved, no
  `edited_at` bump, silent no-op when unchanged.
- **NOT a scoring input.** ADR-10 stands: valence is narrative metadata for
  the rater and the alignment conversation. Nothing in
  `PersonDevelopment::Scoring` reads it, and nothing should without an ADR.
- **Surface vocabulary** lives in `Views::Evidence::Valence` (labels + badge
  classes). Badges use emerald / amber / rose tints — never the frequency
  palette (red/yellow/green/blue means *ratings*) — and the text label is
  always present; colour is reinforcement, never the sole signal. Badges
  render per-cell on the expansion panel's evidence cards (the same item can
  read "Demonstrates" in one cell and "Growth area" in another, via the
  transient `EvidenceItem#link_valences` map) and on the hub response cards'
  "Applies to" chips.
- **Modal UX**: one shared valence dropdown (`ModalForm#valence_select`;
  surface term is "valence", never "judgment"), rendered per **"Applies to"
  row** — every linked behaviour carries its own (see *The unified "Applies
  to" block* below). The block sits after "What happened?" (hierarchy: what
  happened, then what it says, per behaviour; deliberately no default). On
  :new/:respond the seeded origin row's valence is **required** (id
  `evm-valence`); JS-staged rows carry their own required select (blank
  "Valence…" placeholder blocks submit until chosen — mandatory for every
  new link without overloading the add). In edit mode a pre-valence (nil)
  link renders an optional "Valence…" placeholder; a classified link can be
  re-classified but not cleared. Per-link valences submit as
  `evidence[link_valences][<cap>|<level>]` alongside the untouched
  `desired_links[]` tokens; `EvidenceDiffSubmit` validates every new link's
  valence BEFORE any write, then derives add-with-valence / revalence
  deltas from the map.
- **Feed coverage**: `evidence_linked` entries carry the valence label on the
  secondary line; reclassifications are their own `evidence_revalenced` kind
  ("Growth area (was Demonstrates)"), evidence group, anchored to the cell.
- **MCP parity**: `assessments_record_evidence` /
  `assessments_add_evidence_link` / `assessments_respond_to_evidence_request`
  take a required `valence` enum (each `additional_links` entry carries its
  own); `assessments_set_evidence_link_valence` reclassifies. Read payloads
  include `valence` per link (nil = pre-valence link).

## Evidence-linkage discussion threads

Every evidence **linkage** — one (evidence_id × capability_stable_id ×
level_ordinal) cell an item is linked to — carries its own discussion
thread, so the manager and assessee can debate *that linkage and its
valence* rather than the item in general. Design rules, all deliberate:

- **Anchored to the linkage's natural key, not the `EvidenceLink` row.**
  The thread survives valence reclassification (the discussion usually
  *causes* it), link removal, and re-add (same key ⇒ the history
  reattaches). Data model: `commentable_type: "evidence_link"` on
  `PersonDevelopmentComment` + an `evidence_id` column — same events,
  projection (`CommentThread`), threading model, and `comments-thread`
  Stimulus contract as cell comments; comment rows reuse
  `Views::Assessments::Comments::Card` verbatim.
- **Surface**: a collapsed count-plus-excerpt disclosure on each evidence
  card (per cell — the same item carries an independent thread in every
  cell it's linked to). A native `<details>` hosts a `loading: "lazy"`
  turbo frame, so the thread is fetched only when opened.
- **Lifecycle rows interleave with comments.** The thread renders the
  linkage's story — *linked as «valence»*, *valence changed*, *removed*,
  *withdrawn* — as muted system rows (hollow dot, italic, no kebab/reply)
  read from the PD stream by `Assessments::EvidenceLinkThreadQuery`
  (stream reads stay off the matrix render path; only the lazy frame
  pays them).
- **Removal keeps the thread open**: the removal is often the
  discussion's outcome, so the composer stays under a "no longer linked"
  notice (the aggregate accepts any linkage that *ever* existed).
  **Withdrawal makes it read-only** (the artifact itself is retracted;
  aggregate-enforced). Both removal surfaces (card kebab unlink confirm,
  modal "Applies to" row) disclose an active thread's comment count and
  that it is preserved.
- **Participants = the assessment-side comment set** (assessee + manager
  chain + active delegate + tenant admin — `PersonDevelopmentCommentPolicy`
  verbatim). The **evidence author (a peer) is deliberately excluded**;
  the hub deliberately shows no thread counts so it doesn't tease a
  conversation the author can't open. No pre-alignment gate beyond what
  cell comments already accept.
- **Feed**: posts surface as `evidence_link_commented` entries (comments
  chip, cell-anchored, naming whose feedback is discussed); linkage
  comments also count toward the level chip's comment glyph. Live via
  `CommentThread`'s existing broadcast.
- **Writes** go through the same comments endpoints
  (`Assessments::CommentsController`; `comment[evidence_id]` selects the
  type) with frame-scoped redirects; MCP parity via an `evidence_id`
  param on `assessments_post_comment` / `assessments_comments_list`.

## The unified "Applies to" block (evidence modal)

The modal used to treat the "primary" linkage (a top context card + its own
valence field) and the "Also applies to" extras as two separate surfaces —
disorienting when Edit was opened from a *secondary* cell, because the card
at the top named a different behaviour than the one clicked. The linkage UI
is now **one "Applies to" block**: every behaviour the feedback is linked to
renders as a uniform row — capability · level (with the role's level title),
the behavioural expectation, that link's valence dropdown, and a collapsible
**Examples** disclosure (role illustrations) — plus the capability/level
picker at the block's foot.

Rules — all deliberate:

- **The origin cell is a creation fact, not a protected link.** The
  `record_evidence` origin (`EvidenceItem.capability_stable_id`/`level_ordinal`)
  stays immutable event history, but the UI never singles it out: in edit
  mode ALL active links render as removable rows, the origin included (the
  aggregate already allowed removing it — the only invariant is "an active
  item keeps ≥ 1 link"). The edit form submits **no `primary_cell`**;
  `EvidenceDiffSubmit#diff_edit` diffs desired vs current links. Removing
  the last remaining row is locked client-side (× disabled, "withdraw it
  instead") with the aggregate as backstop.
- **The entry point orients the modal.** The card's Edit trigger passes the
  cell it sits in (`capability_stable_id` + `level_ordinal` params); that
  row sorts first, gets a primary ring + tooltip ("You opened this feedback
  from here"), and its Examples render pre-expanded. Hub-opened edits carry
  no entry cell — rows keep `linked_at` order.
- **A cell has no kebab of its own; only its items do.** The list header
  shows Add and Request as visible buttons. Each card's kebab sits at the
  end of its author line and is named for it ("Actions for feedback from
  Sam"). Both were once identically labelled kebabs on the same right edge:
  a manager opened the card's while looking for Request and concluded it had
  gone. The card menu offers "Link to another capability" to every
  link-holder, author included, though the author's Edit links too.
- **:new / :respond seed the block** with a fixed (non-removable) origin row
  carrying the REQUIRED valence — it anchors `record_evidence` / the
  request's cell, so `evidence[primary_cell]` still submits in these modes.
  These two modes also keep a **writing-prompt card** above the content
  fields (capability · level, "What good looks like", examples behind a
  disclosure) — when composing, the behaviour being written about belongs
  above the textarea. Edit mode renders no top card; hub-opened edits get a
  one-line "Feedback on ⟨name⟩'s assessment · ⟨role⟩" scope line instead
  (the hub lists items across people).
- **Examples come from the embedded map.** `FrameworkCellOptions#expectation_map`
  carries role-scoped `illustrations` per valid cell, so server-rendered and
  JS-staged rows render the same disclosure without extra fetches.

## Proactive feedback — anyone, on anyone, placed or not

Feedback does not have to be asked for. `EvidencePolicy#create?` has always
admitted any member with a Person record, so a peer could record feedback on
any colleague with a framework assignment; what was missing was the way in,
and the way to say it without knowing the framework. Three pieces, all
shared by web, MCP and Slack:

- **The recipient directory.** `Assessments::FeedbackRecipients` finds people
  with an assignment by name or email, or offers the giver's manager, peers
  and reports when there is no query, one row per assignment, each with the
  giver's relationship (`report` / `manager` / `peer`). It is the only read a
  peer has: `AssessmentPolicy#show?` still denies them the assessment page,
  and `assessments_mine` lists only what the caller owns or reviews. Web and
  MCP (`assessments_feedback_recipients`) share it.
- **Unplaced items.** An item recorded with no capability × level has no
  origin cell and no links (`EvidenceItem.unplaced`): a colleague knows what
  happened but not which expectation it speaks to. The recipient, their
  manager chain, an active delegate or the author places it through the
  ordinary add-link path (`EvidencePolicy#add_link?`); until then it appears
  on the hub and in the activity feed as a framework-scoped entry ("gave
  feedback, not yet placed on a capability"), never in a cell and never in a
  score. The first placement becomes the item's origin cell, so the feed,
  the hub and the reporting joins read a placed-later item like any other.
  A publish can also leave an item unplaced: when it archives the capability
  holding an item's last link, the link goes and the item stays
  (`EvidenceItem#stranded?`, `.stranded`: unplaced, with a link removed as
  `framework_migration_archived`). The removed link names the retired cell,
  and the next placement becomes the item's origin, as for one recorded
  unplaced. It waits on Feedback to place like any unplaced item; the hub row and the MCP evidence list name the retired
  capability, and recent activity marks it retired. A split capability still
  withdraws such items until
  [#1281](https://github.com/espaliahq/espalia/issues/1281).
  The last-link rule protects a *placed* item only: an unplaced item
  has nothing to remove, and its first link puts it under the rule. The
  aggregate refuses half a cell, a valence with no cell, and additional
  links with no first link. `EvidenceRecorded` carries nil coordinates for
  the new shape; every historical event has a cell, so the projection needed
  no `CODE_VERSION` bump.
- **The recipient is told.** `PersonDevelopment::AsyncHandlers::FeedbackNotifier`
  turns `EvidenceRecorded` into `feedback_received` (the recipient) and
  `team_feedback_received` (the recorded reporting manager plus active
  delegates), in-app and Slack by default. Never the author, never for self
  feedback, and not the requester of a request the item answers — that
  requester already gets "answered" (see *Reminders and nudges*; the
  handler also skips anyone with a request to the author still pending, in
  case the response is projected a moment after the item, on the same
  cell). An unplaced item's copy asks the recipient to place it and links to
  its card on the hub (`EvidenceItem.hub_path`); a placed one links to its
  cell.
  Both notifiers share `AssessmentNotificationRecipients` with the comment
  notifier (manager side, dedup on retry, provisioning a never-signed-in
  recipient). `Person#ensure_user!` gives no account for a person who has
  left, so no notifier reaches them, whether recipient, manager or delegate.

**On the web**:

- **"Give feedback"** on the hub header (and "Give feedback →" on the Home
  card, which opens it on arrival via `?give=1` and the `evidence-hub`
  controller). The unified evidence modal opens on a first step — `mode=give`,
  `Views::Evidence::RecipientPickerForm`: the directory's suggestions plus a
  debounced search (`GET /evidence_modal/recipients`, reusing the
  `person-picker` controller's typeahead only). Each row is a link targeting
  the `evidence-modal` frame, so picking someone swaps in the `:new` form for
  their assignment without the modal closing. That form has no seed cell: it
  says who it is for, carries the same visibility note the respond form
  shows, and its "Applies to" block may be left empty
  (`data-evidence-modal-allow-unplaced-value`, which also lifts the
  last-row lock). `EvidenceItemsController#create` runs the usual diff; the
  first staged row leads, or the item is recorded unplaced.
- **"Needs you"** at the top of the Feedback / Evidence page lists feedback to
  place: items about the viewer and, for the manager side, about their
  reports, each with "Place" — the edit modal with an empty block, content
  disabled for a non-author. A manager's switch has three views:
  **My feedback**,
  below; **My team**, the
  default — direct reports plus active rating delegations, exactly
  `Assessments::ReviewableAssignments#team` — and **My whole org**, which adds
  everyone deeper in the subtree (`#skip_level`). The view is in the URL
  (`?place=org`; absent is the team), switched by plain links that carry both
  counts ("My team · 3", "My whole org · 41"). The switch renders for anyone
  with reports, and offers My whole org only when the org reaches someone
  the team doesn't. It scopes the conversations too. **My feedback**
  (`?place=mine`) holds only what is about the viewer, and their own
  exchanges. Each segment's count
  is what that view lists to place, shown only where some waits; below `sm`
  the segments take short labels (Mine, Team, Whole org) through
  `Kit::SegmentedControl#segment(short:)`. It is a view filter, not
  authority: `EvidencePolicy#add_link?` still lets an ancestor place anything
  in their subtree. `Operations::Assessments::FeedbackToPlace`
  (`assessments_feedback_to_place`) builds the list over
  `Assessments::FeedbackToPlace`, and the page renders from it. The unplaced
  notification links to `EvidenceItem.hub_path` (`/evidence/items/<id>`),
  which lands on the thread that holds the item. The assessment page shows
  `Views::Assessments::UnplacedFeedbackNotice` to viewers who see all its
  evidence, linking to `#needs-you`, with `?place=org` when only the org
  view lists the item (`Assessments::FeedbackToPlace#scope_for` / `#hub_path`).

**From another feedback system**:
feedback given in a peer such as Chip arrives through the feedback exchange
([feedback-exchange.md](../feedback-exchange.md)) as unplaced feedback written
as its real author, dated by when it was given.

- **"via Chip" says where it came from.** `Views::Evidence::OriginBadge`
  renders on the evidence card, the conversation's card and the activity entry for an
  item whose `external_reference.imported?` (the importer is the only writer
  of `metadata.given_at`), named through `Reporting::OriginLabels` and linking
  to the original. It replaces the plain reference chip on those items. It is
  neutral grey on purpose: colour beside feedback already means a rating or a
  valence.
- **An import is silent.** The system the feedback was given in owns its
  notifications, so Espalia sends nothing for an imported item: not the
  arrival, not a request to place it. `FeedbackNotifier` returns early for
  every `acting_via: feedback_exchange` event, whatever the record's
  `notified` says (that list stays in `external_reference.metadata` as part
  of the record).
- **"Needs you" is where it surfaces.** An imported item is unplaced, so it waits
  there for the recipient and the manager side, and the
  assessment shows `UnplacedFeedbackNotice`. Placement suggestions, once
  enabled, appear on the same cards.
- **Its author edits the text, not where it was given.** The edit modal shows
  the badge in place of the reference fields, and `EvidenceDiffSubmit` keeps
  the imported reference on save.

**From Slack**:
`/espalia feedback` and the "Feedback on this message" shortcut open a
modal that records through the same Operation, placed at the recipient's
current level or unplaced; a giver who has never signed in gets a draft link
that opens the hub's modal prefilled after sign-in. See
[slack-integration.md](../slack-integration.md).

## The Feedback / Evidence page: conversations

`/evidence` reads like
a messaging app: "Needs you" on top, then one conversation per person, the most
recently active first, beside the open thread. It replaced a single scroll of
"to place", open, suggested and completed groups that grew without limit.

- **Which conversation a message sits in** (`Evidence::Conversations`):
  1. a request sits with the other party: whoever asked, or whoever was asked;
  2. a reply stays with its request;
  3. feedback the viewer wrote sits with the person it is about, and notes
     about themselves sit with the viewer ("You");
  4. any other feedback sits with its author.

  Rule 2 matters: without it, Jordan's answer to Maya's request about Alex
  lands in Jordan's thread with Alex. When the viewer can't see the request
  (Alex reading Jordan's answer to Maya), the card reads "answering Maya's
  request". Every card says whom it is about ("About Alex").
- **Managers see By report first** (`/evidence/about/<person_id>`), one thread
  per report with everything about that person; **By person**
  (`/evidence/with/<person_id>`) holds everything, including their own
  feedback. `?view=` picks the group on `/evidence`.
- **About me** is the report group with nobody else in it: under My feedback,
  and always for someone nobody reports to (`Evidence::Conversations#about_me?`).
  One thread, `/evidence/about/<own id>`, holds every message about the
  viewer: feedback given them, requests about them and their answers, their
  own notes. Its composer asks someone for feedback about them. People
  without reports see About me / By person, By person first, and no scope
  switch. A link to a message about the viewer lands on About me, under My
  feedback for a manager.
- **What a viewer sees** is the old hub's reach plus placed feedback about them
  and their reports: requests they made or were sent, what they wrote, what is
  about them, the answers to their requests, and feedback about their reports
  from someone else. A report's own notes appear only while they carry a
  pending suggestion, so a manager's report thread isn't a copy of the
  assessment. The report thread also holds the requests a report in the
  viewer's line made about themselves (`EvidenceRequestPolicy#show?`), with
  any reply or decline reason. The viewer can't act on a request or a
  decline reason, and neither marks the thread as owing or waiting. A reply
  still unplaced is feedback about the report, so the viewer can place it,
  and it marks the thread as owing like any other.
- **"Their reports" follow the My feedback / My team / My whole org switch**
  in "Needs you" (`Evidence::Conversations` `scope:`), in both groups; what
  the viewer wrote or asked shows in each. A thread URL that its scope doesn't
  list redirects to a scope that does, as do message links. Switching to a
  scope that doesn't list the open thread lands on that scope's list.
- **Threads read oldest to newest** and open on the newest message
  (`conversation-thread` controller); a reply sits at the time it was sent and
  quotes its request, which links back up. A thread shows its latest
  `EvidenceHubController::THREAD_LIMIT` (40) messages, with a link to the rest.
- **One attention state.** A dot on a row, and on the By report / By person
  switch (`Kit::SegmentedControl` `marked:`), means the conversation holds
  something to answer or place, or a message the viewer hasn't read. "Needs
  you" lists only things to act on; an unread message marks its thread
  instead.
- **Read state is the notifications'** (`Evidence::ConversationReads`), not
  the event stream's: it belongs to the reader, would slow every later write
  on the stream, and couldn't be deleted. A message is unread while its
  notification is. Item notifications carry the item as `record`; request
  notifications carry only `request_id` in their params, so they match on
  `noticed_events.params->>'request_id'`. Opening a thread on its own URL
  marks its notifications read (which clears the bell); the newest thread the
  page opens by itself on desktop is not marked, and neither is anything
  while impersonating. Anything that never notified anyone counts as read.
- **Links land on the thread.** `EvidenceItem.hub_path` and
  `EvidenceRequest.hub_path` are `/evidence/items/<id>` and
  `/evidence/requests/<id>`, which redirect to the thread holding the message
  with its anchor: a report's thread before a person's, and the team view
  before the org view. Links sent before conversations (`/evidence#evidence-item-…`
  in Slack) are found by the `evidence-hub` controller: the browser never
  sends the anchor, so the page asks the server when it names a message that
  isn't on screen. Writes started on the page come back to the thread they
  came from (`EvidenceHubReturn`).
- **A phone shows the list or the thread.** `/evidence` is the list; a thread's
  own URL is the thread, with a link back. "Needs you" is hidden while a
  thread has the screen.
- **The composer** offers "Give Jordan feedback" (the evidence modal, on their
  assignment) and "Ask Jordan for feedback" (the request modal, on the
  viewer's assignment, with Jordan picked); a report's thread asks "Ask
  someone about Alex". Requests are cell-scoped, so the request modal opens on
  a step for choosing the capability and level when no cell is given
  (`Views::Evidence::RequestCellStep`). There is no free-text reply.
- **No MCP surface of its own.** The page is a view over data MCP already
  serves (`assessments_evidence_requests_list`, `assessments_evidence_list`,
  `assessments_feedback_to_place`); read state is web-only.

## Suggested placement and valence

Feedback written by someone who never saw the framework arrives unplaced, or
placed on one cell when it speaks to three. When a tenant switches it on,
a model reads each new piece of feedback and suggests where it belongs; a
person decides (plan
§7 in [feedback-integration-plan.md](../../notes/feedback-integration-plan.md)).
Rules, all deliberate:

- **Off until the tenant chooses a model and switches it on.**
  `Tenant.ai_config` → `suggestions_enabled` (`Tenant#evidence_suggestions_enabled?`)
  gates the handler, the job and "Suggest again"; seeds never set it. Without
  a complete model config and a stored key (`Evidence::SuggestionModel.configured?(tenant)`)
  the job is a no-op too, so a tenant with no config runs nothing. Sending
  feedback text to a model provider is plan decision D2, and it is each
  tenant's own: the AI model card is where they take it. A tenant switched on
  under the earlier `Tenant.settings` key (`evidence_suggestions_enabled`,
  `evidence_suggestions_model`) stays on, on the deployment's Anthropic key,
  until an admin saves the card; saving drops the old keys. That reader
  (`Tenant#legacy_evidence_suggestions_enabled?` and the key fallback in
  `Tenant#ai_api_key`) is for one release: delete it once every tenant has
  been saved through the card.
- **Only human feedback, self feedback included.** The async handler
  `PlacementSuggester` enqueues `Evidence::SuggestPlacementsJob` on
  `EvidenceRecorded` and on `EvidenceUpdated`, skipping events whose
  `acting_via` is `hris` or `system`. An edit supersedes the pending set. It
  is never a projection: replaying it would re-ask the model about every
  item ever recorded. Self feedback was left out at first, as "the person
  placing their own words". That holds for unplaced feedback, but self
  feedback is always recorded from a cell, so it is never unplaced; what it
  gets is "May fit elsewhere too". It is two thirds of all feedback in
  production, and one example often speaks to several capabilities, so it
  is where those suggestions help most. The prompt
  names its giver as "the person themselves".
- **No automatic backfill.** Self feedback recorded before that gets
  suggestions when it is next edited. `bin/rails
  evidence:suggestions:backfill_self` (`Evidence::SelfFeedbackBackfill`)
  covers the rest when an admin chooses to: active, placed self feedback
  that no HRIS sync or system job wrote, with no pending or decided
  suggestion, from someone not forgotten, in workspaces with suggestions on
  and a model configured. Without `CONFIRM=1` it only prints the count per
  workspace. With it, it schedules one job per item, `PER_MINUTE` (default
  20) a minute, and each claims the item's run through
  `SuggestPlacementsJob.request_run`, the guard "Suggest again" uses, which
  gives the claim back if the enqueue fails. An answer that suggests nothing
  leaves no row, so the job remembers for 90 days, in the cache, every item
  the model answered about (`SuggestPlacementsJob.answered_key`), and the
  backfill skips those. A run that gave up after its retries leaves the item
  for the next backfill. `TENANT=<slug>` narrows it. Each item is one run:
  one model call, more only when the provider rate-limits or fails and the
  job retries.
- **A publish asks about what it stranded.** The async handler
  `StrandedEvidenceSuggester` runs on `FrameworkVersionMigrated`, after the
  publish commits, and asks `Evidence::SuggestPlacementsJob` about each item
  an `archived` mapping stranded, twenty a minute across the publish. It
  asks about human-written feedback about someone not forgotten, with no
  suggestion or answer since the publish: one from before was about the
  retired cell, and the new run supersedes a pending one. The job records
  when it answered, so handling a publish twice asks once. Like `PlacementSuggester` it is never
  a projection. `bin/rails evidence:suggestions:backfill_stranded`
  (`Evidence::StrandedFeedbackBackfill`) covers items publishes stranded
  before this handler existed, with the same dry run, `CONFIRM=1`, `TENANT`
  and `PER_MINUTE`.
- **The model can only answer with cells that exist.**
  `Evidence::PlacementPrompt` takes the recipient's role cells from
  `FrameworkCellOptions#expectation_map` at their level and one either side,
  and the structured-output schema makes `capability_stable_id` and
  `level_ordinal` enums of those values. The job still re-checks each pair,
  and drops cells already linked or ever dismissed for the item, so a
  dismissed suggestion never comes back. Up to three survive.
- **The framework text is the cached prefix.** Instructions plus the role's
  cells are identical for everyone at a role and level and carry the
  `cache_control` breakpoint; the feedback, who gave it and the cells to
  leave out are the volatile tail.
- **The tenant's model answers, through one class.**
  `Evidence::SuggestionModel#suggest` is the one method the job calls and the
  one tests stub. It builds the request from the prompt, asks the adapter
  `Ai::ModelClient.for(tenant)` picks, and turns the answer into at most
  three `Proposal`s. Three adapters live under `app/integrations/ai/`; the
  two chat adapters are described here and Jev in the next rule:
  `Ai::Anthropic::Adapter` (the official gem; the Anthropic API, or any
  Anthropic-compatible endpoint through `base_url:`; `cache_control` on the
  system text, `output_config.format` for the schema, the tenant's `effort`,
  default `low`, adaptive thinking left on) and `Ai::OpenAiCompatible::Adapter`
  (Faraday, `POST {base_url}/chat/completions`, a strict `json_schema`
  `response_format`, `Authorization: Bearer`). Both return one
  `Ai::SuggestionResponse` and raise the shared `Ai::Errors`. The stored
  config (`AiModelConfig`: `provider`, `base_url`, `model`, `effort`) is
  generic: "Vercel AI Gateway" is only a preset in the form that fills a
  provider, `https://ai-gateway.vercel.sh/v1` and a model id (`typesafe_jev`
  and `typesafe-ai/jev`; a second preset fills `openai_compatible` and a chat
  model), and no adapter special-cases the gateway. The tenant's key is passed to the gem explicitly, so an
  `ANTHROPIC_API_KEY` in the environment never answers for a tenant.
  `Evidence::SuggestionModel` maps the errors to its own: `RateLimited`
  and `Unavailable` (5xx, no answer, a malformed one) retry with backoff;
  `Rejected` (a refused key or any other 4xx) is logged and dropped. A
  refusal, a truncated answer or unparseable JSON is simply no suggestions.
  No refusal fallback is sent on either adapter: it would route personal
  feedback to a second model nobody chose. Both adapters share the prompt,
  the candidate list, the schema and the server-side re-check in the job: a
  model that answers with an id outside the candidates yields no suggestion
  for that row. The Ruby gem spells two request keys with a trailing
  underscore, `system_:` and `output_config: { format_: … }`, because
  `system` and `format` are Ruby methods; it sends them as `system` and
  `format`. `anthropic` endpoints take the address without `/v1`, which the
  gem appends; `openai_compatible` ones take it with whatever prefix serves
  `/chat/completions`. The Anthropic gem follows redirects and resends the body, so with an
  address set a middleware (`Ai::Anthropic::Adapter::GUARD_REDIRECTS`) puts every
  leg through `Ai::Endpoint` (the exchange's `FeedbackExchange::HostGuard`);
  Faraday never follows one. The OpenAI-compatible
  adapter sends `max_tokens`, or `max_completion_tokens` for `api.openai.com`
  and OpenAI's reasoning model families (`o3…`, `gpt-5…`), which reject the
  old name.
- **Jev, a decision model (`typesafe_jev`).** TypeSafe AI's Jev answers
  typed questions about a shared state with probabilities and writes no
  prose. Placement fits it: the job already limits the answer to candidate
  cells, so "which cell" is a choice, "which valence" is a choice over four,
  and the probability is the confidence. `Ai::TypesafeJev::Adapter#decide`
  posts one request per item; `Evidence::PlacementDecision` builds it and
  reads the answer. The state is `{ framework:, feedback: }`: the prompt's
  framework description without the chat instructions, and the item text,
  pseudonymised exactly as the chat path does (full names only in the
  framework, the option descriptions too). Two questions: `placement`, a
  choice whose options are the open cells (`"<capability_stable_id>|<level_ordinal>"`,
  the evidence form's token, described as "Capability, level N: expectation")
  plus `none`, so the probability has somewhere to go when nothing fits; and
  `valence`, a choice over the four valences, read from the feedback as a
  whole. Jev answers each question independently, so the valence cannot be
  asked of the chosen cell in the same request; one request is the trade,
  because a piece of feedback rarely praises one behaviour and faults another
  and a second call would double the latency and cost of every run. Up to
  three cells at or above `PlacementDecision::FLOOR` (0.15) are kept, most
  probable first (ties in the order Jev sent them); `none` never becomes a
  suggestion, and when Jev chooses it nothing is suggested at all. A valence
  outside the four falls back to the likeliest of the four, or to nothing. **No rationale:** the
  column is nullable, the card shows "57% confident" with no sentence, and the
  editor's staged row says only "Suggested"; the chat providers still write
  one, and a chat placement without one is dropped. Rows record
  `PlacementDecision::VERSION` (`jev-1+<PlacementPrompt::VERSION>`, so a
  prompt bump moves it too) instead of the prompt's.
  Effort does not apply and the form hides it. Test connection asks one
  `boolean` ("Is this a connection check?") and shows the answer in words.
  Jev's context is 32k tokens; the eval's requests measured 2.4k–3.1k input
  tokens, so a role would need about ten times the eval framework's cells to
  come near it. **The wire, as verified** against
  Vercel's [Decision docs](https://vercel.com/docs/ai-gateway/modalities/decision)
  on 2026-10-21: `POST {base_url}/evaluate`, `Authorization: Bearer`, body
  `{ "model": "typesafe-ai/jev", "state": <string|object|array>, "questions":
  { "<name>": { "type": "choice", "instructions": "…", "criteria": { "<option>":
  "<what it means>" } } } }` (a `boolean` takes optional `criteria: { true:, false: }`,
  a `score` an array of rungs lowest first); the answer is `{ "model", "answers":
  { "<name>": { "type": "choice", "choice": "<option>", "probabilities": {
  "<option>": 0..1 } } }, "usage": { "inputTokens", "outputTokens" },
  "providerMetadata" }`, a boolean answering `{ "type": "boolean",
  "probability" }`. A real call on 2026-10-21 matched this, and each choice
  answer also carried a `confidence` (0..1) the docs do not mention; we read
  only `choice` and `probabilities`. Errors are `{ "error": { "message", "type" } }` with the
  usual statuses (an unauthenticated call answers 401), mapped to `Ai::Errors`
  like the OpenAI-compatible adapter's, whose HTTP half (`Ai::JsonEndpoint`)
  it shares. **Development key:** entered, not seeded. The seed configures no
  AI model; a development tenant that wants suggestions enters a gateway key
  on the AI model card like any other, and nothing reads the gateway key from
  the credentials file at request time. Every tenant, production included, enters its
  key on the card.
- **Names are always replaced.** `Ai::NamePseudonymiser` swaps every person
  in the tenant for `Person N` in both texts before they leave, and swaps them
  back in the rationales that return. Whole words only, longest first, so
  "Anna" is not found inside "Annabel"; a first name only one person has
  stands for that person, and one two people share gets a placeholder of its
  own. The number is the person's rank by id, so a placeholder is the same on
  every request and the cached framework text stays cacheable. The framework
  text gets full names only, because a first name can be an ordinary word
  (Will, Mark, Grace) and would rewrite "will deliver" into "Person 7 deliver";
  the feedback gets first names too, and only the names whose first word a
  text contains are compiled into its pattern, so thousands of people cost a
  lookup per word. The mapping lives in the instance for one request and is
  not stored. There is no switch: placement never needs to know who said
  what about whom, so the per-tenant `pseudonymise_names` setting was removed. A config stored
  with it still loads and the key is ignored; the next save of the AI model
  card drops it. It
  covers the names of people Espalia knows, nothing more: a nickname, someone
  outside the directory, a role, a project or the story itself goes as
  written.
  Test connection sends no names; the eval runs the same path as production.
- **Admin: the AI model card.** Integrations → AI model
  (`Tenant::AiModelsController`, `IntegrationsPolicy#update_ai_model?` /
  `#test_ai_model?`, tenant admins). A preset or the generic fields, a
  write-only key (stored encrypted in `Tenant.ai_credentials`, never rendered;
  blank keeps it), the two switches, and **Test connection**, which sends the
  saved model one line and shows its reply or the failure, never the
  endpoint's body. The address is https only outside development, with no
  login, query or private-network host: `FeedbackExchange::HostGuard` through
  `Ai::Endpoint.vet!`, which also refuses `127.1` and `2130706433` (loopback to
  the system resolver, nothing to Ruby's `IPAddr`) and checks every resolved
  address at call time. The Faraday adapter then connects to the accepted
  address; the Anthropic gem cannot pin, so it is checked per request and
  redirect leg only.
  `Tenant#update_ai_model!` refuses a save that would send a stored key to a
  different provider or address without the key entered again, and one that
  switches suggestions on with no key: both would otherwise fail silently
  later. Effort "Don't send" is for models that reject the parameter (Claude
  Haiku 4.5, say). Writes are web-only; the MCP surface is the read-only
  `integrations_ai_model_status`.
- **Suggestions and decisions are events.** Each suggestion lives on the
  person's development stream, recording provider, model, prompt version and
  confidence; the `person_development/evidence_suggestions` projection writes
  `EvidencePlacementSuggestion`, one row per item × cell, keyed by the
  suggestion's id. Dismissing writes `EvidencePlacementSuggestionDismissed`
  with an optional reason. The dismissal is an Evidence entry in the
  activity feed, on the suggestion's cell with the reason as its secondary
  line, and a row in that cell's link thread when the item is linked there.
  The viewers who see the whole assessment and the person who dismissed it
  see both; no other peer sees either. `Assessments::SuggestionDismissalVisibility`
  holds that rule, and both queries call it. Accepting goes through
  `Operations::Assessments::AcceptEvidenceSuggestion`, which publishes
  `EvidenceLinkAdded` — or `EvidenceLinkRevalenced` when someone linked the
  cell meanwhile, even to the same valence — carrying `via_suggestion_id`.
  The feed's secondary line then says "from a suggestion"; a revalence that
  kept the valence reads "Accepted the suggested placement of …". The events and their
  rules are in
  [person-development-aggregate.md](../../architecture/person-development-aggregate.md).
- **Who decides: `EvidencePolicy#add_link?`** — the recipient, their manager
  chain, a rating delegate and the author. For self feedback the author is
  the recipient, so the person decides on their own words. Plan decision D5 may narrow it to
  the manager side.
- **In the conversation, in place.** Each item the viewer may place shows its
  pending suggestions in the thread that holds it — capability · level, the
  valence badge, "82% confident" as text, the expectation and the quoted
  rationale when the model wrote one. That covers feedback to place, feedback
  the viewer wrote, the answers to their requests, and placed items about
  them or their reports with more cells to go. An item appears once per
  thread, so its block's id is unique on the page. Self feedback with
  suggestions sits in the person's notes to self; a manager sees a report's
  in that report's thread (`Evidence::Conversations#report_items` lists a
  report's own notes only while they carry a pending suggestion); a peer
  never does, as they see no one else's self feedback. A decided row leaves
  its card, and the last one leaves the card with its status line until the
  next load. Accept and Dismiss answer with a Turbo Stream that replaces
  `evidence-suggestions-<id>` and writes the outcome into the persistent
  `role="status"` line beside it; nothing reloads. "Adjust in the editor"
  opens the evidence modal with every pending suggestion staged as an
  "Applies to" row (`suggestions=pending`, valence preselected, "Suggested —
  rationale" note); on save a kept row is accepted, and a removed one
  dismissed ("Removed while adjusting"). The
  staged cells are checked against the role before any write, so a cell the
  framework dropped refuses the whole save rather than half of it. Either way
  an accept reads **accepted**, or **edited** when the person chose a
  different valence. "Suggest again" enqueues at most one run per
  item a minute: every run is a paid model call.
- **One run per item at a time.** Every suggestion command, the job's
  included, runs in `PersonDevelopment::SuggestionWrites`: the person's
  row held `FOR KEY SHARE`, so an erase can't land mid-command, then a
  Postgres advisory lock on the item, then the command, retried in a
  savepoint if another command for the person stored first. The job stores
  nothing if the feedback was edited while the model answered; the edit's
  own run follows.
- **Nothing more about a forgotten person.** Under that key share,
  `SuggestionWrites` refuses a forgotten person: an accept or a dismissal
  fails with "this person has been forgotten", on the hub and through MCP,
  and the job stores nothing. A dismissal's reason is text someone wrote
  about them. An erase that commits while a command waits is seen
  ([#586](https://github.com/espaliahq/espalia/issues/586)). The check lives
  in `PersonDevelopment::ForgottenSubject`, and the repository runs it for
  every write to the stream ([#610](https://github.com/espaliahq/espalia/issues/610)),
  so the links on a forgotten person's feedback stay as they were when they
  were forgotten, the hub offers no "Edit links" on it, and "Feedback to
  place" leaves their items out.
  A modal save on a forgotten person's feedback stores nothing. Its author
  can still withdraw it, with no reason: the hub offers them Withdraw and not
  Edit, and the withdrawal leaves every active reader, closed cycles' reports
  included. Only the
  subject counts: a forgotten author's feedback about someone here can still
  be placed ([#609](https://github.com/espaliahq/espalia/issues/609)).
- **A modal save is one transaction.** `EvidenceDiffSubmit` runs every command
  a save needs (a response or a text edit, then each link added, removed or
  reclassified, and each staged suggestion accepted or dismissed) in one
  transaction, so a command that fails rolls back the ones before it. Their
  jobs and broadcasts wait for the commit, so a rolled-back save queues and
  sends nothing. The first command's refusal holds the person's row
  `FOR KEY SHARE` until the save commits: an erase, or a change to the
  person's email, waits for it; a name or manager change doesn't. A save that
  decides a staged suggestion takes the person's row and then the item's
  suggestion lock before it reads the suggestions, in the same order as the
  placement job. Another write to the
  person's stream that lands between the save's reads and one of its appends
  rolls the save back with "Another change for this person landed while
  you were saving", as does a deadlock. A write that arrives
  after the save's first append waits for the save to commit, then fails on
  its own surface ([#624](https://github.com/espaliahq/espalia/issues/624)).
- **Notification hook.** `SuggestPlacementsJob#after_generate(item)` runs
  after each stored set and is empty; a placement notifier would hook in
  there.
- **Eval before widening.** `bin/rails "evidence:suggestions:eval[<tenant slug>]"`
  scores the current `PlacementPrompt::VERSION` against thirty invented,
  hand-placed items in `test/fixtures/files/evidence_suggestions/` (cell match
  for the top and any suggestion, valence match on hit cells, precision, and
  feedback the framework doesn't cover left alone), through the model that
  tenant has configured: its adapter and effort, names replaced, so a gateway
  model is scored the way it will answer. `MODEL=…` tries another model id on
  the same endpoint; a `typesafe_jev` tenant is scored through Jev. The
  tenant is only read. `SUGGESTION_MODEL=baseline`
  scores a word-overlap baseline with no tenant and no call. Bump `VERSION`
  whenever the instructions, framework text or schema change, and rerun.

## Requesting evidence (cell-scoped)

A manager (or the assessee, or an active rating delegate, or a tenant admin —
`EvidenceRequestPolicy#request?`) can **ask a colleague for evidence on a specific
capability × level**. The whole flow is cell-scoped: it originates from a cell and
the response lands pre-linked to it.

- **Entry point** — a per-cell **"Request"** button in the feedback / evidence
  header ([Views::Assessments::Evidence::List](../../../app/views/assessments/evidence/list.rb),
  `#request_button`), next to "Add". Gated on
  `can_request_evidence`, threaded from `AssessmentsController#viewer_can_request_evidence?`
  through the card view chain exactly like `can_create_evidence`.
- **The modal** ([Views::Evidence::RequestForm](../../../app/views/evidence/request_form.rb),
  hosted once via [RequestModalShell](../../../app/views/evidence/request_modal_shell.rb))
  carries the cell context (capability · level + behavioural expectation, via
  `CellContextResolver`), a **debounced name/email search**, the **assessee's
  org-neighbour suggestions** (manager, peers, direct reports — `Assessments::RequestCandidates`),
  a **multi-select** chip list, **one shared reason**, and an optional due date.
- **Search + suggestions** are server-rendered: the search input (debounced ~250ms by
  [request_evidence_controller.js](../../../app/javascript/controllers/request_evidence_controller.js)
  — now a thin subclass of the shared
  [person_picker_controller.js](../../../app/javascript/controllers/person_picker_controller.js),
  the reusable typeahead+chips control this picker was extracted into; the
  calibration participant picker reuses it via
  [Views::Shared::PersonPicker](../../../app/views/shared/person_picker.rb))
  repoints the `#request-candidates` frame
  ([RequestCandidatesFrame](../../../app/views/evidence/request_candidates_frame.rb));
  selection is client-side (chips + `requestee_ids[]` hidden inputs). People with a
  **pending request on the cell that the asker may read** (`EvidenceRequest.visible_to`,
  the rule behind `EvidenceRequestPolicy#show?`) **are greyed "Asked"** and can't be
  re-selected. A request the asker may not read greys no one, so the form never shows
  it exists; the second ask goes out alongside it. The calibration request refuses on
  the same rule, so a facilitator who may not read another pending request on the cell
  asks in parallel, and the requestee can then hold two asks on it.
  The **assessee themselves is a valid recipient** (surfaced as the first
  suggestion, relation `assessee`) — a manager can nudge their report for more
  evidence; only the **requester** (you) is excluded (asking yourself is
  meaningless). The aggregate + operation enforce the same "not yourself" rule.
- **Two render endpoints** (`EvidenceRequestsController#modal` / `#candidates`,
  assignment-scoped, `EvidenceRequestPolicy#request?`-authorized) feed the lazy modal
  frame and the typeahead frame.
- **Multi-send** — `POST /evidence_requests` loops the single-recipient
  `Operations::Assessments::RequestEvidence` once per `requestee_ids[]` entry (shared
  message + due), flashing a per-batch summary ("Sent to N people · Skipped M"). MCP
  parity is preserved — the op is unchanged; multi-send is a web convenience.
- **Visibility is disclosed to the requestee** before they write a word. The open
  incoming request in its thread says "Your response is added to X's assessment. X,
  their managers or their delegates and workspace admins can read it", and the respond
  modal says "Your feedback will be added to X's assessment. X, their managers or their
  delegates and workspace admins can read it" (the `EvidencePolicy` view rules). Skipped
  when the requestee IS the assessee. The thread composer ("Not a private chat. When you
  give feedback, the person it's about, …") and the Slack feedback modal ("Your feedback
  is added to their assessment. The person, …") carry the same sentence. Keep the copy
  in these surfaces (`ConversationMessage#respond_actions`, `ModalForm#visibility_note`,
  `ConversationThread#composer`, `Slack::FeedbackModal`) in step with the policy if view
  rules ever change.

**Two modal overlays, one `modal` controller.** The assessment screen now hosts both
the evidence modal and the request modal under the wrapper's single `modal`
controller, so **every** evidence/request trigger names its overlay via
`data-modal-target-id` (`evidence-modal-overlay` / `evidence-request-modal-overlay`) —
framework-explorer Hard-Won Lesson 19.

### Reminders and nudges on open requests

An unanswered request doesn't rely on the requestee's memory:

- **Automatic reminders** — the hourly `EvidenceRequestReminderSweepJob` emits
  `EvidenceRequestReminderSent` (kinds `no_response` after 7 quiet days /
  `due_soon` 2 days before the optional due date, whichever comes first; each
  automatic kind at most once, aggregate-guarded). Timing policy — incl. the
  24h floor, 3-day gap, and 30-day rollout cap — lives on
  [`EvidenceRequest`](../../../app/read_models/evidence_request.rb); events carry
  `acting_via: "system"` provenance.
- **Manual nudges** — the requester (or a tenant admin) can chase an open
  request via `Operations::Assessments::NudgeEvidenceRequest`
  (`POST /evidence_requests/:id/nudge` on the web,
  `assessments_nudge_evidence_request` over MCP), repeatable once
  `EvidenceRequest::NUDGE_GAP` (2 days) has passed since the last reminder of
  any kind. Automatic reminders and manual nudges share one clock — a nudge
  defers the sweep and vice versa.
- **Delivery** rides the notification chain: `evidence_request_reminder`
  Noticed type (in-app + Slack default, email deferred) with kind-aware copy;
  the manual copy names the nudger. The async handler drops the nudge if the
  request resolved before the job ran.
- **History** — every reminder is appended to the projected
  `reminder_history` (kind, at, by_id) and stamps `last_reminded_at`, both
  replay-safe. Every open request in a thread shows its history, and "Needs you"
  and "Waiting on others" sort stalest first (`least_recently_touched`).

**Resolution notifications carry the response.** The requester's "answered" /
"declined" notification (in-app + Slack) quotes the response itself — the
evidence content, or the decline reason — excerpted at
`ApplicationNotifier::EXCERPT_LIMIT` (280 chars, shared `quoted_excerpt`
helper) so the Slack DM reads the feedback without a round trip to the page;
the deep link (`EvidenceRequest.hub_path`, `/evidence/requests/<id>`) still
lands on the request in its thread for the full text.

### Assessment-cycle feedback reporting

The cycle's **Feedback & evidence** report counts feedback provision separately
from request workflow:

- `feedback_provided` is every unique active `EvidenceItem` attributed to the
  cycle, including proactive feedback. Multiple `EvidenceLink` rows never
  multiply the count.
- `provided_by_request` is the subset recorded in response to a cycle request;
  proactive feedback is the remainder, exposed by the compatibility field
  `provided_unsolicited = feedback_provided - provided_by_request`.
- Withdrawn items are excluded from active provision and reported separately.
- A relink, migration, or valence change never changes the item's original
  cycle. Prior-cycle evidence reused in this cycle is not newly provided.
- If existing evidence fulfils a new request, the request is fulfilled but the
  item is not counted as new feedback.
- Active feedback is also grouped by immutable provider-to-recipient direction:
  manager → report, peer → peer, or report → manager. Self feedback is separate
  and requested versus proactive remains an orthogonal split.
- Active feedback is also split by origin: `external_reference.system`, with
  none meaning Espalia. The report shows "Of which via Chip: N" under the
  provided tile when any item came from another system, and the MCP payload
  carries `by_origin`. Origin does not change what "requested" means: that is
  still an Espalia evidence request.

`EvidenceRequested` and `EvidenceRecorded` carry nullable `cycle_id`. Direct
feedback and requests use the PersonDevelopment aggregate's current cycle; a
response explicitly inherits its request's cycle so a late response remains
with the original cycle after close. The projections copy this value without a
`CODE_VERSION` bump. Historical null rows are inferred at report time only when
one enrollment window matches; ambiguous records stay unattributed.

New `EvidenceRecorded` events also carry nullable `feedback_direction`, captured
from the provider and recipient's relationship at write time. Historical
`source: manager` and `source: self` rows retain exact manager → report and self
classification. Historical `source: peer` rows cannot be split reliably, so the
report labels them `Peer → peer or report → manager (historical)` and omits that
row once its count reaches zero. Replays leave the new column null for old
events, so this additive field also needs no projection `CODE_VERSION` bump.

The report is aggregate-only: no contributor identity, content, evidence title,
or individual request row. Managers see their `Person#all_reports` subtree;
admins/HR see the whole cycle and can switch to My org. Web and MCP share
`Operations::Reporting::EvidenceCoverage`.

Either surface can narrow the report to **one calendar month** of the cycle
(`month: "YYYY-MM"` over MCP; a Month select + Apply on the web — a plain GET
form, deliberately not submit-on-change). The month counts feedback by
`recorded_at` and requests by `requested_at`, inside the cycle attribution
above; request statuses stay current, so the two card families use different
windows (see [reporting.md §4.9](../../architecture/reporting.md)). Boundaries are
UTC (`Time.zone`) until tenants carry a zone. `Reporting::CycleMonth` owns the
key format, the label, and the months list that both the select and the MCP
payload's `available_months` render.

**"View in assessment"**: every placed item in a thread deep-links to its
**first active linkage** (`?capability=` + `?level_ordinal=`, which focuses and
scrolls the card), so the feedback can be read in situ. The controller renders
it only when `AssessmentPolicy#show?` admits the viewer, so a peer who gave
feedback on a colleague's assessment gets no dead link.

**Decline stays out of the way of the reply.** On an incoming request, "Decline"
is a secondary button beside the primary "Respond" button, and it opens its own modal with a labelled, multi-line reason field and
a note that the requester will see it. An always-open reason box under the
reply button read as the reply box: a requestee wrote their feedback into it. The reply itself is
written only in the evidence modal.

## Comment notifications

Every posted assessment comment — cell thread or evidence-linkage thread —
notifies the conversation's other parties via
[`PersonDevelopment::AsyncHandlers::CommentNotifier`](../../../app/contexts/person_development/async_handlers/comment_notifier.rb)
(async RES handler on `CommentPosted`; NOT a projection — replaying would
re-send). Three rules, deduped, the author always excluded, one notification
per recipient per comment (a recipient matching several rules gets the most
specific — reply beats the generic kinds):

| Rule | Recipient | `NotificationType` |
|---|---|---|
| Reply | The parent comment's author | `comment_reply` |
| Comment by anyone ≠ assessee | The assessee | `assessment_commented` |
| Comment by the assessee | The **recorded reporting manager** (live `Person.manager_id` fallback only while none was ever recorded) **+ active rating delegates** | `team_assessment_commented` |

Edits and deletes stay silent (the thread shows them). Skip-level ancestors
and tenant admins can read threads but get no pings — observers, not parties.
Recipients are by construction inside the comment-visibility set; the peer
evidence author is excluded from linkage threads upstream, so no leak is
possible. Bodies use `quoted_excerpt` with a context line ("«evidence
author»'s feedback · «Capability» · L«n»"); the deep link carries the
existing `?capability=` + `?level_ordinal=` focus params, and one URL serves
both parties (the show route renders per-viewer context).

**Delivery is in-app-first everywhere**: external channels (Slack) fire only
if the recipient hasn't read the in-app copy within
`ApplicationNotifier::ESCALATION_DELAY` (1 minute) — the smart-escalation
rules in [`ApplicationNotifier`](../../../app/notifiers/application_notifier.rb),
shared by every notification type. The **first Slack DM a user ever
receives** carries a one-time footer disclosing this model and linking
`/settings/notifications` (a persisted fact —
`User#external_notifications_disclosed_at`, marked only after a successful
post — see [`SlackDeliveryMethod`](../../../app/notifiers/slack_delivery_method.rb));
the notification bell's dropdown links the same page persistently via a gear
icon.

## Also in a peer system

When a peer feedback system (Chip) acknowledges that it imported one of our items through the [feedback exchange](../feedback-exchange.md), the evidence card wears an **Also in Chip** chip beside the type label, linking to the peer's own copy in a new tab. It is read from `feedback_exchange_acks` through the transient `EvidenceItem#exchange_acks`, filled by `EvidenceItem.load_exchange_acks` in the matrix builder and in the single-cell evidence controller (one query for the page). An address that is not http(s), or an ack without one, renders as a plain chip with no link. Nothing about the item changes: the ack only says where else it lives.
