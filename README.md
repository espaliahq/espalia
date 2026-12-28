# Espalia

Espalia is an open-source, multi-tenant, AI-native platform for career growth
frameworks and continuous performance — and, over time, for capability-based
team planning built on the same foundations. Organisations define their career
paths (role families, roles, levels, capabilities, behavioural expectations)
and run the whole rhythm on them: continuous feedback and evidence,
self-assessments, manager alignment conversations and growth planning.

It exists because the alternatives go stale. A framework kept in a spreadsheet
gets opened twice a year at review time and stops shaping anything in between;
the review that follows is a "big bang" built from memory. Espalia keeps the
expectations, the feedback, the evidence and the conversations in one place,
all year round.

The name comes from *espalier*: a plant trained up a frame, tier by tier.

The platform embodies a simple philosophy: performance is multi-dimensional,
and culture is the sum of consistently demonstrated behaviours. A career path
is three things at once — a cultural blueprint (what behaviours to reward), a
performance map (what good looks like at each level) and a development roadmap
(how to grow within or across roles).

AI-native is a concrete claim here: the same operations that power the web UI
are exposed over the [Model Context Protocol](https://modelcontextprotocol.io)
(MCP), so an AI assistant can author frameworks, collect evidence from
wherever the work happened and prepare assessments on a person's behalf.
Review prep becomes an afternoon of judgement instead of a weekend of
archaeology.

![The framework explorer](docs/screenshots/framework-explorer.png)

*The framework explorer: what each capability looks like at every level, for
the roles you choose to see.*

Every screenshot in this README shows **Null Island Systems**, the fictional
tenant that `bin/setup` seeds — the people, ratings and suggestions are all
invented. Its navbar reads "Null Island Systems Ladder" because the demo
tenant brands its own instance: the product name is a tenant setting.

## What it does

- **Framework authoring** — roles, levels, capabilities and behavioural
  expectations, edited collaboratively with inline suggested edits (Google
  Docs style, in the app or over MCP), versioned with draft/publish semantics,
  and migrated safely when the framework's shape changes. The full history is
  event-sourced.
- **Assessments** — self-ratings and manager ratings against the framework,
  alignment conversations that formalise agreement, and assessment cycles that
  run a cohort through the process with progress tracking.
- **Evidence** — collected continuously, linked to capabilities, requested
  from peers, and carried across framework versions. An assistant can bring
  it in from chat threads, pull requests and meeting notes, so reviews rest
  on receipts rather than recollection.
- **AI-suggested placement** — feedback rarely arrives labelled with
  capabilities. Off by default: a tenant switches it on and brings its own
  model, and Espalia then reads each new piece of feedback and suggests
  placements where it finds a fit — which capability and level, and whether
  it shows the capability demonstrated or a growth area. Nothing is applied
  silently: each suggestion waits for a person, or
  an assistant acting with their permissions, to accept or dismiss it.
- **Growth planning** — focus areas, growth plans and check-ins on each
  person's development stream.
- **Calibration** — sessions that put ratings side by side and capture notes,
  flags and revisit requests.
- **Reporting** — capability attainment, evidence coverage, cycle cohort
  views and promotion-readiness signals.
- **MCP server** — OAuth-gated, so an assistant acts with the person's own
  permissions and nothing more. Importing an existing framework via MCP is
  the documented onboarding path: [docs/import-your-framework.md](docs/import-your-framework.md).
- **Integrations** — HRIS sync (HiBob today; adapter pattern for others),
  Slack notifications and feedback capture, a signed feedback exchange with
  peer systems, and optional AI assistance. All credentials are tenant-level,
  entered through the UI and encrypted at rest.

## A look around

![The assessment view](docs/screenshots/assessment.png)

*An assessment scores each capability against the person's level, names what
blocks the level, and keeps the self and manager perspectives side by side. The
capability radar shows the person's shape at a glance.*

![A manager's feedback thread for one report](docs/screenshots/feedback.png)

*Feedback about a person collects in one thread. Each piece names the
capability and level it speaks to, and whether it shows the capability or a
growth area. A manager can ask a peer for more and see when they answer.*

![The suggested-edits review queue](docs/screenshots/suggested-edits.png)

*Frameworks are edited collaboratively: collaborators suggest edits inline,
and reviewers apply them tier by tier — examples lightly, canonical
expectations with more care.*

![Cohort progress for an assessment cycle](docs/screenshots/cycle-progress.png)

*An assessment cycle tracks its cohort from self-assessment through manager
assessment to alignment, without exposing anyone's ratings early.*

![Capability divergence in a calibration session](docs/screenshots/calibration.png)

*Calibration lines managers up capability by capability. Each dot is one
manager's average rating, and a flag marks disagreement that survives each
manager's usual leniency, which often means the expectation itself is
unclear.*

## Technology

Rails 8 on PostgreSQL, with [RailsEventStore](https://railseventstore.org)
for the event-sourced domains, Hotwire (Turbo + Stimulus with import maps),
Phlex views and components, TailwindCSS v4, Solid Queue/Cache/Cable, Devise
and Pundit. No Node.js dependency.

[AGENTS.md](AGENTS.md) holds the architecture overview and the engineering
conventions; [docs/](docs/) holds the design documents and per-layer guides.

## Getting started

Requires Ruby (see [.ruby-version](.ruby-version)) and PostgreSQL — or use
the included devcontainer, which provides both plus a browser for system
tests.

```bash
bin/setup   # dependencies, database, seeds
bin/dev     # http://localhost:6600
```

Seeding creates **Null Island Systems**, a fictional example tenant with a
published engineering + product framework, an org chart, an assessment cycle
in flight, evidence and suggested edits — enough to explore every feature. In
development you can sign in as the seeded admin (`admin@example.com`) or as
seeded people like `marisol@nullisland.example` (manager) and
`theo@nullisland.example` (engineer) — the development password is
`password123` throughout.

To bring in your organisation's real framework, follow
[docs/import-your-framework.md](docs/import-your-framework.md).

```bash
bin/rails test                   # the suite
bin/rails development:precommit  # lint + security + full suite; the PR gate
```

## Deployment

Espalia runs standalone: the Rails app, PostgreSQL and Solid Queue — no other
services required. A [render.yaml](render.yaml) blueprint is included for
[Render](https://render.com); any host that runs Rails and Postgres works.
A tenant can sign in at its own domain or subdomain: set it under **Tenant
admin → Theme**, point its DNS at the instance and add the domain to your
host's TLS. Requests arriving on it carry that tenant's branding and scope
the session to it. If Google sign-in is configured, also register the custom
domain's callback (`https://<domain>/users/auth/google_oauth2/callback`) as
an authorised redirect URI in the Google Cloud console, or the Google button
fails on that domain.

Bootstrap the first admin with `SEED_ADMIN_EMAIL` / `SEED_ADMIN_PASSWORD` —
seeds run automatically when the database is first created, so on an existing
database run `bin/rails db:seed` with those set. Or create one directly with
`EMAIL=you@example.com bin/rails admin:create` — that task also reads
`PASSWORD` from the environment when it creates a new user, so export it
rather than typing it into the command line. Configure integrations per
tenant through the UI once signed in.

The lines Espalia logs about an error name its class and the ids of the
records involved, followed by the error's message. So do the lines Rails and
Solid Queue write for an unhandled request error, an error a controller
rescues, a failed mail delivery, a failed, retried or discarded job, and a
queue error. Live updates name a failed command or channel action by its
error's class and the account's id. They quote nothing the browser sent
beyond an error's own message, which stops at 300 characters. The lines Puma
writes about a failed request name an error the same way and never quote
the request: a malformed request's line names the kind of fault, whatever
`LOG_ERROR_MESSAGES` says. A failed job
keeps its cleaned backtrace, which holds file paths, line numbers and method
names. A message can include values from the record
that failed, such as an email address in a database uniqueness error. Set
`LOG_ERROR_MESSAGES` to any value other than `true` to leave the message out
of all those lines; it is read at boot, and the log says at boot whether
messages are on. A rake task that fails prints its error's class and where
it was raised; while messages are on, it adds the message as Ruby shows it,
with any "Did you mean?" suggestion, and indents each line after the first
so a message can't pass for a line of its own. While they are
off, a refusal such as a running sync, a tenant already cut over or a plan
that changed since its dry run still says what was refused, in a fixed line
that names no one. While they are off, a recurring task's enqueue line leaves
out its error entirely, class included. At the debug level, Rails also logs
each mail it sends in full, recipients included.

## Theming

An organisation's admin picks a theme under **Tenant admin → Theme**:

- **Default**, the standard look.
- **Bento**, a complete preset with its own colours and font.
- **Custom**, Default with the organisation's own brand colour, navbar colour
  and font. Each colour has a light and a dark value, and the platform picks
  the text that goes on it, so it always stays readable.

Each person chooses Auto, Light or Dark under **Appearance** in the user menu.

To build a screen, start with
[the component catalogue](app/components/README.md); to build or change
anything with colour, read
[the theming guide](docs/guidelines/theming.md).

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md). Security reports go to
**security@espalia.app**, not the issue tracker — see
[SECURITY.md](SECURITY.md).

## History and license

Espalia began life as **GrowthOS**, the internal growth platform at
[me&u](https://www.meandu.com); the product name is a tenant setting, so a
deployment can keep its own. MIT-licensed — see [LICENSE](LICENSE).
The Espalia name and mark are trademarked separately and not granted by the
license.
