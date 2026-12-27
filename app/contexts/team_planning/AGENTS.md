Read the following guidelines before working in this directory:

@../../../docs/guidelines/event-sourcing.md

## What Team Planning commits to

Each line holds in the code today; break one only with a design change. The link goes to where the rule is argued.

- A plan is one stream with its scenarios inside; it holds a base date, never a copy of the Org Graph ([the plan stream](../../../docs/team-planning/team-planning-design.md#the-plan-stream)).
- A descendant sees an ancestor's edit at read time; no event is written to carry it down ([propagation](../../../docs/team-planning/team-planning-design.md#propagation-is-a-projection-never-an-event)).
- A change records one subject's end state for one facet, never a step from its parent's state ([events](../../../docs/team-planning/team-planning-design.md#events)).
- A new change kind subclasses `Events::Change`; the aggregate, apply strategy and resolver need no edit ([adding a change kind](../../../docs/team-planning/team-planning-design.md#adding-a-change-kind)).
- A check that needs a projection goes in the operation's `set_change!` block, never in the aggregate ([adding a change kind](../../../docs/team-planning/team-planning-design.md#adding-a-change-kind)).
- A tracked change's status is read against the Org Graph each time and never stored, and a plan-only or outside change is never compared; only a conflict a rebase carries forward rests on an event, `PlanRebased` ([status](../../../docs/team-planning/team-planning-design.md#status-is-derived-never-stored)).
- A person's pay, corrected level or FTE, planned level, capacity, and a note on a change to them seal under their key; other sealed fields seal under the plan's; the aggregate never decides on a sealed value ([plan-held data](../../../docs/team-planning/team-planning-design.md#plan-held-data)).
- A planned departure, a placement and a reporting line are stored in clear and hold the person by reference only ([assignments](../../../docs/team-planning/team-planning-design.md#assignments-as-built), [reporting lines](../../../docs/team-planning/team-planning-design.md#reporting-lines-as-built), [departures](../../../docs/team-planning/team-planning-design.md#departures-as-built)).
- The repository locks a plan from load to store, so two writes never race ([two people editing](../../../docs/team-planning/team-planning-design.md#two-people-editing-at-once)).
- A new command calls `ensure_open!`; a pricing read takes its inputs only through `TeamPlanning::PricingInputs` ([archiving](../../../docs/team-planning/team-planning-design.md#archiving-as-built)).
- Every pay read or write asks `PlanPolicy#see_pay?`, and the last reachable holder can't withdraw or leave ([the see-pay right](../../../docs/team-planning/team-planning-design.md#the-see-pay-right-as-built)).
- Someone outside a plan gets "No such plan", never a refusal that shows it exists; a tenant admin sees only frozen plans and a locked-out plan's see-pay recovery ([the see-pay right](../../../docs/team-planning/team-planning-design.md#the-see-pay-right-as-built)).
- A rebase only moves the base forward, and undo never reverses one ([updating to today](../../../docs/team-planning/team-planning-design.md#updating-to-today)).
