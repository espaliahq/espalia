Read the following guidelines before working in this directory:

@../../../docs/guidelines/event-sourcing.md

## What the Org Graph commits to

Each line holds in the code today; break one only with a design change. The link goes to where the rule is argued.

- An aggregate's `on` handlers read the event alone: no clock, database, config or projection ([event-sourcing](../../../docs/guidelines/event-sourcing.md#aggregate-on-handlers-read-the-event-alone)).
- Each writer the rebuild runbook lists refuses while a projection it plans from rebuilds, through `ProjectionVersion.unless_rebuilding`; a new one joins the list ([rebuild runbook](../../../docs/runbooks/projection-rebuild.md#writes-that-refuse-during-a-rebuild)).
- A refusal that must agree with History, such as a corrected return's, folds through History's own functions, never a copy of its rule ([how the sync writes](../../../docs/team-planning/org-graph-design.md#how-the-sync-writes)).
- A change back that dated History can't undo exactly is refused, never written ([what changed in a unit](../../../docs/team-planning/org-graph-design.md#what-changed-in-a-unit)).
- A typed date is refused or kept; a date the Org Graph records instead goes back to the caller ([how the sync writes](../../../docs/team-planning/org-graph-design.md#how-the-sync-writes)).
- Every marked leaving passes `ensure_leaving_date!`; a sync's new leaving before the latest return takes the sync's day, and its correction to a date before that return is ignored ([how the sync writes](../../../docs/team-planning/org-graph-design.md#how-the-sync-writes)).
- A marking checks the caller's right over the person before any refusal reveals one of their dates ([how the sync writes](../../../docs/team-planning/org-graph-design.md#how-the-sync-writes)).
- A row's write guard asks the same question whose change clears that row ([HRIS conventions](../../../docs/guidelines/hris-integration.md#key-conventions)).
- A sync run the stored settings no longer drive writes nothing to the leavings hold or a confirmation ([HRIS conventions](../../../docs/guidelines/hris-integration.md#key-conventions)).
- Events hold a person by reference only: no name, email or external id ([three kinds of fact](../../../docs/team-planning/org-graph-design.md#three-kinds-of-fact)).
- A change back takes the structure lock, then each person's in id order, before any check; every command checks the actor's rights again under its lock ([what changed in a unit](../../../docs/team-planning/org-graph-design.md#what-changed-in-a-unit)).
- The check of who supplies a membership reads the person's stream, never `org_memberships`, which a rebuild empties ([applying a change](../../../docs/team-planning/org-graph-design.md#applying-a-change-r6)).
- A person command is refused unless its provider holds the fact it writes ([applying a change](../../../docs/team-planning/org-graph-design.md#applying-a-change-r6)).
- When a change means replay would write different rows, set the projection's `CODE_VERSION` one above main's after merging main, or its rebuild never runs, unless a predeploy reconcile that meets the bump rules stands in; a change that replays to the same rows keeps it ([event-sourcing](../../../docs/guidelines/event-sourcing.md#code_version-bump-rules)).
