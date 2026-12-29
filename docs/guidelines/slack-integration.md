# Slack Integration

> Read this when: touching anything under `app/integrations/slack/`,
> `app/controllers/slack/`, the Slack delivery method, the app manifest, or
> a feature that reaches people in Slack. The architecture background is in
> [docs/architecture/integrations.md](../architecture/integrations.md).

## Two directions, one app

**Outbound** is notifications: `SlackDeliveryMethod` DMs a Noticed
notification to its recipient over the tenant's workspace, after the in-app
copy has had its minute to be read ([assessments/evidence.md → Comment
notifications](assessments/evidence.md)). **Inbound** is the feedback modal: the
`/espalia feedback` slash command and the "Feedback on this message"
shortcut open it, and its submission records evidence as the Slack user.

The app is installed per tenant (`Tenant#connect_slack!` keeps the bot token
and the workspace's `slack_team_id`), with app-level credentials from
`Slack.oauth_config`. The manifest in `app/integrations/slack/manifest.yml`
is the source of truth for scopes, the command, the shortcut and the request
URLs; `Slack::BOT_SCOPES` must match it, since the install grants what that
list says, not what the manifest says.

## Rolling out a manifest change

The manifest in the repo does nothing until it is applied to the Slack app
in Slack's own settings. Two kinds of change, and they cost different things:

- **Config** (a slash command, a shortcut, a request URL, an event
  subscription that needs no new scope) takes effect for every connected
  workspace the moment the manifest is saved. No reinstall.
- **A new bot scope** reaches a workspace only when that workspace
  re-authorises the app: an installed token never gains scopes. `commands`
  and `im:history` were pre-granted for exactly this reason, so a workspace
  connected after that grant is already covered; one connected before it
  must reconnect.

The steps, for whoever holds the Espalia Slack app:

1. Open [api.slack.com/apps](https://api.slack.com/apps) and pick
   **Espalia** (or whatever your deployment's app is called). Under
   **Features → App Manifest**, replace the YAML with
   `app/integrations/slack/manifest.yml` — swapping its `espalia.example`
   request URLs for your deployment's host, and the app and command names
   for your product's if it has its own — and save. Slack diffs the two and
   lists what changes; request URLs are validated on save (the Events API URL
   is challenge-verified, which `Slack::EventsController` answers). The
   format is documented in the
   [manifest reference](https://docs.slack.dev/reference/app-manifest).
2. Check the surfaces the manifest declares landed: **Features → Slash
   Commands** shows `/espalia` pointing at `/slack/commands`
   ([slash commands](https://docs.slack.dev/interactivity/implementing-slash-commands));
   **Features → Interactivity & Shortcuts** shows the request URL and the
   options load URL both at `/slack/interactions`, and the message shortcut
   "Feedback on this message"
   ([shortcuts](https://docs.slack.dev/interactivity/implementing-shortcuts)).
3. Compare **Features → OAuth & Permissions → Bot Token Scopes** with
   `Slack::BOT_SCOPES`. The install grants that constant, not the manifest,
   so the two must agree ([scopes reference](https://docs.slack.dev/reference/scopes)).
4. If a scope was added, or a workspace was connected before `commands` was
   granted, reconnect that workspace from Espalia: **Integrations → Slack →
   Disconnect**, then **Connect Slack**. The OAuth flow asks for
   `Slack::BOT_SCOPES` afresh and stores the new token; a reconnect also
   clears cached Slack ids, which re-resolve by email on next contact.
   What a missing scope looks like depends on which one. Without `commands`,
   Slack never sends `/espalia` to Espalia, so the command does not exist in
   that workspace. Without a scope Espalia calls with (`users:read` to
   resolve the person, `chat:write` to DM them), Slack answers `missing_scope`:
   the command logs `[slack] command failed` and replies "Espalia couldn't
   open the form just now", and a DM is dropped with `[slack] dm skipped` in
   the log. `views.open` itself needs no scope.
5. Prove it in the workspace: `/espalia feedback` opens the modal, the
   message shortcut appears in a message's **More actions** menu, and a
   submission DMs a confirmation. The signing secret in Rails credentials
   must be the app's current one (**Settings → Basic Information → App
   Credentials**), or every inbound request is refused with 401.

## Inbound requests

Three session-less endpoints, all authenticated by the request **signature**
(`SlackSignedRequest`, over `request.raw_post` — never re-serialised params)
and none under Devise or CSRF:

| Endpoint | Controller | Answers |
|---|---|---|
| `POST /slack/events` | `Slack::EventsController` | the `url_verification` challenge; real events are acked and dropped until a reply handler exists |
| `POST /slack/commands` | `Slack::CommandsController` | `/espalia feedback [text]` — opens the modal; anything else, usage |
| `POST /slack/interactions` | `Slack::InteractionsController` | the modal's recipient typeahead (`block_suggestion`), its submission (`view_submission`), the message shortcut (`message_action`) |

**Who is asking** is `Slack::Identity.resolve(team_id:, slack_user_id:)`:
the tenant by `slack_team_id`, then the membership by the id cached on
`TenantUser.slack_user_id` or by the email Slack holds (`users.info`), caching
the id on the way through — the same column the outbound delivery fills, so
both directions agree. Three outcomes, each with its own answer:

- a **member** acts now, through an `AuthorizationContext` built the way the
  MCP server builds one, with `AuditMetadata.with(acting_via: :slack)`;
- a **Person with no account** (HRIS-imported, never signed in) gets the
  modal too; their submission becomes a `FeedbackDraft` and they are DM'd
  its link (below);
- anyone else is told no account matches their Slack email.

**A miss is remembered for 15 minutes** (`Slack::Identity::MISS_WINDOW`), in
`Rails.cache`, under a keyed digest of the Slack user id. It holds only the
time of the miss, no email: the cache store does not purge an entry at its
expiry. Inside the window that user's events
skip `users.info`, unless the tenant row (a reconnect included) or any person,
membership or member's account has changed since. Then the miss is dropped
and the user resolves on a fresh lookup, so a joiner never waits. The check
reads `updated_at`, and a miss is dated a minute before its lookup, so two
changes still wait out the window: one in a transaction that commits more
than a minute after it wrote the row, and one written without timestamps
(`update_columns`, `update_all`). So does a change made on the Slack side,
such as a new email.

**Three seconds.** Slack discards a `trigger_id` after three seconds and
expects the HTTP answer in the same window, so the command and shortcut
handlers resolve the identity and call `views.open` and nothing else; the
work happens on submission, and every DM goes through `Slack::DmJob` so two
slow Slack calls never hold a submission open long enough for Slack to retry
it. A slash command's error is the JSON response itself (`response_type:
ephemeral`); a shortcut's goes by DM.

**Once per signed request.** The verifier's five-minute window would let a
retried or captured request reach the write twice; `SlackSignedRequest`
claims each signature in the cache for that window and answers a repeat with
an empty 200.

## The feedback modal

`Slack::FeedbackModal` builds the view and reads the submission, so the block
ids written are the ones read. Recipient is an `external_select` fed by
`Assessments::FeedbackRecipients` (the same directory as the web and MCP);
content, type, and an optional capability with its valence. **A capability
alone means the recipient's current level** — a phone-sized modal has no room
for a level ladder, and leaving it blank records the item unplaced for the
recipient or their manager to place, exactly as on the web
([assessments/evidence.md → Proactive feedback](assessments/evidence.md)). The capability list
is the first framework's, capped at Slack's 100 options; a cell the
recipient's role has no expectation at comes back as a form error, not a
failed write. The message shortcut prefills the text and keeps the message's
permalink as the external reference (`system: "slack"`).

`Slack::Feedback` holds what the two controllers share: opening the modal,
`Operations::Assessments::RecordEvidence` as the giver, the draft path, and
the DMs that close each loop (a confirmation to the giver; the link to a
first-timer).

## First sign-in: the draft and its link

A Person without an account cannot write. `Slack::Feedback.draft` keeps the
submission as a `FeedbackDraft` — bound to the author's email, 14 days,
consumed once — and DMs `/evidence/drafts/<token>`. Devise stores that path
on the way to sign-in, so after signing in (Google sign-in provisions the
account for an HRIS Person) `Evidence::DraftsController` checks the email,
sets the tenant and sends them to the hub with `?draft=`, where the
`evidence-hub` controller opens the modal straight on the recipient's form,
filled from the draft; saving consumes it. The capability is not kept — the
web form offers the full picker. Pinned end to end by
`test/integration/slack_draft_deep_link_test.rb` and a system test.

## Testing

`test/support/slack_fixture.rb` gives a connected tenant, three people (a
member, a recipient, a never-signed-in Person) and `FakeClient`, a recording
double for `Slack::Client` with the lookups the identity resolution and the
DMs need; `with_fake_slack` stubs the client for a block and
`signed_slack_headers` signs a raw body with the test secret. Sign bodies
exactly as Slack does — a form-encoded payload is signed as sent, not as
parsed.

## Gotchas

- **Phlex and Block Kit both escape**: build blocks as hashes and let the
  client serialise; never interpolate user text into JSON strings.
- **`should_escape: false` on the command** keeps `@mentions` as plain text
  in `text`; the modal does not parse them — the recipient is chosen in the
  modal, deliberately, so the write always has an assignment.
- **A reconnect clears cached Slack ids** (`Tenant#connect_slack!`), so a
  workspace change re-resolves everyone by email on next contact.
- **A notification that copies a person's name carries their id beside it**
  (`author_name` with `author_id`, `skipped_names` with `skipped_ids`), and
  the pair goes in `OrgGraph::Forgetting::NAME_PARAMS`, or `NAME_LIST_PARAMS`
  for a list of names beside a list of ids. Forgetting a leaver
  clears the name wherever the id is theirs; without the id it can only match
  the name, and a namesake loses theirs too (story 8.2).
