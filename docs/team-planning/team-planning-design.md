# Team Planning — data design

> Status: partly built, in `app/contexts/team_planning/`. A section headed *as built*
> describes the code. The rest is design, built in part: a part marked not built is
> design only, and an unmarked part may be too, so check the code before relying on it.
> *Approval and carrying a plan out* and *Kept possible, not built* are design throughout.
> [The index](README.md) lists the companion designs, the mockups and the plan.
>
> Read [the module description](team-planning.md) first: it says what a planner
> can do. This page says how the data is held. It depends on two other designs:
> [the Org Graph](org-graph-design.md) and
> [shreddable event fields](shreddable-fields-design.md).

## The shape in one paragraph

A plan is one event-sourced aggregate with one stream. Scenarios live inside it. Every
change records an end state for one subject in one scenario. What a scenario looks like
is never stored: it is resolved by reading the Org Graph, then the plan's changes down the
scenario chain. The plan never contains the Org Graph. It holds a pointer to it.

## What Team Planning requires of the Org Graph

Planning cannot be built before these exist. They are numbered so the Org Graph's design can
answer each one, and so we can see the smallest record that unblocks planning.

| # | Requirement |
|---|---|
| R1 | A stable id per person. Identifiers (name, email) are held apart from events. |
| R2 | Roster facts with history: active or left with dates, title, level, manager, cost centre, country, FTE and employment type. |
| R3 | Units and membership: nested units in tenant-named levels, and a person's membership of a unit with an allocation. Units keep their identity through a rename or a move, and a split or merge can be stated. |
| R4 | Reading R2 and R3 as of a date, and listing what changed between two dates. |
| R5 | Provenance on every fact: which provider supplied it, and when it was last confirmed. |
| R6 | Applying a change to a fact Espalia holds, with an effective date and a reference to where the change came from. |
| R7 | Forgetting a person, announced as an event that projections can act on. |

Not required for a first version: reasons for a change, pay from an integration,
positions from an applicant tracking system, and mapping an HRIS team by hand onto a unit
Espalia already holds.

The budget is not asked of the Org Graph. See *The headcount budget*.

R4 is the expensive one. A plan stands on the Org Graph as of a date, and must be able
to say what moved since.

## The plan stream

`tenant-{id}/Plan-{plan_id}`, named through `EventStreamNaming` like every other stream.

Scenarios are entities inside the plan, not streams of their own. Forking, re-parenting
and removing a scenario are then checked in one aggregate, and one history covers the
whole plan.

### Scenarios as built

Story 3.1 ([#208](https://github.com/espaliahq/espalia/issues/208)) built the tree.

- The baseline is implicit. Its id is the plan's, it stands on the base date, and it has
  no period, no alternative and can't be removed.
- A `then` scenario starts the day after its parent ends. It holds its own end, and
  `ScenarioPeriodSet` moves it. The last step on a line may have no end date; *Steps with
  no end date* below has the rules.
- The first step after the baseline starts on the base date, or on a later day of its own
  ([#404](https://github.com/espaliahq/espalia/issues/404)). The days between belong to no
  step, so Today's state carries on through them. `ScenarioPeriodSet` can move that start
  too, and records both previous dates.
- An `instead` scenario covers its parent's period exactly, so an alternative of an
  alternative covers the original's.
- A parent has at most one `then` step. A second next step is an alternative to the first.
- A move that would leave a later step ending before it starts is refused, and the
  refusal names that step.
- A scenario others fork from can't be removed. Ids are never reused.
- Scenario and plan names are sealed under the plan's key
  ([#209](https://github.com/espaliahq/espalia/issues/209)), so forgetting the plan's key
  forgets them.
- `team_planning_scenarios` holds one row per scenario, with the period the tree gives it.

### Scenario dates

Changing a step's dates moves other steps: each later step starts the day after the one
before it ends, and an alternative shares its parent's period.
`team_planning_period_preview` reads that rule from the aggregate and lists every scenario
whose period would change, with its dates before and after. The web and agents read the
same list, so neither works it out again.

On the web, an editor opens the Dates page from a step's "Dates…" in the Scenarios table or
on the map, at `/planning/:id/scenarios/:scenario_id/dates`. A step that follows another
shows its start as text, linked to the step whose end sets it. A first step's start is a
field. Preview lists what moves, or says nothing else does, and Save posts the same dates.
Save and Cancel go back where the editor came from: the map with that step open, or the
Scenarios table. A refused date re-renders the page with the reason.

Forking a first step from Today offers a start date. It defaults to the base date and is
refused before it. When the first step starts later, the timeline and the Scenarios table
say "Today continues to" the day before. Cost prices a first step over its own period, so
the gap costs nothing. An update to today that passes the first step's start moves it to
the new base, and the confirm names the step and both dates. A step whose start is still to
come keeps it.

Each date edit appears in the step's history as a `dates` entry with the new and previous
dates. Undo and redo take a date edit back and bring it again
([#407](https://github.com/espaliahq/espalia/issues/407)). Both are a `ScenarioPeriodSet`
naming the edit in `undoes_event_id` or `redoes_event_id`, and both go through the checks a
fresh edit does, so a refusal names the later step that would end before it starts. A step
takes back only its latest standing date edit. Forking the step after one with no end date
closes it, and that closing stands: undo never reopens it, and an edit made before it can't
be undone afterwards. Set the dates directly instead. The on-screen controls are
[#424](https://github.com/espaliahq/espalia/issues/424).

### Steps with no end date

The last step on a line may run with no end date
([#404](https://github.com/espaliahq/espalia/issues/404)). The aggregate keeps its period
endless (`starts_on..nil`); only the figures give it an end.

- **Only the last step may be open.** A step with a `then` after it needs an end, and
  `ScenarioPeriodSet` refuses to take one off. An alternative shares its parent's period,
  open or not.
- **A step after an open one names its own start.** Forking `then` from an open step needs
  `starts_on`, and the open step ends the day before. One `ScenarioForked` records both:
  `closes_scenario_id` and `closes_on` name the step it closed, and its history shows a
  `dates` entry for it. Removing the new step leaves the earlier one closed.
- **Figures run over a horizon.** Cost, budget, funding, forecast and the run rate at the
  end read the period through `TeamPlanning::FiguredPeriod`, which ends an open step after
  the `open_step_horizon` rule: whole months from its start, 12 by default, 1 to 36. It is
  plan-wide, from the plan or the tenant default. An open step prices the same as that step
  ending on the horizon's last day. `Forecast.reaching` reads only the closed steps before
  a step, so a horizon never carries into another step's figures.
- **Reads say so.** Every period in a cost, budget, funding or forecast read carries
  `open_ended` and `horizon_months`. `team_planning_fork_scenario`,
  `team_planning_set_scenario_period` and `team_planning_period_preview` take an empty
  `ends_on` for no end date and return a null end.
- **On the web**, the fork dialog and the Dates page offer "No end date" on the last step,
  and say why a step with one after it needs an end. Tables read "From 1 Apr 2027 · no end
  date". The Cost strip and Budget tab say "For 1 Apr 2027 to 31 Mar 2028, the first 12
  months of a step with no end date", and the run rate at the end says "Run rate on 31 Mar
  2028, the end of the 12 months shown".

### Events

Every change event has the same shape:

```ruby
{
  plan_id:,
  scenario_id:,
  subject:,     # what the change is about: a person, a position, a unit, a rule, a budget line
  state:,       # where the subject ends up; never a step from a previous state
  note:,        # why; shreddable under the subject's key: a person's in the plan, else the plan's
  set_by:
}
```

| Group | Events |
|---|---|
| Lifecycle | `PlanCreated`, `PlanRenamed`, `PlanScopeSet` (the units it covers), `PlanMemberAdded`, `PlanMemberRemoved`, `PlanArchived`, `PlanPricesFrozen` (the pricing inputs an archive holds to), `PlanRestored`, `PlanDeleted` |
| Scenarios | `ScenarioForked` (parent, `then` or `instead`, period), `ScenarioRenamed`, `ScenarioDescribed`, `ScenarioPeriodSet`, `ScenarioSplit`, `ScenarioRemoved` |
| Structure | `UnitSet` (name, parent), `UnitRetired`, `UnitSuccessionSet` (which units carry on from which), `PositionSet`, `PositionClosed` |
| People | `AssignmentSet` (person, position or unit, allocation), `ReportingLineSet` (person, a person or a position), `DepartureSet` (person, linked position, optional leaving date), `DepartureWithdrawn`, `LevelSet` (person, level: a planned promotion) |
| Budget | `BudgetLineSet`, `BudgetLineCut`, `PositionFundingSet` (position draws on budget lines) |
| Plan data | `PlanDataSet` (person, field, value), `PlaceholderSet` (a hire the HRIS doesn't know: label, level, FTE), `CapacitySet` (what a person delivers in one place, over the capacity model) |
| Seeing pay | `SeePayGranted`, `SeePayWithdrawn` |
| Rules | `RuleSet` (configuration, capacity model, budget strictness, assumption); not built: guardrail |
| Clearing | `ChangeCleared` (scenario, subject, facet): the item follows its parent again |
| Pinning | `ChangePinned`: an inherited item made explicit as it stands |
| Undo | `ChangeUndone`, `ChangeRedone`, each naming the event it reverses |
| Moving | `ChangeMoved`: a place, position or departure moved to the step before or after |
| Notes | `ChangeNoted`: a change's or pin's note written, rewritten or cleared |
| The Org Graph | `PlanRebased` (the date the plan now stands on, the one before, and the conflicts it carries) |
| Reality | `StepClosed`, `StepReopened`; not built: `PlanApproved`, `ChangeRaised`, `ChangeApplied` (see *Approval and carrying a plan out*) |

Subjects the plan creates (a position, a unit, a placeholder hire, a budget line) get an id
minted by the plan. Subjects from the Org Graph are referred to by the Org Graph's id. A change
never refers to the content of its parent scenario. That is what lets the same change be
resolved over a different base.

### What a plan covers

A plan covers the whole organisation, or chosen units and everything under them
([#338](https://github.com/espaliahq/espalia/issues/338)). `PlanScopeSet` records the
units, sorted, with an empty list for the whole organisation. A plan with no such event
covers the whole organisation, so plans made before scope read as they always did. The
plans projection keeps the list in `scope_unit_ids`.

- **Units only.** A plan is scoped by units, never by people, roles or reporting lines.
- **Widening is always allowed.** Narrowing is refused while a change is about a person,
  unit, position or budget line the narrower plan would leave out. The refusal names up to five such
  changes, and only subjects the plan already shows, and counts the rest.
- **Everything a reader counts stops at the edge.** Baseline, map, capacity, cost,
  attention and the timeline see only what is inside. Someone with part of their time
  outside counts for the part inside, and the rest reads as one `outside: { share: }`,
  never as the units it is spent in. A manager outside reads as `manager_outside: true`.
  A change that places someone inside brings them in; undoing it lets them go.
- **A plan changes only the people, units and positions it covers.** A change about someone
  outside is refused unless it is the assignment that places them in a live covered unit, and
  the refusal says nothing about them. A unit the scenario has retired brings no one in: in
  the step written, a write that newly leaves someone from outside placed only in retired units
  is refused, whether it sets, moves, pins, undoes or redoes a change or settles a conflict,
  until the unit comes back. Someone brought in before their unit was retired stays, like the
  people already there, and their placement can still change. A reporting line from someone inside to a manager outside
  is allowed. A change about a unit or position outside is refused unless it places that unit
  or position under a covered unit, and no change may place one outside. A unit a scenario
  created inside and later moved out is treated like any other unit outside. No seat may move
  into a unit the scenario has retired, or reopen there; a seat already there can still change. A succession that
  names a unit outside is refused.
- **A plan covering some units holds only the budget lines its seats can draw on**
  ([#378](https://github.com/espaliahq/espalia/issues/378)). A budget line sits under no
  unit, so cost centre decides. The plan holds a line that names no cost centre, or one in
  its set. The set is fixed by the baseline: the cost centres of the seats inside today, plus
  every cost centre entry whose unit is inside or above a unit inside, plus entries naming no
  unit. No label or move in a scenario widens it, so an editor cannot label a seat "Sales"
  to read Sales's budget. A whole-organisation plan holds every line.
  - A line left out is never named or counted: not in a total, a check, a payload, an error
    or a frozen copy. The Budget tab says "Totals cover the budget lines this plan's seats
    can draw on."
  - Changing, cutting or adding a line outside the set is refused, and so is funding a seat
    from one. A write on an outside line gets the refusal an unknown id gets, "This scenario
    has no such budget line", so a member can't use a write to learn that a line exists. Only
    a cost centre the editor gives is refused as outside the set.
  - The cost: a seat a scenario moves into a cost centre outside the set finds no line and
    reads as unfunded. That is true from where the plan stands. Widen the plan's units to
    bring the line in.
  - Plans saved before this rule read as follows. Funding drawn on a line no longer held is
    dropped, and the seat's funding is worked out from the lines held. A line the plan added
    or changed outside the set, or cut, is left out silently. The plan's own change record
    still lists those changes, as it does a change about someone the Org Graph has since
    moved out.
- **The guard, not narrowing, stops a change coming back.** Narrowing checks only the
  changes in effect. A change a clear, an undo or a later change took back escapes it, and
  nothing can remove one, so counting them would stop the plan ever narrowing past it.
  Instead every path that can restore a change runs the same guard as a write: a redo, an
  undo of a clear, and an undo that brings back an earlier change
  ([#365](https://github.com/espaliahq/espalia/issues/365)).
- **A change left about someone outside is flagged, never hidden from its own record.**
  An undone bring-in, or an Org Graph move out of the plan's units, leaves the person's
  other changes in the plan. Attention lists each one under "A change about someone this
  plan no longer covers", with the change, so a planner can clear it or bring the person
  back. History, status and overrides keep naming the subject by id, unnamed. The changes
  tab names the row "Someone this plan no longer covers" and offers Clear, Undo and its
  note: a removing write and a note stay allowed, while a pin or a settle about the subject is refused
  ([#435](https://github.com/espaliahq/espalia/issues/435)).
- **The scope cut runs before the pay filter.** The cut runs first, in `Map#settled`, so
  people outside never reach `map.people`. The see-pay filter runs after it, per person, in
  `map_payload`. Cost drops places outside before pricing, and reads actual pay only for
  holders. So the pay filter never sees a person outside, and no change to pay rules can
  bring one back.
- **The picker reaches the whole organisation.** `team_planning_coverable_units` lists
  every live unit, in tree order with its depth, to anyone who may start a plan, or to an
  editor of the plan with `plan_id`. It names units and no person, so a planner who can't
  read the Org Graph can still choose.
- **On screen** the new-plan form asks "Covers" with the whole organisation or chosen
  units, and says the plan can be widened later. The plan page reads "Covers …" under its
  title, with a Change dialog for editors.

### Propagation is a projection, never an event

Editing an ancestor appends one event to the stream. Nothing is written for its
descendants. A descendant shows the change because its state is resolved at read time:

1. The Org Graph, as of the plan's base date.
2. Tenant defaults, for configuration.
3. The plan's own data and rules.
4. Each scenario's changes, from the root of the chain down to the scenario on screen.

The last change for a subject and facet wins. A facet is the part of a subject one kind
of event sets: a person's assignment, their level and their reporting line are three
facets, so `LevelSet` never competes with `AssignmentSet`. Two kinds may share a facet on
purpose: `PositionSet` and `PositionClosed` both set `position`, so a later set reopens a
closed position. "Rebase" is this resolution run over a new base, so
nothing has to be rewritten in storage. A descendant's explicit change survives an
ancestor's edit because it is later in the chain, not because anything protected it.

A change that no longer fits (it places someone in a unit an ancestor has retired) still
resolves. The projection marks it as needing attention.

A scenario has two paths from the root, and the code keeps them apart:

- **The resolution chain** (`PlanAggregate#resolution_chain`) is every scenario whose
  changes it resolves through. An alternative follows its parent, so it starts as the
  parent plus its own differences, and its own changes win.
- **The timeline path** (`PlanAggregate#timeline_path`) is the steps as the timeline lays
  them out. An alternative takes its parent's place, sharing its period and column.

An alternative that wants what its parent's parent had sets that end state itself. A
one-step "follow the parent's parent again" is `ChangeCleared` (3.9).

In code, each change kind subclasses `TeamPlanning::Events::Change`, names its facet and
says how its end state lands on a map. `TeamPlanning::Resolution` reads
`TeamPlanning::Baseline#structure`, applies the winning change for each subject and facet
along the resolution chain, and joins names last.

### The timeline as built

`TeamPlanning::Timeline` (the `team_planning_timeline` tool) reads one timeline path and
stores nothing ([#289](https://github.com/espaliahq/espalia/issues/289)). It resolves each
step as the map does, then lays the steps out as columns. The Timeline tab
([#298](https://github.com/espaliahq/espalia/issues/298)) draws what it returns and decides
none of these rules:

- **Blocks.** A unit is one block across the columns it lives in, so a rename changes the
  label, not the block. A unit that succeeds exactly one other continues that block. A split
  or a merge starts new blocks that name the ones they carry on from.
- **Lanes.** A lane belongs to a person and lasts while they are on the map, placed or not.
  Someone in two places at once has one lane with two bars, and that is no move.
- **Moves.** A move names the units a person left and joined between two columns. Carrying
  on into a unit's successor in the same block is no move. Placed in
  no live unit reads as Unassigned, so a lane never vanishes because its person lost a place.
- **Backfills.** A leaver's lane records the step they leave in, and the position that
  backfills them carries on in it, naming who it replaces. A new position gets a lane of its
  own, and the first person to fill it takes that lane, so a seat and its hire read as one head.
  A seat shared by two hires gives its lane to one of them. A backfill shared by two leavers
  runs in the lane of the first, the one its `replaces_id` names.
- **Order.** Blocks come in the order they first appear. Lanes come by the column they first
  appear in, people before positions, then by name and id.
- **Names.** Lanes and blocks carry ids, and names come from the map's own lookup, so a
  forgotten person keeps their lane under Person::FORMER_MEMBER.
- **Walk** ([#451](https://github.com/espaliahq/espalia/issues/451)). Each column counts
  heads for the plan, for each block and for Unassigned: opening, hires, transfers in,
  departures, transfers out and closing. A person counts once in a unit however they split,
  and once in the plan's total, so taking a second place moves a head into that unit and
  leaves the first unit's count alone. Opening is the last column's closing; a leaver still counts
  in the step they leave in and is gone from its closing. A hire is a head the last step
  didn't hold at all; a head the plan held elsewhere, or outside a scoped plan's edge, moved
  in. Today has a closing and nothing else. Each walk is a difference of sets, so opening
  plus hires and transfers in, less departures and transfers out, is always closing. Forecast
  attrition and open positions stay out: the walk counts people.

The baseline is read once and every step resolves over it, so each column sees the same Org
Graph and the read costs one Org Graph query whatever the path's length.

**Figures** ([#452](https://github.com/espaliahq/espalia/issues/452)).
`TeamPlanning::TimelineFigures` (the `team_planning_timeline_figures` tool) gives each column
what it costs, what of its budget is unfunded, and what it can deliver. Each figure is the one
the step's own cost, budget and capacity reads give, so the timeline can't disagree with those
tabs. It resolves each step once and hands that resolution to all three reads, and the budget
read reuses the cost read's pricing.

- **Cost.** Today shows its yearly run rate. A step shows its seats and forecast over its
  period, and an open last step over the months its period shows, labelled so. Seats no band
  prices are counted beside it, never priced at nothing.
- **Budget.** Approved and unfunded for a step; Today has no period, so no budget. A step over
  its budget says so wherever the plan's budget strictness judges it: a line, a cost centre or
  the total, as the Budget tab and the variance check do. Without the see-pay right only heads
  can put a step over, as money stays hidden.
- **Capacity.** The total per capacity model, the step's own and its forecast.
- **Pay.** Without the see-pay right a viewer gets band midpoints in cost and a budget in
  positions, with every budget amount left out. A scoped plan counts only its units.

It is a tool of its own so `team_planning_timeline` stays free of money. The tab loads it in a
lazy frame once the path is drawn, so the grid is usable before any figure arrives. On a wide
screen the figures sit on a row of their own under the step headers, one cell per column on
the grid's own tracks, so no column grows wider. A phone fetches the
same path's figures and shows its own step's on the card. Loading reads "Loading figures…" and a failure is one line with a Retry beside it.

The tab shows one path at a time. With no scenario named, it follows the first `then` at
each step to a leaf, and the page says which path it shows and how many others run through
the plan. Each step lists its alternatives as "or instead" links, and the last step its
`then` steps, so a viewer switches path by following one. A wide screen draws a grid: a
column per step, a heading per block, and a row per lane, with each bar spanning the steps
it holds. A quiet line under each step's name walks the plan's heads, and each block's
heading row walks its own under each column, including the step a unit retires in. A phone shows one step at a time, picked from a row of steps that marks the
current one. Since the neighbouring steps are out of sight there, each bar says where its
person came from when they arrive and where they go when they leave. A path with nobody on
it still shows its steps, so its alternatives stay in reach. On a phone the step's walk sits on
its card and each unit's under its name.

An editor moves people from the tab too ([#309](https://github.com/espaliahq/espalia/issues/309)).
Dragging a person's bar onto another block in a column moves them in that column's step, and
a drop outside the bar's own steps is refused. Each bar also has a "Move…" button, a menu of
its steps when it spans several, so the keyboard and a phone reach the same form. On a phone
it moves the person in the step shown. The form is the map's, one per step, and saves
through `MovePlace`, then returns to the same step of the timeline. Today has no handles,
and a viewer sees none.

An editor also moves a change a step earlier or later. `ChangeMoved` carries a person's
place, a position or a departure, one subject and facet at a time, from its step to the
step before or after on the path. Every entry of that key's log goes across, undone ones
included, so undo and redo behave as before, and a departure leaves in the step it reached.
The move is refused into the baseline, past the last step, into a step that already changes
the same thing (naming that change), past a step in between that does, as the step an
alternative stands in for may, into or out of a split step, and for a departure whose date
falls outside the step it would reach. It is refused, too, when it would leave a change
without the position it fills, or bring a change ahead of the position it needs. It is
refused while the last update to today carried a conflict with the change that isn't
settled, since the move would drop the warning unseen; the editor settles it on the Changes
tab first. When more than one step follows, the editor
names the one. Moving touches only the place, position or departure, so a `data:pay` change
on the same person stays where it was and the move needs no see-pay right.
Undo takes the whole move back as one step, and redo puts it back, each leaving every step
resolving as it did. Undo is refused once the step it left, or a later change in the step it
reached, changes the same thing, and the refusal names that change. An undo is checked as
a move the other way, so it is refused for the same reasons, and redo as the move again.
Both are refused once another move, undo or redo has taken the change elsewhere. An undo
puts the change back where it stood among the step's entries, so the next undo picks what
it did before.
The timeline offers the move through a "When…" menu on the bar where the change shows, with
"earlier" missing next to Today, and it saves through `MoveChange`, which MCP shares as
`team_planning_move_change`. Each timeline column lists the keys it can move. On a wide
screen an editor can also drag a bar's start or end edge one step either way
([#393](https://github.com/espaliahq/espalia/issues/393)). An edge carries a grip only where
the menu offers that move, and the drop posts the menu item's own URL. While a grip is held,
the steps it can reach light up and say "Move here"; a drop anywhere else, or Escape, saves
nothing. The grip takes no focus, so the menu stays the path for the keyboard and a phone.
Viewers, archived plans and frozen plans get no grips.

### Unit changes as built

`UnitSet` carries a unit's whole end state: its name, its parent and its level. It creates a
unit (the plan mints the id), renames one or moves one, and a later `UnitSet` brings a
retired unit back. `UnitRetired` shares its facet, `unit`, so whichever of the two comes
later wins. Since winning drops any earlier `UnitSet`, a retirement carries the unit as it
stood, so a unit the plan created, or renamed, retires as the plan had it. A plan never
changes the type of a unit the Org Graph holds: only the Org Graph does
([#401](https://github.com/espaliahq/espalia/issues/401)). So resolution gives such a unit,
live or retired, the type the Org Graph held for it at the base (`Map#org_unit_levels`),
whatever `level_id` its `UnitSet` carries, and status compares its name and parent alone. A
unit the plan created keeps its own type. A plan that wants a unit at a new type creates a
new unit with a succession.

`UnitSuccessionSet` is its own subject, with the facet `succession`. It names which units
carry on from which: one predecessor and several successors is a split, several and one is a
merge. `team_planning_set_unit_succession` retires each live predecessor in the same write,
as the Org Graph's own succession does. People stay where they are until an assignment moves
them.

The checks the Org Graph makes run in the operations, under the plan's lock, against the
scenario as it then resolves: the level is in the taxonomy and below the parent's, the parent
is live, no unit moves beneath itself, no unit retires with live sub-units, and no succession
loops back. A rename or move fills what the caller leaves out from that same resolve, so it
can't undo another editor's change. Only an ancestor's later edit can still break the checks;
the change resolves anyway, and 3.8 marks it. The unit tools write through
`CommandHandler#set_changes`, whose block returns the changes, since a succession lands with
the retirements it implies.

### Positions as built

`PositionSet` and `PositionClosed` share the facet `position`, so the later one wins and a
later `PositionSet` reopens a closed position. The plan mints a position's id. Its
`level_id` is the framework level that pay bands key on, so cost prices it with no
mapping, and the write checks that the level belongs to the role. `basis` is `backfill`,
which is committed budget, or `new`, which is planned; the map reads it as the position's
budget. A position's unit is not checked at write: a position in a retired unit still
resolves, and 3.8 marks it. The baseline has no positions, so every one starts in a plan.

The map opens, edits, moves and closes a position
([#461](https://github.com/espaliahq/espalia/issues/461)). Opening writes through
`SetPosition` and closing through `ClosePosition`. An edit goes through `EditPosition`,
which reads the position from the resolved map, merges in only the fields the editor
changed and writes one `PositionSet`. The read and the write share the plan's lock, so
two editors who change different fields of one position both keep their change. An
omitted field keeps its value. An empty or null cost centre clears it; the other fields
are required, so an empty one is refused. `MovePosition` is an edit
of the unit alone.

A position whose unit is no longer live, such as one the scenario retired, waits in Unassigned
([#483](https://github.com/espaliahq/espalia/issues/483)). An editor still has its
actions there, Move… first, and can drag it to a live unit; it takes no dropped people.
`MovePosition` moves it into a live unit, and a scoped plan keeps it inside the plan.
Its edit form and Move… open on "Choose a unit", so neither can save it back into the
unit it lost.

### Assignments as built

`AssignmentSet` ([#229](https://github.com/espaliahq/espalia/issues/229)) has the facet
`assignment`, and its subject is a person. It holds the person's whole placement list:
each placement is in a position or a unit, never both, with an allocation above 0 and at
most 1 and an optional role. An empty list leaves the person unassigned. A child scenario
that changes one placement owns the whole list from then on, so a later edit to the
parent's list no longer reaches it.

- **Totals are read, not refused.** A person's `allocation_total` may pass 1, and 4.6
  flags it. A total is `nil`, which means unknown, when the HRIS gave a place no
  allocation. A check must not read unknown as under-allocated.
- **Unassigned is derived.** After the changes apply, `Map#settled` gives each position
  placement its position's unit, then lists everyone in no live unit as unassigned. A
  placement in a closed position keeps its `position_id` with no unit, and a placement in
  a unit gone from the map counts for nothing.
- **Open FTE** is a position's FTE less each occupant's allocation times their FTE, an
  unknown FTE counting as full time. It goes below 0 when a position is overfilled.
- **A person not on the map is never placed, but never silently.** The map lists them in
  `unresolved` with `why`: "joined after the base date", which updating the plan to today
  (4.2) fixes, or "has left", for a leaver by the base date or a forgotten person. 3.8
  marks them and the changes tab shows them.

### Reporting lines as built

`ReportingLineSet` ([#256](https://github.com/espaliahq/espalia/issues/256)) has the facet
`reporting_line`, and its subject is a person. Its end state points at a person
(`manager_id`) or at a position (`manager_position_id`), never both, or at neither for no
manager.

- **A graph of its own.** The baseline line is the Org Graph's manager fact. Lines are never
  read from units, so placing someone never moves their line.
- **A manager being hired.** A team whose manager is being hired reports to the open manager
  position, so it isn't credited to whoever the HRIS still lists. `Map#reports_of(id)` gives
  the people pointed at a person or a position: for a vacant seat, the span 7.2 charges it for.
- **Loops.** The write refuses a line that closes a loop in the scenario as it resolves then.
  An ancestor's later edit can still make one, so `Map#managers_above` stops at a repeat and
  4.6 marks it. It also stops at a position, which has no line of its own.
- **Fit is read.** A line to a closed position or to someone who has left still resolves.

### Departures as built

`DepartureSet` ([#256](https://github.com/espaliahq/espalia/issues/256)) has the facet
`departure`, and its subject is a person. It names the backfill position, or none when the
seat isn't backfilled, and the step the person leaves in. `DepartureWithdrawn` shares the
facet, so a later step or an alternative can have the person stay.

- **Leaving, then gone.** In the step that sets the departure, and in its alternatives, the
  person stays on the map marked as leaving. In the steps after it they are in the map's
  `departed`, out of the people, Unassigned and every total. `Resolution` gives the map the
  step's scenario ids, `apply_to` only marks the person, and `Map#settled` decides.
- **The step is stored.** A pin replays a change under the pinning scenario, so the end state
  names the step the person leaves in, and a pin in a later step keeps them gone.
- **The backfill.** The leaver never counts as filling it. The link lives only on the
  departure, so withdrawing, clearing or undoing it drops the link. A position reads as a
  backfill for the people whose departures name it, through `Map#backfills`, and as a
  backfill for nobody when none does.
- **Planned, not Org Graph leavers.** Someone the Org Graph has leave by the base date is off
  the map from the start, and the plan shows where it still places them (decision 6 in the
  plan). A departure is the plan's own statement.
- **A leaving date is optional.** `leaves_on` names their last day, within the step's
  period, and cost splits the step there: the leaver costs up to it, the backfill from the
  day after. Without one the step is the date, so the leaver costs nothing in it and the
  backfill carries the whole step. A departure set before dates existed carries no
  `leaves_on` and reads the same way. The baseline has no period, so a departure there
  takes no date.

### Needing attention as built

A write refuses only a malformed change. Fit is read, never refused
([#257](https://github.com/espaliahq/espalia/issues/257)). `TeamPlanning::Attention` walks a
resolved scenario and lists what no longer fits. `Attention.for` runs it on the settled
map and the changes that won, and nothing is stored. Each item has the subject and facet, a
reason a planner can read, and the change it belongs to: the later to land of the subject's own
winning change and the change that broke it, such as its unit's `UnitRetired`.

It marks a placement in a closed position, or in a retired unit or one gone from the scenario;
a position in such a unit, or overfilled; a unit under a retired parent; anyone in
`unresolved`; a scoped plan's root the plan put under a unit it made that has since left the
scenario ([#488](https://github.com/espaliahq/espalia/issues/488)), while a root under a unit
the Org Graph holds or retired, which may be outside the scope, is never judged or named; a change about
someone a scoped plan no longer covers, other than the assignment that moved them out, unnamed and under the change's own facet; and a succession
that lost a predecessor or whose successor is no longer live. A
position in a retired unit is the position's item, not each occupant's.

It also marks a unit that doesn't fit the Org Graph's structure today
([#390](https://github.com/espaliahq/espalia/issues/390)): its unit type is gone, or it can no
longer sit under its parent's type, or at the top. Its change is the unit's own, since only
the Org Graph changes a type and a parent's plan change can't break the fit. When the misfit
is beneath a parent on the plan's map, the item names the parent's unit too, as the Org Graph
may have changed the parent's type. A scoped plan's roots sit under units
the plan doesn't cover, so they are judged only once the plan puts them under a unit on its map,
and the reason never names the unit above them. `team_planning_attention`
reads it, and the changes tab (4.4) and the checks tab (4.7) will too.

A unit with a structure of its own ([#494](https://github.com/espaliahq/espalia/issues/494))
changes which types fit beneath it. A plan judges every unit against today's structures,
as it judges types, so a declaration after the base is drift, and the plan is checked
against it. A unit sits in the structure in force at its planned parent, and beneath the
declaring unit, at that structure's top. An Org Graph unit holds the type it holds today,
which a declaration may have converted since the base; a unit the plan created holds the
type it was given. One that holds a type of another structure reads "Doesn't fit this
structure: its type belongs to another structure", without naming the structure. When the
structure copied that type, the line names the copy: "Here its type would be Squad".

- **Creating and retyping.** `team_planning_set_unit` offers the types of the structure the
  unit would sit in, and names a type of another structure as such. A unit the plan created
  may take another type of its structure. An Org Graph unit's type never changes in a plan.
- **Crossing a boundary.** A move into another structure converts types, which only the Org
  Graph does, so a plan refuses it. The one exception is a unit the plan created with nothing
  beneath it, which may cross by taking a type of the structure it lands in, in the same call.
- **A scoped plan.** Finding the structure in force above a scope root walks Org Graph units
  the plan doesn't cover. Nothing from that walk reaches a payload, a refusal or a log line
  but a type's name: a refusal says "the structure this unit would sit in", never which unit
  declared it.
  `test/integration/scoped_plan_structure_audit_test.rb` walks every read that takes a
  plan_id, open and with a step closed, and fails if any shows a unit above the plan or
  another branch's structure, or if a new read needs a value it has none for.
- **Removing a type.** A type goes once no unit holds it and no live plan places a unit it
  created at that type. A plan whose Org Graph units held the type before a conversion
  doesn't block it: those units follow the Org Graph. Restoring an archived plan, and undoing
  or redoing a change, refuse only a unit the plan created at a type since removed.
- **While the Org Graph rebuilds.** All three checks tell a plan's own units from the Org
  Graph's by whether `org_units` holds the id, which a Structure rebuild empties. So each
  refuses mid-rebuild with "The Org Graph is being rebuilt; try again in a minute", and
  `team_planning_undo_step` offers nothing. They refuse more, never count less.
  `team_planning_set_unit` refuses the same way, since it judges types from those tables.
  The misfit check can't judge any unit, so it doesn't run: `team_planning_attention` lists
  `misfits` under `unchecked`, and the checks tab says unit types were not checked.
- **An archived plan** reads as before once a structure its units sat in is withdrawn, or a
  type they held is removed: its misfits report a missing type, and nothing fails.

Drift reads a declaration or withdrawal since the base as one row, keyed by the write
itself so it stays put between reads: "Checkout was given its own structure: 4 units changed
type", or "Checkout's structure was withdrawn". A move between structures folds the same way:
"Payments moved out of Platform's structure: 2 units changed type". Each row counts only the
converted units the plan covers, and names a unit only when the plan covers it too: the
declaring unit, or the mover and each structure's declaring unit. Otherwise a declaration
reads "The structure above this plan changed", and a move "A unit above this plan moved into
Platform's structure". A move row stays even when none of the units it retyped are covered,
and then it leaves out the count. A unit that moved out of the plan reads as leaving it, as
any move out does. A plan that covers none of the converted units sees no declaration row.
The row is pending, like any noted drift, and a group of one unit still reads as a group.

It also checks each person (4.6):

- **Allocation.** Someone with no place at all is placed nowhere. A total above 100% is
  over-allocated, and one below is under-allocated. An unknown total is neither. Someone placed
  only in a gone unit or a closed position already has that item, so they are not also placed
  nowhere.
- **Since left.** Someone the scenario still has, with no planned departure, whom the Org Graph
  has had leave by the tenant's today. They are placed but left, or, with no place, left. Either
  way that is their only allocation item. `Attention.for` reads them from
  `org_leavers`, since the base map can't know.
- **Manager.** A contributor with no manager, though not the head of the tree, who owns a unit
  with no parent. A manager, or a manager's position, no longer in the scenario. A manager who
  has since left. A manager who shares no unit with them: a manager shares one by being in or
  owning one of the person's units or the unit above it, so a lead reporting to the owner of the
  group around their team is not marked. A position in a gone unit is the position's item, not
  its reports'. These items have the facet `reporting_line`, and name the person's own change or
  their manager's, whichever landed last.

### Adding a change kind

Several lanes add kinds at once, so each adds one the same way. `PositionSet`
([#228](https://github.com/espaliahq/espalia/issues/228)) is the worked example.

1. **The kind.** Subclass `TeamPlanning::Events::Change` in
   `app/contexts/team_planning/events/`. Name its `facet`. Give it `end_state`, which
   checks the kind's own fields and returns them as stored; it raises `TeamPlanning::Error`
   with a sentence a planner can read. Give it `apply_to(map, data)`, which must not depend
   on another kind having landed. The kind's fields may not reuse `Change::FIELDS`.
   If the Org Graph holds its facet, also give it `subject_moved_by(change)`, naming the
   subject an Org Graph change moves, and `read_from(map, subject_id:, facet:)`, reading
   its end state back off a map. Without the first it meets no drift; without both its
   status reads `plan_only`, never compared, unless the Org Graph holds the subject under an
   id of its own and the kind overrides `read_org_graph` to find it, as a succession does
   (`Change.tracked?`). A kind that holds some fields the Org Graph never does overrides
   `Change.tracks?(change)`, as `PlanDataSet` does for pay. Test both in the drift and status tests, as their test-only kinds do.
2. **No registration.** `ChangeAwareApplyStrategy` routes every subclass to the aggregate,
   and `Resolution` applies whatever wins. Don't edit the aggregate, the strategy or the
   resolver.
3. **The map.** If the kind adds something the map doesn't hold, add it to
   `TeamPlanning::Baseline::Map` with an empty default in `Baseline#structure`, and join
   any names it needs in `Baseline#named`, never in `apply_to`. Anything derived from
   several kinds, such as who is unassigned, belongs in `Map#settled`, which `Resolution`
   runs once every change has applied. If a later change elsewhere can leave the kind's end
   state standing on something gone, add a check to `TeamPlanning::Attention` rather than
   refusing the write.
4. **The write.** An operation in `app/operations/operations/team_planning/` that includes
   `ChangeWrite` and calls `set_change!`. Put the checks the aggregate can't make, such as
   whether a framework role exists, in the block you pass it, since the aggregate reads no
   projection. The block runs under the plan's lock, after the editor check, so an outsider
   gets "No such plan" first and no check races another edit.
5. **The read.** Extend a scenario read, or add one through `PlanRead`, reading
   `Resolution#call`.
6. **The tool's shared files.** Merge main first. Run
   `UPDATE_SNAPSHOTS=1 bin/rails test test/mcp/tool_registry_snapshot_test.rb` and commit
   only your tools' files under `test/mcp/tool_snapshots/`; never edit the test. Give each
   read tool its own `test/integration/forgotten_person_audit/<tool>.rb`, a
   `ForgottenPersonAudit.walk` with its params, or `ForgottenPersonAudit.exempt` with a
   reason when it can't show a person. Add any new parameter to `params_for` in
   `test/integration/team_planning_privacy_test.rb`, which walks every Team Planning tool
   as an outsider. Put the tool's notes in its class comment; `bin/rails mcp:tools` lists it.
7. **The tests.** The kind's `end_state` refusals beside it in
   `test/contexts/team_planning/events/`. In `test/operations/team_planning/`, through the
   operations: a change reaching the steps after its scenario, an alternative overriding
   its parent, the outsider and viewer refusals, and tenant isolation.

### Rules

A rule is a setting a plan can change, such as a headcount cap or how strictly a budget
holds. Each kind is a `TeamPlanning::RuleKind`, listed in `TeamPlanning::RuleKinds::BUILT_IN`.
A kind names itself, gives a built-in default and checks a value. A value is always an
object. The kinds so far are `capacity_model` (7.1), `on_cost` (5.2), `working_hours` (5.4)
and `open_step_horizon` (*Steps with no end date* above); 8.1 brings more.

A forecast assumption is a kind too, a subclass of `TeamPlanning::ForecastKind`
(`RuleKinds.forecasts` lists them). It sets and resolves like any rule, and adds
`forecast(frame)`, which returns rows; *Actual, planned and forecast as built* below has
the frame.

`RuleSet` sets one rule for a subject: the plan's id for the whole plan, or a unit's id for
that unit and the units below it. Every rule is its own facet (`rule:<name>`), so two rules
on one subject both land. A plan editor sets one with `team_planning_set_rule`, which takes
any registered kind, so a story that adds a kind adds no tool; `team_planning_clear_change`
with facet `rule:<name>` hands it back to the parent, and `team_planning_rule` reads one
as a scenario resolves it. `Map#rule(name, unit_id:)` reads a
rule in this order:

1. The unit, then each unit above it on the scenario's map.
2. The plan-wide value.
3. The tenant's default, set by an admin with `tenants_set_planning_rule`.
4. The kind's built-in default.

A retired unit's rules drop out with it. Tenant defaults are read as they stand now, not
as of the base date, since they are configuration and not facts about the organisation.

A rule's value may one day be sensitive: an on-cost rate, a guardrail on pay. So a refusal
names what is wrong and never repeats the value. A kind declares `shreddable?`, and until
[#213](https://github.com/espaliahq/espalia/issues/213) brings shredding, a kind that says
yes is refused at registration.

### On-costs as built

An on-cost model prices what a seat costs on top of its base pay.
`TeamPlanning::OnCostModel` is the interface and `TeamPlanning::OnCostModels` the registry.
A model checks its params and returns a `Figure` in the base's currency: an exact
`Rational` and the `Step`s of its working. It never converts, since exchange rates apply
once, at report time (5.3).

- **Flat:** one percentage of base pay.
- **By country:** a percentage per country and one for every other country, or none
  recorded. The Org Graph holds country as the HRIS gives it, as free text, so a country
  matches ignoring case and spacing.
- **Itemised:** named parts, summed. A part is a percentage of base pay, or a fixed amount
  a year for a full-time seat in a stated currency, scaled by the share of a full-time year
  being priced. A fixed amount in another currency than the seat's is refused when priced.

The `on_cost` rule chooses the model and its params. Its default adds nothing, so a plan
costs base pay alone until a tenant or plan chooses. Read at a seat's unit, a unit can
price its subtree differently. Cost prices each seat with
`TeamPlanning::RuleKinds::OnCost.on_cost_of`. Rates are tenant configuration, as pay bands
are, not a person's data, so the rule is not shreddable.

The `working_hours` rule says how many hours a full-time seat works in a year, so an
hourly pay band can price a year. Its default is 40 hours a week for 52 weeks: 2,080.
A month band is twelve months; a year band is itself.

### Capacity as built

A capacity model prices a seat. `TeamPlanning::CapacityModel` is the interface and
`TeamPlanning::CapacityModels` the registry, built like the rule kinds. A model names
itself, checks its params and returns a `Figure` for one place: an exact `Rational` and the
`Step`s of its working, which a person's card can list. Two models are built in: `per_fte`,
one unit per FTE, and `units` (below).

The `capacity_model` rule chooses a model per role family, and a role can choose another.
Its default chooses nothing, so a plan counts nothing until a tenant or plan says how. Read
at a seat's unit, a unit can choose differently for its subtree.

`TeamPlanning::Capacity` reads the settled scenario map. A seat is a person, or the FTE a
position's occupants leave open, and each place it holds (a unit or a position, and its
share of the seat) is priced on its own:

- **A place in a position** does that position's work, so it takes the position's role
  and level, whether a person fills it or it stands open. A position counts only for the
  FTE its occupants leave, so a filled one is counted once, through its people, and an
  open one is priced exactly as a filled one would be.
- **A person placed straight in a unit** takes their own role and level: their title and
  level as the map holds them, through the tenant's title mapping, as the HRIS sync
  resolves them (`Integrations::HrisTitleResolution`). Never through
  `PersonFrameworkAssignment`, whose dates are not the scenario's. 3.14, which changes a
  person's role or level in a scenario, must put the change on the map's `Member`, so
  capacity follows it.
- **An FTE the map doesn't hold** counts as 1, and the working says so.
- **An allocation the HRIS didn't give** shares what the person's other places leave, and
  the working says so.
- **A leaver** counts nowhere, with the reason "leaving": their backfill position carries
  the seat, and their own place in it never counts as filling it. One whose last day is
  the step's last day is still in post at its end, so counts there as anyone else does.

A place no model covers counts nowhere and is listed as unclassified with its reason: no
title, a title mapped to no role, a role not in the framework, a position since closed, no
model chosen, or a model no longer registered. A place in a unit gone from the map counts
for the scenario but under no unit. For no model, or one no longer registered, the checks
credit the plan's capacity rule that decided it, the nearest unit's or else the plan's,
however late the person's own change landed.

**A planner's override** (7.3, `CapacitySet`) replaces one place's figure: a person's
capacity in a position, or straight in a unit, as a number in that place's model's units.
Each place is its own facet, `capacity:<position or unit id>`, so clearing one keeps the
others. The model still prices the place: its figure rides along as `calculated`, and the
working ends with an "=" step naming it, so a reader sees what the planner replaced. An
override applies only to a place a model prices, so it never turns an unclassified place
or a leaver into a count; such a place keeps its reason and is marked `overridden`, so the
override stays visible. The amount is the plan's judgement about a named person, so it
seals under their key like a planned level. Once they are forgotten the place counts
nowhere, with the reason "override_unknown", and never falls back to the model's figure.
The write refuses only a malformed override; one on a place the person doesn't hold in the
step is an Attention item.

A model gets the whole map with each seat, and `Facts`: each seat's level ordinal, its
roles and an open seat's FTE. Totals are kept per model, per unit and for the scenario, and never
summed across models. Figures stay exact; `team_planning_capacity` sends them as decimal
strings, with each model's symbol (`u`, `FTE`) and description, and only the display rounds.

**On screen** (7.4, [#296](https://github.com/espaliahq/espalia/issues/296)), the map shows
a strip of the scenario's totals per model, each beside Today's, as cost is. A unit's card
carries its own total, and each person's place and each open position carries a figure that
opens to its working; an open position's figure looks like a filled one so the two compare.
The strip equals the unit totals plus whatever counts in no unit on the map, which it names.
The scenario table shows the same total per scenario. Once a capacity model is chosen for any
role or family, at any unit or plan-wide, Attention lists each place no model covers, as `capacity:<unit or position id>`, except a leaver's, a
forgotten person's override and a closed position's, which are explained elsewhere.

#### The units model

`TeamPlanning::CapacityModels::Units` ([#265](https://github.com/espaliahq/espalia/issues/265))
counts a seat in units, where one is roughly what a solid mid-level contributor delivers.
Every number below is a parameter of the `capacity_model` rule; the defaults are
illustrative, never an organisation's figures.

```json
{"base":{"start":"0.4","slope":"0.3","knee":4,"decay":"0.5"},
 "fixed_cost":{"default":"0.1","by_level":{}},
 "per_report":{"direct":"0.1","skip":"0.03","deeper":"0.01"},
 "report_weight":{"default":"1","by_level":{"1":"1.5","2":"1.25"}},
 "manager_role_ids":[]}
```

Levels are framework level ordinals. The base rises by `slope` a level to the `knee`, and
each level beyond adds `decay` times the step before, so it never passes
base(knee) + slope × decay ÷ (1 − decay). The defaults give L1 0.4, L3 1.0, L4 1.3, L5 1.45
and a cap of 1.6. `check` refuses a negative, a decay of 1 or more, a level that isn't
whole and an unknown key, naming the key and never its value.

A manager pays a fixed cost by their level and a cost per report by distance (direct, skip,
deeper), times the report's level weight, or the default weight when the report's level
resolves to none. The figure is max(base − cost, 0) × allocation × FTE: the whole cost is
taken before the seat splits across places. A cost past the base floors at zero and marks
the figure overloaded, with the excess. Each step names what it charges for.

An overloaded seat is an Attention item (7.5), once per seat under the facet `capacity`,
whether a person or an open position holds it. A floor hides a smell, so the check reads
the model's own figure: an override changes the number, not the reports, and the reason
says the figure is overridden. It credits the latest of the seat's placement and level,
each report's line to it, and the capacity rule that chose the model.

`Units::Graph` reads who a seat manages from reporting lines, never from unit owners:
ownership says who may edit a unit, not who manages it. One principle runs through the
rules: a vacant seat and a filled one must stay comparable, so leaving a seat empty never
flatters a scenario.

- **A manager seat** is one with line reports, or a backfill of a leaver gone by the step's
  last day who had them, or a role in `manager_role_ids`.
- **A line to a position** goes to the one person in it, and to the open seat only while
  nobody is. A position two people share sends it to neither, and the report reads as
  unmanaged. So does a closed position, though someone still fills it. Otherwise a part-filled position would take every report and leave the person
  in it managing nobody, and a shared one would need a split the map can't give.
- **An open position**, a manager's included, counts against the nearest unit, walking up
  from its own, holding exactly one other manager seat: a filled one as a future direct
  report at its open FTE, or a vacant one as part of its span. Two in the nearest unit that
  has any, or none up the tree, and it counts against nobody, with a note saying which.
- **A vacant manager position counts against the manager above it**, which pays its open
  seat as a direct report and its team at skip level and below, as if the seat were filled.
  Otherwise a director with an open manager seat would pay nothing for that team.
- **A vacant manager position also takes, as direct reports, the people the same walk
  leads to who have no manager on the map.** Anyone a staffed manager holds stays theirs.
- **A vacant manager seat never takes its own manager as a report.** The head of the tree
  has no manager, so without this an open seat beneath them would take them, and with them
  everyone.
- **Nor does it take someone who owns its unit or a unit above it.** An owner with no line
  sits above the seat even when the seat has no line to them, so they count against nobody,
  as the head of the tree does. A line-less member who owns nothing up the tree is still
  taken ([#341](https://github.com/espaliahq/espalia/issues/341)).
- **A leaver gone by the step's last day is never a report.** Their reports pass to their
  backfill, or to nobody, whether the line names the leaver or a position only the leaver
  fills. A leaver still in post on that day keeps their line and their reports, as the seat
  count keeps their seat. A backfill with no part started, whose leavers are all still in
  post, is not in the step, as it has no figure in the seat count: a line to it is a line to
  its one leaver, or to nobody when it covers several, it is no manager seat by role, and it
  counts against nobody, so nobody pays for the same seat twice. A backfill that also covers
  someone already gone, or has a part started by the step's last day, is a real vacancy and
  counts as one, at the FTE capacity counts for it, though never against a leaver it
  replaces, nor beside one who manages in its unit as a second manager there.
- **A placeholder hire who starts after the step's last day is not in it**, as the seat
  count leaves them out. Their seat stays as open as it was before they were named, at its
  own level and role. A line to them is a line to that seat, whichever way it is drawn, so it
  reaches whoever is in post there, or the seat while it is vacant.
- **A leaver keeps the positions they fill filled for the step**, so their capacity goes to
  their backfill or nowhere. Reopening those positions too would count the seat twice
  whenever a backfill exists.

### Cost as built

`TeamPlanning::Cost` prices a scenario over its period and prices the baseline over the
same days, so the two compare ([#288](https://github.com/espaliahq/espalia/issues/288)).
Today has no period of its own, so its cost is a yearly run rate: every seat it holds priced
from the plan's `base_on` to the day before the same date a year on, so a leap year counts
366 days ([#318](https://github.com/espaliahq/espalia/issues/318)). The read says `basis:
"run_rate"`, returns the two dates it used, and sets the run rate against nothing: a
scenario's difference stays against Today over the scenario's own days.
`team_planning_cost` sends the totals, each unit and each cost centre, and the working of
every seat only for a unit the caller names.
`team_planning_scenario_costs` sends only the totals, for every scenario at once, reading
the Org Graph once for the plan: the Scenarios table's Cost column reads it
([#316](https://github.com/espaliahq/espalia/issues/316)). A single cost read also reads
it once, for the scenario and the baseline together.

- **A seat** is a person, or the FTE a position's occupants leave open, as capacity counts it.
- **Its level** is the person's own, a planned one winning. When theirs resolves to none,
  the position's level prices it, and the working says so (`level_source`). An open seat
  takes its position's level.
- **Its band** is the last band in the tenant's list that matches the seat's role, role
  family, level number and country, as [Pay bands as built](#pay-bands-as-built) describes.
  A backfill no one is in post in, and a placeholder hire in it, take the leaver's country
  that `team_planning_funding` matches the position on (`TeamPlanning::SeatLocation`), so
  its price, budget lines and cost centre all read one location. That is one country for
  the whole position: the largest-FTE leaver with a country when several leave it, ties
  falling to the map's order. Any other open seat,
  the open part of a seat someone is in post in among them, has no country, so only a band
  for any location matches it. An archived plan prices its open seats the same way, from its own copy of
  the bands. The working names the band and its place in the list.
- **Its figure** is the band's midpoint for a full-time year (`working_hours` for an hourly
  band), times FTE, times its place's share of the seat, times the days held out of 365.
  The `on_cost` rule at its unit adds on-cost. A person's places always share their whole
  seat, so units and cost centres sum to the plan's total.
- **A leaver and their backfill** split one seat at the leaving date and never overlap:
  the leaver costs up to it, the backfill from the next day. A leaver with no date costs
  nothing in the period, and their backfill holds the whole of it. A backfill for several
  leavers opens each one's FTE on its own date, the earliest leaver first, and holds all
  period any FTE no leaver opens.
- **A cost centre** is resolved as [Position to cost centre](#which-budget-line-a-position-draws-on)
  describes, for people and open seats alike. The working says how (`cost_centre_source`),
  which entry of the position's own list or of the rules decided it (`cost_centre_rule`),
  and that entry's matcher (`cost_centre_matcher`). No cost centre is a bucket of its own,
  counted like any other.
- **A seat that can't be priced** is listed with its reason (no level, no band, an on-cost rule
  that refuses it, or a level or FTE lost with a forgotten person's key), never counted
  as zero.

Every figure stays in its band's currency, exact, and the totals hold one sum per currency.
Each converts once, at the read, at the rate in force on the period's first day. A missing
rate leaves the converted total empty and names the pair and the date. Only the display
rounds. A live plan reprices: a changed band changes its cost, and the report says
when a band was last added, changed or removed (`bands_changed_at`). The tenant keeps that
time, since a removed band leaves no row. A change to the working-hours or on-cost rules, or
to a rate, reprices plans too but does not move the stamp.

#### Pay bands as built

Pay bands are one ordered list per tenant ([#368](https://github.com/espaliahq/espalia/issues/368)).
Each band is a matcher and a range. The matcher sets any of a role family, a role, a level
number and a country, and leaves the rest open; a band that sets none matches every seat.

- **The last match wins.** A seat takes the last band in the list that matches it
  (`LastMatch`, used through `PayBand::Lookup`), so the order is the precedence. Put wide
  bands first and narrow ones after.
- **A new band lands after the last band no more specific than it.** Specificity counts
  the fields set, with a role above a family, so a role's band added after a family's
  lands below it and wins, with no one moving anything.
- **No two bands share a matcher.** The second is refused, since one could never be used.
- **A band that can never win is flagged.** When a later band matches every seat an
  earlier one does, the earlier one is shadowed: the page marks it "Never used" and
  `tenants_pay_bands` returns `shadowed: true`. A role's band reaches its family, so a
  family's band below it shadows it.
- **Moving a band** is one write, `tenants_reorder_pay_bands`, which takes every band's id
  in the new order. The page sends it from the up and down buttons on each row, or from a
  drag on a desktop. Moving a band reprices plans and moves `bands_changed_at`.
- **A band made from a framework level matches on its `level_id` alone**, which an admin
  never sets. The level holds its role and number, so the band follows a renumbering.
- **A seat at a level that has left the framework** has no role or number any more. It
  matches only the bands made from that level and those that set no role, family or
  number, so removing an unrelated band never changes its price. With none for its
  country it is unpriced with the reason `level_left`. An admin prices it with a band for
  every role and level in that country, or moves the seat to a current level. An open seat
  has no country, so only such a band for any location prices it.

#### Run rate at the end

A period total says what a step spends; it can't say what the plan costs a year once the
step lands. So each scenario also has a run rate at its end
([#334](https://github.com/espaliahq/espalia/issues/334)): every seat it holds on its last
day, each priced for a full year, as if the period were that one day in a one-day year. A
leaver whose last day is the day before is out; one who leaves on it is in, and their
backfill starts the day after. Planned vacancies and placeholder hires count as held seats.

- **It stands against Today's seats priced on that same day**, at that day's exchange
  rates, so a move in a rate never reads as the plan's change. Its difference is "on
  Today's run rate".
- **Its parts** split as a period total's do: actual is Today's seats on that day, planned
  what the plan's changes add or take away, and forecast a year of each forecast row's
  headcount still changed on the step's last day, at the row's own average cost.
- **For attrition, the forecast is a steady vacancy rate.** Once a step runs longer than
  the time to hire T, a seat leaving at rate r a year sits empty r × T / 365 of the time.
  With 10 filled FTE at EUR 100k, a 10% rate and 73 days to hire, 0.1 × 10 × 73 / 365 =
  0.2 FTE is empty on any given day, so the run rate is EUR 20k a year lower. A step shorter
  than T counts only the seats emptied so far, and the empty days carried from earlier
  steps count too, as the attrition row's headcount already holds them.
- **Pay** is the caller's own view: a holder of the see-pay right sees it priced from
  actual pay where the plan holds it, and everyone else at midpoints.
- **Where it shows.** `team_planning_cost` sends `run_rate_at_end` with its total, units and
  cost centres; `team_planning_scenario_costs` sends its total per scenario. The Cost strip
  and each Scenarios cell add one muted line that wraps, such as "Run rate on 31 Dec 2026:
  EUR 1.2m a year, +EUR 80k on Today's". Unit totals on the map stay period totals. Today
  has none, being a run rate already. A step with no end date takes it on the last day of
  the months shown, and says so.

#### Cost on screen

A scenario's map opens with a Cost strip: its total, the difference from Today over the
same days, the period and what it is priced at, what sits in no unit on the map, and a
list of the seats left out. Each unit card shows its own places' cost beside its name.
The units and the no-unit figure add up to the strip's total, and the Scenarios table's
Cost column shows that same total. Today's row and map read its yearly run rate, "EUR 200k
a year", with no change beside it, since a run rate and a period total are different bases. The strip and column appear only once a band prices something, and a
scenario that can't be priced keeps its map and reads "Can't be priced" in the table.
Figures round to three significant figures (`Views::Plans::CostMarks::Format`); no band
minimum or maximum shows on either page.

### The see-pay right as built

A member holds the see-pay right or not
([#300](https://github.com/espaliahq/espalia/issues/300)). Two plan events carry it,
`SeePayGranted` and `SeePayWithdrawn`, each naming who made the change. `PlanPolicy#see_pay?`
answers for the caller, and every read of band ranges or actual pay asks it.
`team_planning_cost` gives a holder each band's minimum and maximum beside its midpoint, and
prices from [actual pay](#actual-pay-as-built) where the plan holds it. Everyone else gets
midpoints throughout. `pay_view` names which (`band_ranges` or `band_midpoints`), each seat's
`pay_source` says whether actual pay or a midpoint priced it, and the two views total
differently once a plan holds pay. An agent over MCP gets the view of the person
it acts for.

- **Who changes it.** Only a holder grants or withdraws, and only for a member. The creator
  holds it from the start, and plans from before the right have their creator only.
  Removing a member withdraws it; adding them back does not restore it. Only a member still
  active and remembered can be given it.
- **No lock-out.** The last holder cannot withdraw from themselves or be removed. The stream
  counts holders and the command handler counts the reachable ones, so a holder who left or
  was forgotten doesn't count as the one who remains.
- **Recovery.** A plan whose holders have all left or been forgotten is locked out of pay.
  A tenant admin can restore it, unread, with `team_planning_restore_see_pay`. Each reachable
  editor gets the right, recorded as the admin's grant with `recovery: true`, and the tool
  returns only `{ plan_id, restored: true }`. The admin never opens the plan, so being a tenant
  admin still opens no one else's plan. A plan that isn't locked out, or that the admin
  can't see, refuses with the same "No such plan". A frozen plan is refused too, since its
  editors are gone and a tenant admin can already delete it.
- **Shown.** `team_planning_plan_members` and the plan's members panel show who holds the
  right, who gave it and when, and whether a tenant admin restored it. A holder can then
  withdraw a restored right from the others. On a locked-out plan the panel tells members
  to ask a tenant admin.
- **Forgetting.** A forgotten holder keeps the right as a former member, as they keep their
  membership, and no longer counts as a holder who can act.

The `team_planning/plan_members` projection carries the right, so its version moved to 2
and it needs a rebuild on deploy.


### Actual pay as built

A plan can hold what a person is paid
([#317](https://github.com/espaliahq/espalia/issues/317)). It is a `PlanDataSet` on facet
`data:pay`, sealed under the person's key in the plan, whose value is
`{ amount, currency, period, basis }`. The amount is base pay, so cost adds the unit's
on-cost on top.

- **The basis is required, with no default.** `full_time` means a full-time figure, which
  the person's FTE scales. `actual` means what they are paid, already pro-rated, which FTE
  leaves alone. Many HR exports pro-rate a part-timer's pay, so guessing either way would
  misprice someone. An hourly amount is a rate, so its basis is always `full_time`. The
  upload in 5.7 asks for the basis once per file.
- **Writing needs an editor with the see-pay right.** `team_planning_set_actual_pay` is its
  own tool, and `team_planning_set_plan_value` refuses `pay`. Clearing, pinning, noting,
  undoing and redoing a `data:pay` change need the right too. The refusal says only that pay
  needs the see-pay right, which status already tells any member: they can see that a
  `data:pay` change exists, never its value. The tool's approval is `:mcp_client`, since an
  `:in_app` approval would store its arguments in clear until confirmed.
- **Pricing.** For a holder, a person with held pay is priced from it: made yearly (a month
  is 1/12, an hour takes the `working_hours` rule), scaled by FTE only for `full_time`, by
  the days held out of 365, plus on-cost. Held pay needs no level or band. The seat's
  `pay_source` says `actual` or `band_midpoint`, `basis` says which basis, and
  `actual_pay_seats` counts the seats priced from pay, for holders only.
- **Forgotten pay is unpriced.** Pay the plan lost with the person's key leaves the seat
  unpriced as `pay_unknown`. The midpoint never stands in, since a total that silently
  swapped forgotten pay for a midpoint would look complete when it isn't.
- **Where it never goes.** The scenario map carries `plan_data.pay` only for holders. History
  and overrides show its end state as `{ field: "pay" }`, the value sealed out. `pay` and
  `amount` are filtered from the log. `test/integration/team_planning_pay_privacy_test.rb`
  walks every plan read as a viewer and as an editor without the right, then checks the
  log, the read models and the event store for the amount in clear.

### Uploading actual pay as built

An editor with the see-pay right can hold pay for many people at once from a CSV file
([#323](https://github.com/espaliahq/espalia/issues/323)), from "Upload pay…" on the map.
`Operations::TeamPlanning::UploadActualPay` takes the file's text, one basis for every row,
and a scenario. `TeamPlanning::PayUpload` reads and matches the file in memory.

- **Columns.** `person`, `amount`, `currency` and `period`, in any order and any case.
  Other columns are ignored. A person is tried as their Espalia id, then their HRIS
  employee id, then their work email or their account's email, case-insensitively. Up to
  5,000 rows and 1 MB.
- **Preview, then confirm.** Without a signature the operation previews. It counts the
  rows, the people matched, the seats moving from midpoints to actual pay, the seats whose
  pay changes, those already held as the file has it, and the people on the map the file
  leaves out. It returns an HMAC over the file, basis, scenario and the person each row
  named, keyed per plan. The confirm sends the same file again with that signature, and
  any changed byte refuses it. The confirm checks the file again against the scenario and
  the plan's scope as they stand once the plan is locked. It refuses the file if a row no
  longer names one person on the map, or names someone other than the preview showed.
  Nothing is stored between the two calls.
- **All rows or none.** One bad row holds nothing. Each bad row is reported as its line
  number and reason codes, never its values, since the uploader has the file. The number is
  the line the row starts on, so a quoted field across lines shifts nothing after it. Each good row
  is one `data:pay` change with the note "From an upload". A row matching what the scenario
  already holds writes nothing, so confirming twice writes once.
- **Refusals.** A non-holder, a viewer and someone outside the plan all get "No such plan".
  The page and both posts answer them with the same 404.
- **Where the file never goes.** `file` and `csv` are filtered from the log.
  The preview carries counts and names, never an amount. A parse failure gives a line
  number, never the line: the line its record starts on, counting `\r`, `\n` and `\r\n`
  alike.
- **Web only.** The operation declares `mcp false`. An MCP client would hand the file's
  pay to a model in clear, so a tool waits for its own design. `team_planning_set_actual_pay`
  still holds one person's pay over MCP.

### Clearing and pinning

`ChangeCleared` hands one facet of one subject back to the scenario's parent. The aggregate
keeps every change, pin and clear a scenario makes in one ordered log, and works out what is
in effect from it, so a clear hides the earlier changes for its key and resolution reads the
parent's value again. Nothing leaves the log, so undoing a clear (3.10) can bring them back.
Once `AssignmentSet` lands (3.6), clearing a person's assignment clears their whole
placement list, since the list is one facet.

`ChangePinned` keeps what a scenario inherits for a facet as it resolves now, so a later
change in the parent no longer reaches it. It records the end state, the kind of change it
stands for, and where the value came from: the ancestor scenario and the event that set
it, or neither when the parent's resolved map gave it (a rule above the subject, or the
baseline). The aggregate replays a pin as a change of that kind. The baseline has no
parent, so it pins nothing, and a scenario can't pin a facet it already changes.

To pin a value the baseline gives, a kind reads its end state off a map with
`Change.read_from(map, subject_id:, facet:)`. The caller chooses the map: the parent's
resolved map for a pin, and a map built from the Org Graph today for a change's status
(4.3). A kind that doesn't implement it can still be pinned from an ancestor's change.

`TeamPlanning::ChangeKinds.all` finds every kind of change: each `Change` subclass in
`app/contexts/team_planning/events`, so a new kind touches only its own file. It loads that
directory before it looks, since the projections subscribe before production eager-loads. A
test checks every kind is complete. A clear or a pin acts on a subject and facet, whichever
kind last set it; pinning a baseline value asks each readable kind of the facet in turn. The overrides
projection subscribes through it and writes
`team_planning_overrides`: one row per scenario, subject and facet the scenario sets or
pinned. `team_planning_overrides` lists them, each beside what the scenario would inherit
without it, and says when a pin's parent has moved on. Settling a conflict (4.5) reuses
the pin to keep an inherited change; see [Settling a conflict](#settling-a-conflict).

### Undo

Undo and redo are events that point at the event they reverse: `ChangeUndone` and
`ChangeRedone` name it, with its scenario, subject and facet, and the change or pin then
in effect there (`in_effect_event_id`), so the overrides projection writes it without
replaying the stream. The stream is never edited.
An undone change stays in the log and drops out of what the scenario resolves to, so the
change before it, or the parent's value, shows through. Undoing a clear brings back what
it cleared, and undoing a pin hands the facet back to the parent.

Undo works on one subject and facet at a time, newest first. A change a later one
replaced can't be undone until the later one is, and the refusal names it. Redo is
refused the same way once a newer change lands on that facet. Undo with no change named
takes back the caller's own latest change that can still be undone; Redo restores what
their latest undo took back. Each person redoes only their own undos, and a change they
make ends what they can redo, as in an editor. Undo and redo are for editors, like any
other change.

On the plan page ([#424](https://github.com/espaliahq/espalia/issues/424)), Undo and Redo
sit beside the side panel toggle on the Map, Changes, Checks and Budget tabs, for the
scenario the tab shows. `team_planning_undo_step` says what each would act on: the same
pick as an undo or redo with no event named, named by subject and facet ("Undo: Ada Quill
· Level"), or by step for a date edit ("Undo: Q1 · Dates"). It never names a value. It
skips a pay change for a member without the see-pay right, offering their latest other
change or nothing. It offers nothing the operation would refuse: it tries each undo and
redo on a copy of the plan that is never stored, so any refusal the plan would make removes
the button. Viewers, Today, frozen plans and
archived plans get neither. The name shows beside the arrow only when the tab strip has
room for it, so the tabs never wrap; a screen reader always hears it in full. On a phone
the buttons take a row of their own above the tabs. A button
pressed on a page that has fallen out of date changes nothing and reloads the page.

Each row of the Changes tab that `team_planning_status` marks `clearable` carries Clear,
behind a dialog that names the step the scenario follows again: its own parent, whatever
its relation. A row is clearable when
the scenario shown makes the change itself, the caller may edit, the facet isn't pay
withheld from them. A change about someone a scoped plan no longer covers stays clearable,
and its row adds an Undo of that change alone, since the plan page's Undo never offers it
([#435](https://github.com/espaliahq/espalia/issues/435)). The Undo shows only when the
status read marks the row `undoable`: when undoing it brings no earlier change about that
subject and facet back, which the plan could no longer show. Clear stays either way. Undo, Redo and
Clear each return to the tab and scenario they were pressed on, and a refusal shows the
operation's own words.

A scenario's history is `team_planning_history_entries`, one row per change, pin, clear,
undo, redo, move, note and date edit, in order, with who made it and, while it stands undone, who undid it.
The baseline's history also lists each update to today, with the base it left and the
conflicts it carried.
`team_planning_history` lists it, a hundred entries a page, and a forgotten person reads as
a former member.
Production already holds changes, pins and clears, so the deploy that ships the history
needs `REBUILD_ON_DEPLOY=team_planning/history` to fill it. Without it, predeploy's
`verify` stops the deploy. Version 2 adds date edits, so the deploy that ships it needs the
same rebuild. Version 3 moves a split step's date edits, with their undos and redos, to the
agreed part, as the plan's log does ([#426](https://github.com/espaliahq/espalia/issues/426)),
so it needs the rebuild too. The history and overrides projections read events through one mapping,
`TeamPlanning::ChangeEntry`, so they agree on what each event did. A shreddable value
never reaches either table: the history names the field in `sealed_fields` and leaves
the value out. The note is the one exception, held in a sealed column (see below).
Removing a scenario drops its history, and leaves a record of the scenario in its place
([#340](https://github.com/espaliahq/espalia/issues/340)).

### Removed scenarios

**As built in [#340](https://github.com/espaliahq/espalia/issues/340):** the plan page lists
each removed scenario under the scenario tree, closed as "Removed scenarios (N)" and absent
while there are none. One line each, newest first: its name, its period, how many changes it
still held, and who removed it and when. `team_planning_removed_scenarios` reads the same list,
a hundred a page with a total. An archived or frozen plan shows it the same, since nothing on
it can be changed.

An entry names no subject, facet, value or note, and its count is one number for every facet,
pay included. So every member reads the same entry, with or without the see-pay right or a
scope. A field about a subject or a facet would need clearance first.

Two tables hold it, joined at read time, each with one writer. The scenarios projection
(version 3) moves the scenario's row to `team_planning_removed_scenarios` with its sealed name,
period, remover and time; the name stays sealed under the plan's key and goes with it. The
history projection (version 3) counts what the scenario still held into
`team_planning_removed_scenario_tallies` before it drops the entries: each subject and facet a
standing change or pin held and no clear let go, as the plan's log counts them. Either
projection rebuilt alone gives the same list. A deleted plan takes both.

**Removing one, as built in [#439](https://github.com/espaliahq/espalia/issues/439):** an editor
removes a scenario from its row's menu on the Scenarios tab, or with Remove… beside Edit… on the
map. A dialog asks first. It says how many changes go with the scenario, counted by the rule the
tally keeps, so the number matches the entry it leaves: `team_planning_scenarios` returns that
count per scenario as `changes`. An editor who can't see pay also reads the operation's own
`approval_notice`, which says, by count alone, what hidden pay, budget amounts included, goes too. A scenario others fork
from, or the agreed part of a split, can't be removed yet, so its dialog names the scenarios to
remove first and offers no Remove. The baseline, and an archived or frozen plan, offer none at all.
Once removed, the page opens on Removed scenarios with the entry in view.
`team_planning_remove_scenario` does the same through MCP.

### Notes

**As built in 3.13b** ([#273](https://github.com/espaliahq/espalia/issues/273)): every
change and pin may carry a `note`, the planner's reason, such as why someone moves.
**The note follows the key of the change's subject.**

- **A note on a change to a person seals under that person's key in the plan.** A kind
  whose subject is a person declares `about_a_person`: `AssignmentSet`, `CapacitySet`,
  `DepartureSet`, `DepartureWithdrawn`, `LevelSet`, `PlanDataSet` and `ReportingLineSet`. Forgetting the
  person removes the note with the level, the pay and the rest. An assignment of a
  placeholder hire seals under the placeholder's id, a key only deleting the plan
  destroys.
- **Any other note seals under the plan's key**: on a unit, a position, a rule, a
  placeholder hire or a succession. The `Change` base declares `shreddable :note, by:
  :plan`, so a new kind gets that with nothing declared. Forgetting a person leaves such a
  note readable, the accepted limit of free text
  ([#110](https://github.com/espaliahq/espalia/issues/110)), so the tools ask planners to
  keep personal details out of it.
- **Every copy chooses the same key.** `ChangePinned`, `ChangeNoted` and both read models
  seal through `TeamPlanning::ChangeKinds::NOTED_PERSON`, which reads the subject and
  facet: the subject's key when the facet's kinds are about a person, else the plan's.
  Kinds that share a facet share a subject, and a test holds them to it.
- **Deleting the plan removes every note**, since it destroys every key the plan holds.
  Destroying the plan's own key alone would leave notes on people readable under theirs.
- **Once removed, a note reads as `{ removed: true }`**, as a value does. The history still
  shows that a note was written, by whom and when.
- **A note is never part of the end state.** `note` is in `Change::FIELDS`, which every end
  state leaves out, so resolution, `same_end_state?`, status and drift read two changes
  that differ only in their notes as the same. An end state can't set `note`.
- **Every write tool takes `note`,** at most 2,000 characters, through
  `Operations::TeamPlanning::ChangeWrite`. A blank note is none, and a change without one
  stores no note field, as it did before notes.
- **`ChangeNoted` rewrites or clears a note** on a change or pin that still stands in its
  scenario: not undone, not cleared and not replaced. It carries the noted event's id, its
  subject and facet, the note (nil clears it) and who wrote it. It is not an entry of the
  log, so it can't be undone and doesn't end what anyone can redo. `team_planning_note_change`
  exposes it; it is for editors, like any other change, so a frozen plan refuses it.
- **The note follows its change.** The overrides row holds the note of the change in
  effect. An undo or redo that brings a change back brings the last note written on it
  before then, read from the plan stream.
- **Both read models seal the note.** `team_planning_overrides.note` and
  `team_planning_history_entries.note` are shreddable columns under the same key as their
  event, copying the sealed form from it, so forgetting the person or deleting the plan
  makes every copy unreadable at once. A history row for a change or pin keeps the note
  it was made with; each `note` row keeps one rewrite and names the change in
  `noted_event_id`. `team_planning_overrides` and `team_planning_history` show it as
  `{ value: }`.
- **A note on a pay change reaches only a member who sees pay**
  ([#292](https://github.com/espaliahq/espalia/issues/292)). A note is free text, so it
  may state an amount. `Operations::TeamPlanning::ChangeNote` decides, once, whether a
  reader may see a change's note, and status, overrides and history each ask it. Anyone
  else gets no note on a `data:pay` change and no sign one exists: no `note` key, no
  `note` entry in the history, and no note form on the Changes tab. The right is read on
  every request, so withdrawing it hides those notes at once. Every other read carries
  no note: the timeline, rebase preview, move, split, fork and frozen-plan reads return
  none, and a refused note write names only the limit it broke.
- **A long note shows three lines.** The Changes tab clamps a note over 320 characters,
  or of four lines or more not counting blank ones, behind a native `details` toggle,
  with no JavaScript. A note over 100 characters clamps only below `md`, where a row is
  narrow, so a toggle never opens a note that already fits.
- **No rebuild.** No stored event held a note before 3.13b and the new columns start empty,
  so neither projection's `CODE_VERSION` moved.

### Two people editing at once

End-state changes to different subjects, or to different facets of one, commute. The
repository holds the plan's lock from load to store, so a second editor's change loads
only after the first has landed: no version conflict reaches the aggregate, and there is
nothing to retry. Two changes to the same subject and facet are a real conflict: the last
write wins and both stay in the history.

### Archiving as built

[#383](https://github.com/espaliahq/espalia/issues/383) lets an editor set a plan aside
and bring it back. `PlanArchived` and `PlanRestored` each carry who did it.

- An archived plan refuses every write with "This plan is archived: restore it to change
  it". Four things still work, so nobody is trapped: deleting it, a member leaving or an
  editor removing a departed member, and a tenant admin restoring the see-pay right.
- The lock-outs still hold. The last editor can't leave, and the last member who sees pay
  can't give that up. An archived plan can't hand either on, so the refusal says to
  restore it first. A plan whose editors have all gone is frozen as before, archived or
  not, and a tenant admin can delete it.
- `team_planning_plans` gains `archived_on` and `archived_by_id`. New events fill them,
  so no past event projects differently and `CODE_VERSION` stays put. The history shows
  an archive and a restore entry.
- The structure reads stand still: the drift, status and attention reads return nothing,
  with `checked: false` and a note beside `archived_on`, so an empty list is never read
  as "nothing wrong". Restoring checks the plan again against everything since its base
  date, the time it sat archived included.
- The figures stand still too
  ([#394](https://github.com/espaliahq/espalia/issues/394)). Archiving records
  `PlanPricesFrozen` beside `PlanArchived`: a copy of the tenant's pay bands, reference
  currency, exchange rates, budget lines and planning rule defaults, sealed under the
  plan's key. Every pricing read takes its inputs from `TeamPlanning::PricingInputs`,
  which serves the copy for an archived plan and the tables for a live one. Cost,
  scenario costs, capacity, forecast, budget, funding and budget lines then return
  `priced_on` and a note: priced as on the archive day.
- What stays live is structure. Framework roles and levels, and HRIS title mappings, say
  who is at which level, not what a level costs. A plan reads the Org Graph as known the
  day before its base date, or on the archive day if that comes first, so someone
  recorded as leaving after the archive moves no archived figure. Each day ends at
  midnight in the zone the tenant had when the plan recorded it, so changing the zone
  later moves neither cut-off. A plan recorded before tenants had zones ends its days at
  midnight UTC. Actual pay is never in
  the copy: it stays sealed per person, and the reader's see-pay view applies at read
  time, so forgetting a person still removes it.
- The copy carries tenant configuration text as it stood: location, cost centre, a
  cost-centre rule's label, on-cost item names and country keys. Forgetting a person
  doesn't scrub it, the same as the live tables; the wider free-text question is
  [#110](https://github.com/espaliahq/espalia/issues/110). Who last edited a row is
  left out.
- A restore sets the copy aside, and the plan prices with today's inputs again.
  Archiving again takes a fresh copy. The old event is never read after a restore,
  though it stays readable under the plan's key until the plan is deleted.
- A plan archived before the copy existed, or where the plan keys were unavailable, has
  none. It reads live and keeps the note saying its figures use today's.
- `TeamPlanningFrozenPricesTest` changes every input in turn and checks no read moves,
  and fails if a frozen read queries a table outside the plan and the organisation's
  structure, so a new input can't bypass the copy.
- The plans list shows live plans by default; `state` asks for archived ones, or all.
  On the web a Live and Archived switch does the same, and the plan page carries a banner
  with the day, the editor and, for editors, a Restore button.

## The base pointer

A plan stands on the Org Graph as of a date. `PlanCreated` sets it and `PlanRebased`
moves it. Planning asks the Org Graph two questions and no others:

- What was true on this date, as known at the end of the day before? (R4)
- What has the Org Graph learned since that day? (R4) This is the drift report.

Reading the base as known the day before closes it: edits made later on the base date
arrive as drift rather than moving the plan under its users. The plan stores the date,
never a copy of the roster.

### When the Org Graph changes twice on the base date

Two things can happen on one date, and the plan treats them differently:

- **Changes taking effect that day, recorded before it.** A move scheduled for the base
  date is part of the base. If two such changes set one fact, the later one recorded
  stands, as `AsOf` reads it.
- **Changes the Org Graph learns that day.** Neither is in the base. They arrive as
  drift, and `ChangesBetween` reports one net change per fact. Two edits to one fact
  make one drift row, with the later value, and the earlier value is not shown.

A plan whose base date is still to come reads what the Org Graph knows now, until the
day before its base date has passed. Until then its base moves as edits land.

### Updating to today

`team_planning_rebase_plan` moves a plan's base to the tenant's today and nothing else.
Every scenario keeps its changes and resolves them over the Org Graph as of the new base,
so someone who joined since the old base comes onto the map, and someone who left drops
off it, with "has left" against any change that still places them. The first step after
the baseline starts on the new base, unless its own start is still to come.

A base only moves forward. The update is refused when the plan already stands on today,
or on a day still to come, which already reads the Org Graph as known now. It is refused
when the first step would end before today, naming the step, and when the plan has moved
since the caller looked: `team_planning_rebase_preview` returns the base it read, and the
update must pass it back. Undo never reverses an update.

The preview shows the drift being taken in, in the drift report's own shape, and counts,
for the baseline and each scenario, the changes that read done, pending and conflicting.
It lists the conflicts too. It reads all of this over one base, and is refused if the
plan moves while it reads.

On the web, an editor finds "Update to today" on the Changes tab while the base is in
the past ([#337](https://github.com/espaliahq/espalia/issues/337)). It opens the preview
under the plan, at `/planning/:id/update-to-today`, and its confirm posts back the base
the preview read. A viewer sees no button and is refused the update, and a frozen plan
has no editor left to offer it to.

Once the base is today, a change that disagreed with the Org Graph would read pending:
today and the base say the same thing. So `PlanRebased` records each conflict found at
that moment, as the scenario it read conflicting in, its subject, its facet and the
change that scenario resolved to, never a value. A change's status depends on the
scenario read, since a step can reshape what an inherited change lands on, so each
scenario keeps its own. The update finds them afresh rather than trusting the preview,
and a change made after that read never inherits a conflict it didn't have. The
conflict stays open while the scenario still resolves to the same change. A set, pin,
clear or undo along its chain ends it, a redo of the same change brings it back, and a
later update replaces the set, keeping the date a conflict was first found. Nothing stores the result: it is derived from the stream on
each load.

### Settling a conflict

Only a conflict an update carried forward can be settled
([#336](https://github.com/espaliahq/espalia/issues/336)). Before an update, the plan
still reads the Org Graph as of its old base, so keeping the plan would change nothing it
reads. `team_planning_settle_conflict` takes one of two choices, in one scenario:

- **Keep the plan** writes the planned change again in the scenario. A scenario that made
  the change sets it again, and one that pinned it pins it again, naming what the first pin
  kept. One that inherits it pins it, naming where it came from, unless
  its kind seals its value (a level, plan data): a pin holds its end state in clear, so a
  sealed change is set again in the child instead. The change keeps its own note unless
  the editor gives another.
- **Follow reality** sets what the Org Graph holds today, in this scenario alone. A clear
  would hand the facet back to the parent's change, which still conflicts, so the
  scenario that made the change and its other children keep it as it was. Settled in the
  scenario that made the change, it reaches the children that inherit it, as any change
  there does. A level the Org Graph cleared is followed as no level, and a membership it
  holds with no allocation as an unknown allocation; no editor can set either, so each
  comes only from following. Cost shows that person's seat unpriced with no level, and
  capacity shows the place unresolved. A unit succession can't follow reality yet: the
  retirements written with it wouldn't follow, so the editor changes it on the map.

Settling is refused once status no longer reads the row as conflicting: the Org Graph
has caught up with the plan, or the person was forgotten. It is refused, with the same
answer as an unknown subject, for someone the plan no longer covers: the changes tab
offers Clear there instead.

No new event records the choice. The write carries a `settles` marker, the day the
conflict was found and the choice, and the conflict ends by the rule above: a newer
change along the chain ends it, even one with the same value. Status stops reporting it,
and history shows the marker. Undoing the write brings the conflict back.

On the web, an editor sees "Keep the plan" and "Follow reality" on each carried conflict on
the Changes tab, and both settle in the scenario shown. A conflict no update has carried
links to "Update to today" instead. The baseline reads the Org Graph as known at the end
of the day before the base, so a change learned today waits for tomorrow's update; until
then the row says so rather than offering an update that would take nothing in. An
inherited change names the scenario that made it, linked to that scenario's tab.

The drift row that meets a carried conflict offers the same two buttons, posting to the
same settle, so settling from either row clears both in one response. An update takes
the change that caused the conflict into the baseline, so this happens only once the Org
Graph moves that facet again: a level that went to 5, was carried, then went to 6. The
buttons act only in the scenario shown. When the change meets plans in other scenarios,
the row counts them and links to each one's tab instead of offering buttons that act out
of sight.

### The baseline reader

`TeamPlanning::Baseline` reads the root scenario, which changes nothing yet, over
`OrgGraph::AsOf` on the base date, known at the end of the day before. It is refused to
anyone `PlanPolicy#show?` refuses. It returns a `Map`:

- **Units**: the live units, with parent, level and owners.
- **People**: everyone employed that day, with their facts and each membership's unit,
  allocation and role.
- **Unassigned**: the people in no live unit.

`structure` returns the map by id with no names, so scenario resolution (3.2) can apply
a plan's changes before anything is named. `call` joins the names last from the
`people` table, for the people, their managers and the units' owners, so anyone forgotten
reads "Former member". The forgotten-person audit walks it.

### The drift reader

`TeamPlanning::Drift` reads `OrgGraph::ChangesBetween` by learned date, from the day
before the base date to today, so it covers exactly what the baseline leaves out. A
backdated correction learned since the base shows with the day it took effect. A plan
whose base is still to come has no drift.

Each change says what it meets in the plan: for each scenario, the latest planned change
to the facet it moves. Each kind decides which Org Graph changes move its facet, through
`Change.subject_moved_by`, which returns the subject's id or nil. A person's placements
are one facet, so a move in one placement meets the plan's whole list for that person.
A retirement meets what moves a unit set, as both hold the facet `unit`. No Org Graph
change names a planned succession, whose id is the plan's own, so a succession meets none.
A change applied from this plan comes back `from_plan`, matched through the `plan_id` on
its event; nothing sets one until approval exists. Whether a planned change is done,
pending or conflicting is 4.3's status, below.

A plan covering some units sees only drift about the people and units it covers
([#435](https://github.com/espaliahq/espalia/issues/435)). `TeamPlanning::DriftScope`
follows the window in date order, judging each change by who and what the plan covers
when it happens. Someone the baseline covers stops counting from the change that takes
them out of the plan's units, and counts again if they come back. Someone whose last
place ends stays, as the baseline keeps them unassigned. Someone the window brings in
counts from that change on, and so does anyone in a unit beneath one it brings in.
Anyone a scenario holds, and any unit a scenario created, count throughout. Units
follow the same rule. Within a day, the changes that move someone or some unit are
judged first, so a title that changes on the day someone leaves goes with them. A move
the Org Graph knew before the window but that takes effect after the base moves them
too, on its own day and ahead of that day's changes, though drift never reports it. A
change about anything the plan doesn't cover at that point is dropped, names and all.

The change that takes a person or unit out keeps the plan's side and nulls the
destination: the reader learns they left the plan's units, not where they went. The
change that brings them in nulls where they came from. A covered person now reporting
to someone the plan can't name reads the same way, and so does the earlier value of a
fact, name or type last set while its subject was outside, before the window or in it. A
change of type moves no one, so it is judged like a rename: it shows only for a unit the
plan covers, never for the unit above a scope root.
A change that took effect before the base, learned since, always drops its earlier
value, since coverage is judged only from the base on; a plan covering the whole
organisation keeps it. A unit is named only if the plan covers it today, since a unit's
name now may have been set after it left. A joiner's first-day facts keep only the units, owned units and manager the plan
covers. `outside` lists the fields nulled or trimmed,
and the Changes tab words each one.

`team_planning_drift` gives the same report to MCP, with people by id and a `names` map
beside them.

## Status is derived, never stored

Each planned change is compared with the Org Graph as it stands now:

| Status | Meaning |
|---|---|
| Done | The Org Graph matches the change. |
| Pending | The Org Graph does not match yet. |
| Raised | Pending, and someone has recorded that the upstream change was asked for. Not built. |
| Conflicting | The Org Graph went somewhere else. |

Only `Raised` would rest on an event (`ChangeRaised`), and it waits on approval. One built
status rests on an event too: a conflict an update to today carries forward reads
conflicting from `PlanRebased` while the scenario still resolves to the same change, unless
the Org Graph has since reached its end state, when it reads done. The
rest are read by comparison, so they can never disagree with the Org Graph. *The status reader*
below lists the statuses built, including those for a change the Org Graph never holds.

### The status reader

`TeamPlanning::Status` takes a plan and a scenario and gives one status for each subject
and facet the scenario resolves, down its resolution chain, so a change an alternative
overrides takes the alternative's end state. It reads two maps in the baseline's shape:
today's, from `Baseline#map_on(today)` as known now, and the baseline itself. Each kind
reads its end state off both with `read_from`.

- **Done**: today reads the planned end state. A change that plans no change from the
  base is done.
- **Pending**: today still reads what the base held, or what the step before the change's
  own step plans: once Q1's move lands, Q2's next move for the same person waits its turn.
  So is a subject only the plan holds, such as a new unit: neither map has it.
- **Conflicting**: today reads none of these, as when someone the plan moves has left.
- **Unknown**: the plan's value is sealed and its key is gone, as for a planned level
  once its subject is forgotten, so nobody can say what it planned.
- **Plan only**: the Org Graph never holds what the change plans, so it is never compared
  and counts as no Org Graph work: a rule, a position, a capacity, a budget line, a hire
  the plan adds, or a person's pay. It still shows, so an editor sees the change exists.
- **Outside**: a scoped plan no longer covers the subject, in the scenario's map or the
  baseline. The entry carries only the scenario, the change, the subject's id, the
  facet and the plan's own note: no name, no `since` and no sources.

A plan whose base is still to come holds every change against today, so nothing reads
conflicting before the plan starts.

A conflict an update carried forward (see *Updating to today*) reads conflicting, with
`since` set to the day of the update that first found it, while the scenario still
resolves to the same change. A change that reads done reads done, and if the Org Graph
then moves off its end state, the carried conflict shows again: the plan stores no
record that it was ever done.

A person's placements are one facet, so a planned list is done only when the whole list
matches, and a list matched in part conflicts. Only a kind that is `readable?` and that the
Org Graph can move (it implements `subject_moved_by`) or find (it overrides
`read_org_graph`) is compared: a unit set, a retirement, a succession, an assignment, a
reporting line, a departure, and a planned level or FTE. Anything else reads plan only,
since held against the Org Graph it would read pending forever.

Today's map is `Baseline#map_on(today, history: true)`, which adds the units the Org Graph
has retired, the successions it holds and the people who have left, from `OrgGraph::AsOf`'s
`retired_units`, `successions` and `left_ids`. The plain map and the baseline leave all three
out, as a plan keeps its own. A departure reads done once the Org Graph has the person
leave, and pending while they stay. The Org Graph knows only that they left, not the step
or the backfill, so a leaver reads as the plan has them leave. A withdrawn departure
reads done while the person stays and conflicting once the Org Graph has them leave, and
the Changes tab names it "Staying" ([#347](https://github.com/espaliahq/espalia/issues/347)). A
retirement reads done once the Org Graph has retired the unit, whatever it last looked
like, and pending while the unit is live. The Org Graph mints its own succession ids, so
a kind reads its end state off today's map through `Change.read_org_graph`, which a
succession overrides to find the Org Graph's successions by their predecessors. It joins
every one that shares a planned predecessor, as the Org Graph may record a merge in parts.
The joined sides read done when they match the plan, conflicting when they don't, and
pending when there are none. A succession the Org Graph held on the base date came before
the plan, so today's map leaves it out.

A reporting line to a position reads done once the Org Graph names, as the person's
manager, someone the scenario seats in that position.

The Org Graph can't say which position someone fills, only where they are. So a placement
in a position is held against the place it settles to on the scenario's map: the
position's unit, at the placement's allocation, with its role only when the plan names
one. It reads done once the person is in that unit at that allocation. Names come
last and from today, so a forgotten person reads "Former member", a renamed unit its new
name, and a subject only the plan holds has none. `Raised` will join these once
`ChangeRaised` exists. `team_planning_status` gives the same read over MCP.

### The changes tab as built

The Changes tab ([#287](https://github.com/espaliahq/espalia/issues/287)) draws three reads
and decides none of their rules: the drift, the status of one scenario's changes, and what
in that scenario needs attention. What needs attention reads as a count that links to the
Checks tab for the same scenario, which lists the items grouped by check
([#355](https://github.com/espaliahq/espalia/issues/355)). A picker chooses the scenario, as
pills on a wide screen and a list on a phone. Each drift change links the scenarios whose plan it meets.

Drift and status each give a change's `sources`, from `TeamPlanning::SourceOfTruth`: who
supplies what the change moves, so the place someone goes to make it happen. A person fact
comes from its `OrgFactProvider`, or from Espalia where nobody chose one. A level, a manager
and a departure move a person fact. A membership the Org Graph holds comes from whoever
supplied it, as Espalia can hold one in a unit an HRIS mirrors. A unit, a succession and a
planned placement come from the providers of the units they touch, as a unit mirrored from
an HRIS takes its members from the sync. A unit only the plan holds is Espalia's. Drift's `names` cover units as well as
people, so a move reads "from Payments to Growth".

Attention gives each item its `sources` too. Someone the plan can't place, as they joined
after the base or have left, is fixed where employment status comes from. A manager item is
fixed where the manager fact comes from. Every other item is fixed in the units it touches:
its own, its position's, a succession's, the places of someone over or under allocated, the
place a capacity item names, or the retired unit that broke it. A capacity item for someone in
no unit falls back to Espalia.

Each planned change shows its note beside it ([#292](https://github.com/espaliahq/espalia/issues/292)),
rendered as prose. `team_planning_status` gives an entry its `note`, read off the override
the change projects, so it holds the latest one written. A removed note reads "Note removed"
rather than vanishing, so the change doesn't look as if nobody explained it. An editor writes,
rewrites or clears a note in place, through `team_planning_note_change`, on the scenario that
made the change. For an inherited change that is not the scenario shown. Rules and positions
have no status, so their notes don't appear here.

### The checks tab as built

The Checks tab ([#350](https://github.com/espaliahq/espalia/issues/350)) shows what no longer
fits in one scenario, Today included, and reads `team_planning_attention` alone. Items come
grouped by the check that found them, in Attention's order, each under a heading and a sentence
saying what the check looks for. Every check shows, and one that found nothing says so in an
empty state of its own. A check the tab has no heading for still shows, under its key,
and a test fails when Attention gains one the tab doesn't name. A row of counts at the top links
to each group that found something.

Each item names its subject, the reason, the change behind it and its `sources`. Attention names
units, positions and successions the way the scenario's map does. One the map no longer holds
has no name, and a succession calls a missing side "A removed unit". A budget line reads as its role and level, or "Any role", then its cost centre; a cost centre reads as its own name. The change links to its row on the Changes tab, which carries the id
`change-<change_id>`, whenever that tab lists it for the same scenario; a change it doesn't list
is named without a link. An item no change explains says so.

## Plan-held data

Values a plan holds on top of the Org Graph (a pasted salary, a corrected level, a hire not
in the HRIS yet) are `PlanDataSet` events. A value about a named person, such as their
pay or a corrected level, is shreddable under that person's key in the plan. Every other
value, every note on a change whose subject is not a person and every scenario
description are shreddable under the plan's key. A note follows its subject's key, so a
note on a change to a person seals under that person's key in the plan.
Deleting the plan deletes every key it holds. The events remain and still say that
something was set; what it was is unreadable at once, and gone for good once the backups
taken before the deletion have expired.

Two consequences of [the aggregate guard](shreddable-fields-design.md):

- The aggregate cannot decide anything on a plan-held value. Checks that need the value,
  such as a salary outside its band, are projections. That matches the rule that
  guardrails, once built, are shown and not enforced.
- "Unchanged, so do nothing" cannot be checked in the aggregate for these fields. The
  Operation checks it against a projection.

**As built in 3.14** ([#270](https://github.com/espaliahq/espalia/issues/270)):

- **A placeholder hire is its own kind, `PlaceholderSet`.** A key is chosen per event
  class, and a placeholder is not a person, so its label, level and FTE seal under the
  plan's key. `PlanDataSet` holds a person's corrected level or FTE, one facet per field,
  and `LevelSet` a planned promotion, both under the person's key. Forgetting someone
  shreds their two and leaves every placeholder as it was.
- **Reads unseal from the stored events.** The aggregate keeps redacted copies, so
  Resolution and Status re-read the winning sealed changes by event id
  (`TeamPlanning::Repository#sealed`). No sealed read model was needed.
- **Precedence:** a planned promotion, then a corrected level, then the Org Graph's.
- **A shredded value reads as unknown.** `Member#planned_or_own` gives `:unknown`, the map
  shows `{ removed: true }`, capacity counts the FTE as not known (at 1) and gives no
  target for the level, and a change's status reads `unknown`. Nothing raises, and
  nothing falls back to the Org Graph's value.
- **A sealed value can't be pinned yet.** `ChangePinned` copies an end state, and a sealed
  one can't be copied in clear, so pinning one is refused with a reason.

## The headcount budget

The organisation's approved budget is tenant configuration, like pay bands: a `budget_lines`
table that only tenant admins hold, on the Budget page or through the `tenants_*_budget_line`
tools. Every plan reads it live as its root's default. A plan member sees a line only
through their plan's read, and the tenant tools refuse everyone else with no detail. What a
plan changes stays in the plan: a budget line approved for a person already employed is close
to that person's pay, so a plan's own lines and changes belong with its other sensitive
values, under the plan's key and deleted with it
([#302](https://github.com/espaliahq/espalia/issues/302)).

- **Headcount budget only.** A budget line is permission to spend on people: a period, an
  amount or a head count or both, and optionally the role, level, location and cost
  centre it was approved for. Cost centre is the label the Org Graph carries for a
  person, used for grouping. Accounts, ledger codes and every other financial or
  accounting identifier are out of scope.
- **A plan changes the budget with plan data.** `BudgetLineSet` and `BudgetLineCut` add,
  change or cut a line in a scenario, and a descendant changes them like anything else. The
  amount is shreddable under the plan's key. A tenant line keeps its id in every scenario; a
  line the plan adds gets one the plan mints. The baseline holds the approved budget as it
  is, so only a scenario changes it. Removing a tenant line a plan has changed or cut
  leaves the plan's change orphaned: `team_planning_budget_lines` lists it under `orphaned`,
  and Attention flags it rather than dropping it.
- **The Budget tab shows the reads, and an editor changes a scenario's from it.** On Today
  it lists the lines as approved, since Today has no period to fund against, and links each
  scenario's budget. On a scenario it shows `team_planning_budget`'s four totals, each line's
  approved, funded and remaining figures, the positions `team_planning_funding` draws on each
  line (open when the line is over or a position is short), and the unfunded positions. Every
  figure is the read's, under the viewer's pay view, so the tab and an agent never disagree.
  An editor adds, changes or cuts a scenario's line on a page of its own, with the tenant
  budget page's fields, through `team_planning_set_budget_line` and
  `team_planning_cut_budget_line` ([#411](https://github.com/espaliahq/espalia/issues/411)).
  Each position's Funding… opens one dialog that lists the scenario's lines by name and
  terms and takes each line's part as a percentage, for `team_planning_set_position_funding`;
  Clear hands a set funding back to `team_planning_clear_change`. The dialog shows no
  amount, so the tab stays the one place that shows money. Today stays read-only.
- **Money keeps its currency.** An amount keeps its own currency and period, a year or a
  month, as a pay band's does, and is never converted. A line with a head count and no amount
  has no amount, never zero.
- **A line's amount is pay** ([#367](https://github.com/espaliahq/espalia/issues/367)). A
  line approved for one hire is close to that person's pay, so its amount, currency and
  period reach only a member with the see-pay right, as band ranges and actual pay do.
  `TeamPlanning::Budget.money_shown?` gates the reads: the budget, its lines, History and
  Overrides give anyone else head counts and dates alone, and a priced line reads exactly as
  one that never held an amount. A note on a budget-line change follows the note rule for
  pay changes.
  - **Writing.** An editor without the right may add a line and change or cut one by head
    count. A line that carries an amount is closed to them: change, cut, undo, redo, clear
    and settle refuse with "Changing this budget line needs the see-pay right." A line
    carries an amount when the organisation's line has one, or when any change along the
    scenario's chain gave it one, undone or not, so no undo can bring an amount back to
    them. `TeamPlanning::LineMoney` decides, apart from the note gate. Sending an amount,
    currency or period refuses with "Setting a budget amount needs the see-pay right."
  - **Only the refusal tells.** The tab offers Change on every line, and its form for
    them holds head count alone, so nothing shows which line is priced until they try.
    An undo with no event named skips a priced line's change rather than refuse.
- **On-cost models.** What a position costs beyond base pay is calculated by an on-cost
  model: a flat rate, rates by country, or itemised components. Models are chosen and
  set like capacity models, with a tenant default that a plan or scenario can change.
- **The basis is stated.** A budget is either inclusive of on-costs or base pay only.
  The basis is a rule of the scenario. Positions are measured on the same basis as the
  budget they draw on, so the four numbers always compare like with like, and every
  total says which basis it is on.

### Which budget line a position draws on

Funding is derived by default, in two steps. Neither writes an event.

**Position to cost centre.** A real cost centre, the one the HRIS or Espalia holds for a
person, is the source of truth. A person keeps it unless the plan changes their unit,
role, level or location; a change of FTE alone doesn't count. Any planned change to the
units above them counts too, such as their team moved or a layer inserted or removed, since
an entry for a unit covers the units below it. The entries then decide them and their real
cost centre is only the fallback, so where a tenant's entries already disagree with
someone's real value, that person's cost centre moves when the units above them do; the 6.6
mismatch check is where that shows. A changed person, and a
real person with no cost centre of their own, take the first of these that gives one:

1. A cost centre set on the position. `PositionSet` carries an optional label.
2. The cost centre rules, matched at the seat's planned place.
3. Their real cost centre.
4. None.

An open seat takes the position's label, then the real cost centre of an occupant the plan
leaves untouched, then the rules, then none, so the open half of a half-filled position
follows the person in the other half. An occupant the plan moves brings their real cost
centre to their own cost line only when nothing else decides it, never to the position, so
the position's cost centre in funding and the budget line it draws on agree with the moved
person's cost line. The rules read a filled position at the country of its largest
occupant that has one, where funding places it, so an entry for a country decides the
position as it decides that occupant's cost line. An empty position has no country, so such
an entry never decides it. When one occupant is moved and another untouched, the untouched one
decides the position. A position has one cost centre and each person has their own, so a
mixed position must disagree with someone, and it should not be the person the plan left
alone. A placeholder hire in a position fills that open seat, so it reads as the open
seat does. A placeholder with no position takes the rules at its unit, then none.

An untouched person seated in a labelled position keeps their real cost centre, so the
label decides only the open seat and the changed occupant. A label that disagrees with an
untouched occupant's real value is a case for the 6.6 mismatch check.

Cost centre rules are a kind of `RuleSet`: an ordered list of entries, each a matcher and a
label, read as pay bands are read. Every entry that matches applies, so the last one to
match has the last word. A matcher names any of a unit (and so its subtree), a role or a
role family (never both), a level number and a location. Rules start from the tenant
default, and a plan or scenario can change them.

As built in 6.2 ([#325](https://github.com/espaliahq/espalia/issues/325)) and reworked as
ordered entries in [#387](https://github.com/espaliahq/espalia/issues/387): the rules are the
`cost_centre` rule kind, set through the generic rule write as `{ "entries": [...] }`. A
`rules` list stored before #387 kept the first match, so it reads as its entries in
reverse, which picks the same label for every seat. Each result records its source
(`position`, `person`, `rule` or `none`), the entry's place and its matcher. A person's real
cost centre is the one on their largest allocation. A tenant admin keeps the tenant's list
on the Cost centres page, in order by drag or by buttons, where an entry a later one always
overrides is flagged "Never used". No event carries a plan's change to a person's cost
centre yet, and the mismatch check in 6.6 is where one is needed.

**Cost centre to budget line.** The most specific budget line that matches the position's cost centre and
period, and whichever of role, level and location the budget line states. `PositionFundingSet` is
the exception only: a position funded from another centre, or split across budget lines. A position no
budget line matches is unfunded.

As built in 6.3 ([#345](https://github.com/espaliahq/espalia/issues/345)): `team_planning_funding`
reads it for a scenario, never the baseline, which has no period. A line matches when its cost
centre is blank or the position's, its period overlaps the days the position is held, and each of
role, level and location it states is the position's. A line with no cost centre matches any
position and is the least specific; past that, the more of role, level and location a line
states, the more specific. Two choices fill gaps the plan doesn't record:

- **When a position is first held.** A filled one is held all period. An open one replacing
  someone is held from the day the cost read first holds it: the day after a leaver goes, or
  the period's start when a leaver has no date or leaves part of it open. Any other open one is
  held from the period's start.
- **Where a position is.** The country of the person in post with the largest allocation
  that has one. A backfill no one is in post in (empty, or held only by placeholder hires)
  takes its leaver's country, as the budget it draws on is the leaver's
  ([#728](https://github.com/espaliahq/espalia/issues/728)). Of several leavers, the one
  with the largest FTE that has a country wins, ties falling to the map's order.
  A leaver's country never stands in for a person in post who has none. The cost centre rules
  read the same country (`TeamPlanning::SeatLocation`), so a position's cost centre and the
  lines it matches never disagree. Role, level and unit stay the position's own. The read names
  whose country it took as `location_source`.

Each line lists its positions in draw order: filled first, then open positions replacing a
leaver, as that budget is already committed, then other open positions, each group by the day
it is first held, then by id. A seat held only by placeholder hires is not yet filled, so it
draws as open, or as backfill when it replaces a leaver. Each position names its `draw_reason`.
`PositionFundingSet` is the `funding` facet, written by `team_planning_set_position_funding`
with shares summing to 1.
The Budget tab says under a drawn position why it draws there when that isn't plain: a funding
set in this step or an earlier one, or a match on the leaver's country. It names the country,
never the leaver.
A draw on a line the scenario no longer holds funds nothing, and the checks flag it, as they
do a funding on a closed position. Funded counts the positions funded whole and the FTE each
draw funds, so funded and unfunded always add up to the scenario's positions and FTE. That
holds whether or not a pay band prices a position: one with no band is still funded or
unfunded here, while `team_planning_cost` lists it as unpriced. Ambiguous and unmatched positions are named in the read, and the 6.6 checks surface them.

As built in 6.6 ([#421](https://github.com/espaliahq/espalia/issues/421)): five budget checks
join `TeamPlanning::Attention`, the Checks tab and `team_planning_attention`. Each reads one
`TeamPlanning::Budget` report for the scenario, built as the viewer, and works out no figure
of its own. A check names seats, budget lines and cost centres, and never an amount, so held pay
can tip a line over for someone with the see-pay right and never shows them, or anyone else, a
figure. The baseline has no period, so it has no budget checks, and neither has a scenario that
holds no budget line. An archived plan stays unchecked, as before.

- **Unfunded.** A held position no line matches, with no funding set. A share left unfunded
  only by a removed line is the existing funding check's item, and a tie is ambiguous.
- **Ambiguous funding.** A position two or more lines could fund equally well, with no funding
  set to choose.
- **No cost centre.** A seat held in the period that no label, real value or entry gives a cost centre, once the plan
  uses cost centres at all: a line names one, or any seat has one. A plan where nothing has a
  cost centre stays quiet.
- **Over budget.** A line, a cost centre or the whole budget over its approved amount, its head
  count or both, at the scope `budget_strictness` checks. The head count says by how many FTE,
  as heads are not pay. Nothing says by how much money.
- **Unused budget line.** A line whose period overlaps the scenario's that nothing draws on.
  A line that positions tie on is not unused: choosing a funding fixes it.

- **Cost centre mismatch.** A person costed in one cost centre while something else names
  another, once for each: the entries that match them, while they keep their real one; their
  position, by its label or the untouched occupant who decides it; or a budget line their
  position draws on that names a third. The cost read keeps the value it gives, so the check
  only names the disagreement. The cost read carries the entries' answer as
  `rule_cost_centre` on a person who keeps their real one, and never costs them there. In a
  scoped plan an item names only cost centres the plan holds.

As built in 6.5 ([#384](https://github.com/espaliahq/espalia/issues/384)): the
`budget_strictness` rule says how strictly positions follow budget lines. It is plan-wide, like
`budget_basis`. Its value names the dimensions that must match (`match`, any of role, level,
cost_centre and location), whether money, heads or both are limited (`limit`), and where the
limit is checked (`scope`: line, cost_centre or organisation). Three presets name the common
settings:

- **position_control**, the default: all four dimensions, each line, money and heads. This is
  how 6.3 matched, so a plan that never sets the rule funds as it did.
- **cost_centre**: the cost centre must match and the rest is free, checked per cost centre.
  Trades happen inside a cost centre, never across. A cost-centre scope without cost_centre in
  `match` is refused, since a draw could then cross the boundary its limit is checked at.
- **envelope**: nothing must match, and only the organisation's money total is checked.

A dimension outside `match` no longer stops a line matching. Ranking keeps its order, with one
change: a stated dimension counts for a line only when it agrees, and fewer differences break a
tie. Under the default every stated dimension agrees, so nothing moves. Each draw, derived or
set, lists `differs_on`, the dimensions its line states that the position doesn't share, and
`variance`, those of them the rule holds. A variance is an exception someone must approve; any
other difference is the record of a trade. 6.6 turns both into checks.

`team_planning_budget` returns the rule and marks where it holds the budget. Each line, each
cost centre or the organisation's total, as `scope` says, carries `over`; the others carry
null. `over.money` lists the currencies a figure spends more of than its lines approve, and
`over.heads` says whether it holds more FTE than they count. A cost centre or the organisation
spends its unfunded money and heads too, a forecast's headcount among them, since nothing
inside it is outside its budget. A line outside the scenario's period counts no heads, as it
approves no money, and what it draws still spends. A line silent on money or heads is outside
that limit: what it draws counts for neither, and a figure whose lines approve no amount, or
count no heads, isn't held on it. Nothing is converted to
judge it: dollars left over never cover euros spent, and a currency no line approves goes in
`over.mismatched_currencies`, never counted for or against. Under the default only lines carry
`over`, and every other number is as it was.

As built in 6.4 ([#369](https://github.com/espaliahq/espalia/issues/369)): `team_planning_budget`
gives the four numbers for a scenario, never the baseline.

- **The basis is a rule.** `budget_basis` is `inclusive` (base pay plus on-cost, the default)
  or `base_only`, and every money figure the read gives is on it.
- **Approved** is a line's amount, made yearly, over the days its period overlaps the
  scenario's out of 365, beside its head count. A line with no amount approves nothing, never
  zero.
- **Funded** is what each seat costs for the caller, at the share its position draws on a
  line, for the days of the seat the line's period covers. It follows the caller's pay view:
  midpoints alone without the see-pay right.
- **Unfunded** is the rest: the share and days no held draw funds, seats in no position, and
  forecast rows that add money, which count as their kind prices them.
- **A forecast saving is booked on seats**, so it never makes a figure negative. A hiring lag
  shrinks its own open seat, which then draws only from the day it fills; what that seat can't
  take never moves to another. Attrition spreads over the filled, priced seats of its unit whose
  holders sit in its cost centre and currency, in proportion to their money, each taking at most
  what it costs, and the rest passes to the others. Its cost centre is the row's, the leaver's,
  while a seat's money files under the seat's own cost centre. A seat with no money takes
  nothing. What no seat takes is **unbooked**: a FORECAST figure, zero or less, never inside
  unfunded and never counted as spent. The budget card shows it only when it isn't zero, as
  "Forecast saving with no seat to take it from".
- **The identities.** On an inclusive basis, funded plus unfunded plus unbooked is the cost
  read's total, per currency. On base_only, a row is weighed in each currency on the base it
  gives there, and a lag on each part's own. A seat takes a saving scaled to its base, and
  what no seat takes is unbooked at that base. So when every row and part gives a base in a
  currency, funded plus unfunded plus unbooked there is base pay plus the forecast's base
  share. A row or part with no base in a currency is weighed there with on-cost. A seat still
  books its saving at the seat's own base share. Seats at EUR 150,000 base and 165,000 with
  on-cost book a 55,000 saving as 50,000 off their base, and nothing goes unbooked. Only what
  such a row adds, and what no seat takes of its saving, counts whole, on-cost included, and
  the read says so with `forecast_on_cost`. A seat whose on-cost is refused has base pay
  alone, so a row's base can name a currency its cost doesn't.
- **Remaining** is approved less funded, in the line's own currency, and head count less the
  FTE drawn. A line drawn on in another currency lists it as mismatched, never converts
  it, and has no remaining amount, as approved less only the part in its own currency would
  overstate it. A remaining total leaves such lines out and names them, so a total that
  leaves one out is never read as complete. Only the grand totals, the scenario total and its forecast, convert, once, to the reference currency; every group sum stays
  per currency.
- **Where it adds up.** Cost centres carry all four, and unbooked. Lines carry approved, funded and
  remaining, since a line's unfunded money has no line to sit on. Units carry funded,
  unfunded and unbooked only, as a budget line is approved for a cost centre, not a unit. A position with a seat no
  band prices still counts in head count and is listed as unpriced, with no money. So is a
  seat whose on-cost rule is refused, except on base_only, which funds its base.

The projection records how each position's cost centre was reached (set here, from the Org
Graph, by which rule) and reports three conditions as checks:

- **Mismatch.** A filled position whose occupant's cost centre differs from what the rules
  give the position. The known value is used and the mismatch is always flagged. It is
  resolved by planning the cost centre change, which joins the change list to be raised
  upstream. The rules never move a person's cost on their own. Two cases reach it from the
  cost centre resolution above: a labelled position whose untouched occupant keeps a
  different real cost centre, and a position the plan moves one occupant into while
  another stays, whose cost centre follows the one who stays. As built
  ([#421](https://github.com/espaliahq/espalia/issues/421)), the check is per person, and
  also names an untouched person whose entries give another cost centre and a position
  drawing on a line for a third.
- **Unplaced.** An open position with no cost centre: it has no label of its own and no rule
  matches it. It can draw only on a budget line that states
  no cost centre, which matches any position, and is unfunded when none matches. This is a
  warning while drafting, and a guardrail a tenant can make binding at approval.
- **Ambiguous.** Two budget lines match a position equally well. Nothing is picked silently.

A tenant's approved budget reaches a new plan as a default, the way configuration does.
If budget later moves to a provider, the budget lines keep their shape and a plan keeps only
its changes.

## Actual, planned and forecast

Every figure has one of three sources, and the stored form follows from which.

| Source | Stored as | Changes when |
|---|---|---|
| Actual | Nothing in the plan. Read from the Org Graph as of the base date. | The base moves (`PlanRebased`). |
| Planned | An event in the plan stream. | Someone edits the scenario. |
| Forecast | Nothing. Calculated by a read model from the plan's assumptions. | An assumption changes, or the base moves. |

Rules that follow:

- **An assumption is a `RuleSet`.** It has a tenant default and resolves down the
  scenario chain like any other rule, and can be set for one unit.
- **A forecast is an adjustment, never a subject.** It has no id, no person and no
  position. It is a row per unit and step in cost, capacity and the headcount walk. It
  cannot be pinned, cleared or undone, because nothing was written.
- **Only planned changes are approved.** The pinned point covers events. The change list
  is built from events. A forecast can appear in neither.
- **Planned removes from forecast.** Each forecast kind decides which planned changes
  leave a person out of it: a person with a `DepartureSet` is not in expected attrition,
  and a person with a `LevelSet` is not in forecast promotions.
- **Read models keep the three apart** in every total, so a total can state its make-up
  and a closed step can compare its forecast with what happened.

The assumptions in a first version:

| Assumption | Forecasts | Fed by |
|---|---|---|
| Attrition rate | Departures per unit and step, with backfills open for the time to hire. | The rate. |
| Promotion timing (not built) | Promotions per unit, level and step, with their cost and capacity. | Promotion readiness (A2). |
| Pay increase (not built) | Added pay per unit and step: a flat rate, or movement toward each person's place in band. | Ratings against level (A1). |
| Time to hire | A start date for an open position that has none. | The tenant's figure. |
| Ramp (not built) | A new hire's capacity in their first steps. A parameter of the capacity model. | The capacity model. |

What stays planned: `PositionSet` carries a hiring status and a target start date,
plan-held until a hiring system is the provider of open positions. `LevelSet` is a
planned promotion for a named person. Its level is shreddable under that person's key
in the plan, because it is the plan's statement about them. A pay figure typed into the plan is a
`PlanDataSet`, as before.

Forecast promotions and pay increases, once built, draw on a pool: a budget line approved for
promotions and increases, matched by cost centre and period like any other.

### Actual, planned and forecast as built

[#351](https://github.com/espaliahq/espalia/issues/351) built the frame (10.1), and
[#362](https://github.com/espaliahq/espalia/issues/362) the first kind, attrition (10.2).
[#458](https://github.com/espaliahq/espalia/issues/458) added hiring dates (10.3). The ramp
(10.4) is a story of its own.

- **A step is the scenario's period**, the unit the timeline and cost already use. Today
  has no period, so it has no forecast and is all actual.
- **`TeamPlanning::Forecast` reads the rows** for a scenario. It hands each forecast kind
  a frame holding the resolved map, the step, who is covered (the subject of every change
  in effect along the scenario's chain), the filled seats with their average figures, and
  a frame for each earlier step on the timeline that can still reach this one. A
  kind chooses which changes take someone out: attrition drops a planned leaver, never
  someone whose pay, level or place changed.
  A row (`kind`, `unit_id`, `cost_centre`, the step, `headcount`, `cost` per currency,
  `capacity` per model) has no id, and reading one writes nothing.
- **The split is by what a figure measures, not by who moved.** Actual is the baseline's
  figure for the same unit or cost centre over the same days. Planned is what the plan's
  changes add or take away, so it can be negative. Forecast is what the assumptions add.
  A person moved between units is actual in the old unit with a negative planned there,
  and a positive planned in the new one, netting to zero in the total.
- **The parts add up exactly**, per currency or model, per unit and overall. Rounding
  happens only at display. With no forecast kinds, forecast is zero and planned is the
  existing difference from Today.
- **The reads carry it.** `team_planning_cost` and `team_planning_scenario_costs` give
  every total a `parts` of actual, planned and forecast. `team_planning_capacity` does the
  same per model for the plan and each unit. `team_planning_forecast` lists the rows.
- **The screens show it.** [#352](https://github.com/espaliahq/espalia/issues/352) puts a
  quiet line under each total: the cost and capacity strips, each unit's figures on the
  map, and the Scenarios table's Cost and Capacity cells. It reads "Actual · Planned ·
  Forecast". Planned carries its sign, and forecast is left out while it is zero. Today's
  run rate and capacity have no split, as Today is all actual. The line wraps part by part,
  so a narrow card or cell never widens. Without the see-pay right, actual is priced at
  band midpoints like every other figure, and the strip still says so.

Two of these forecasts add a dependency this module did not have before.

| # | Required of assessments |
|---|---|
| A1 | For a person on a date, as known at the end of the day before: where their ratings place them against their level, in a form that maps to a place in a pay band. |
| A2 | For a person on a date, as known at the end of the day before: promotion readiness for the next level. |
| A3 | Whether a given viewer may open that person's assessment. |
| A4 | The assessment changes recorded between two dates, for the drift report. |

The forecast is served as totals under the cohort rule. A3 gates the per-person
breakdown: the Operation returns it only for people whose assessments the viewer may
open, so the web and an MCP client get the same answer.

Assessments are read as of the plan's base date, like every other fact. A new
assessment cycle shows up as drift and takes effect on rebase.

### Attrition as built

[#362](https://github.com/espaliahq/espalia/issues/362) added two rules, each a tenant
default, a scenario chain and a unit override like any other, nearest scope winning:

- **`attrition`** is a yearly rate from 0 to 1. Its default, 0, forecasts nothing.
- **`time_to_hire`** is whole days from 0 to 730, 90 by default.

An empty seat lowers both capacity and cost, so the rate applies to filled seats only. An
open position, a placeholder hire, a planned leaver and anyone who has already left are out
of the base. A person's FTE splits across their places by membership share, as cost splits
it, and each place keeps the person's own cost centre.

Leavers go evenly through the step. With a rate r, F filled FTE, a step of L days and a
time to hire of T, the empty FTE-days are r × F / 365 × (T × L − T² / 2), or L² / 2 in place
of the bracket once T reaches L. A row per unit and cost centre takes away:

- **Cost:** the average yearly cost of a filled FTE in that unit and cost centre, in its own
  currencies, times the empty FTE-days over 365.
- **Capacity:** the average capacity of a filled FTE in that unit and cost centre, times the
  empty FTE-days over L.
- **Headcount:** r × F × min(T, L) / 365, the FTE still empty at the end of the step.

F is the row's own filled FTE, so each row's cost is its empty FTE-days over 365 times what
its own seats cost a year per FTE, and the unit's rows add up to the same figure for the whole
unit.

A seat a forecast leaver empties late in one step can stay empty into the next, and
[#381](https://github.com/espaliahq/espalia/issues/381) carries it there. A step takes away
its own leavers' empty days as above, plus the days that seats emptied in each earlier step on
its timeline are still empty inside it. Take two 90-day steps, 1 January to 31 March and
1 April to 29 June, with a 180-day time to hire and ρ = r × F / 365 leaving a day:

- **Step 1** counts 90² / 2 = 4,050 × ρ empty FTE-days, all its own.
- **Step 2** counts its own 4,050 × ρ, plus 8,100 × ρ from step 1: every seat step 1 emptied
  is still empty for all of step 2's 90 days. Without the carry it counted the 4,050 alone.
- **Headcount** at the end of step 2 is 180 × ρ: its own 90 days of leavers and step 1's,
  none yet backfilled.

The rules for the carry:

- **Dates, not order.** A step counts an earlier step's empty days only on its own dates,
  and only from the day after the latest earlier step ends. Every empty day lands in at most
  one step, even where two steps overlap. Days between two steps that leave a gap, and days
  past the last step's end, count in no step.
- **Priced as it emptied.** Each earlier step's leavers use that step's own map: its filled
  FTE, its rate and time to hire at the unit, and the average filled FTE of each of its cost
  centres, priced under the caller's pay view. A rate set only in step 1 still reaches step 2,
  and a carried day costs what the seat cost in the step it emptied. Capacity divides by the
  later step's days, as a step's own capacity does.
- **One row per unit.** The carried days join the step's own row for the unit and cost
  centre, so the row's shape is the same. A unit missing from the later step's map keeps its
  id, and cost counts it under no unit, as it would any place outside a live unit.
- **Reach.** A step reads an earlier step only if some attrition rate it could hold is above
  0 and it ends within its longest time to hire of the step's start. Its values are the
  tenant default plus every value its chain sets, on any unit. A plan with no attrition reads
  no earlier step. Each one read is
  resolved and priced once per read: a cost read of the fifth of five steps resolves at
  most four earlier steps, and pricing every scenario of a plan at once shares them.
- **A known overcount.** A later step's own rate falls on all its filled FTE, including seats
  an earlier step's leavers left empty and nobody has backfilled yet. The figure is second
  order, r² in the rates, and stays.

Planned leavers are unaffected, as a later step's map already leaves them out.

Every figure is an exact fraction, never rounded to people, and a row names nobody. The
average follows the caller's pay view: band midpoints without the see-pay right, actual
pay with it. `TeamPlanning::Forecast::Pricing` carries it, built by the cost and capacity
reads from the places they priced, so the forecast never reads pay on its own. The
invariant holds for every caller: actual, planned and forecast add up to the total, per
unit and overall. The pay privacy test walks the real kind for a holder and a non-holder.

### Hiring dates as built

[#458](https://github.com/espaliahq/espalia/issues/458) gave `PositionSet` two optional
fields, both plan-held:

- **`hiring_status`** is not_started, recruiting, on_hold or offer_accepted. An older
  event, which carries none, reads as not_started.
- **`target_start`** is the day someone is planned to start. offer_accepted needs one.

Each position also knows the day it opens: the base date for a position the baseline
already holds, else the first day of the step that opens it. A backfill opens the day after
its leaver goes.

`TeamPlanning::SeatStart` is the one rule cost, capacity, the forecast, the headcount walk
and Checks share. An open seat starts on its target start, never before it opens, and not
at all while on hold. An undated seat starts the day it opens, as the plan's own figures
always had it. The start applies to open FTE and placeholders, never to a named person.

- **Capacity reads the step's last day.** A seat has started in a step when its start falls
  on or before that day, and then counts in full; an unstarted seat counts zero.
- **Cost prices the days from the start.** A seat starting halfway through a step costs
  half the step.
- **The walk counts a placeholder as hired** in the step it starts.
- **There is no step average** for a dated seat: each read takes its own reading of the one
  start.

The `time_to_hire` rule, already read for backfills, now forecasts an undated open seat
too: it fills that many days after it opens, and never before today, as a seat still open
today can't have filled ([#474](https://github.com/espaliahq/espalia/issues/474)). Today is the
tenant's, or the day an archived plan was archived, so an archived plan's figures hold still.
The forecast row takes away cost for the days before then, and takes away capacity and
headcount only when the forecast start falls after the step ends. A seat with a target start, or on hold, gets no forecast, and 0 days
forecasts nothing, so a tenant that sets 0 keeps the figures it had before.

Each leaver's share of a backfill opens the day after they go, and the rest opens with the
position. That holds in the step they leave in and in every step after, so the hiring lag on
each share runs from its own day.

Capacity splits a backfill the same way. A leaver is still in post on their last day, so one
leaving on the step's last day counts in its end state and their backfill doesn't yet; one
with no date goes with the step, and their backfill counts
([#476](https://github.com/espaliahq/espalia/issues/476)).

A placeholder hire in a backfill seat follows the same rule in cost and capacity, so the
plan never counts or pays the leaver and their replacement for the same day. Each seat is one
list of parts in the order they open: this step's undated leavers, then what leavers in
earlier steps left and this step's dated leavers, by the day each opens, then the rest of the seat. People placed in the seat
take their FTE off the seat first. Placeholders, by id, then take theirs from the end of the
list, so a 0.2 FTE hire beside a 0.8 leaver takes the 0.2 the seat already has open and keeps
the seat's own start.

A placeholder is one hire, so it starts when the last part it takes opens. A part it takes
that opens sooner stays an open seat until the day before it starts. With two 0.5 leavers on
different dates and a full-time placeholder, the first leaver's share is open between the
two dates, and the placeholder starts the day after the second goes. From the day the seat
starts under the hiring dates above, cost and capacity count exactly its FTE every day, as
long as its occupants fit in it; a part that hasn't started yet counts nothing
([#476](https://github.com/espaliahq/espalia/issues/476)). A seat placed beyond its FTE has
nothing open, and its extra placeholders hold it from their own start.

A placeholder placed in several seats is still one hire with one start: the latest day any
of its seats opens or reaches its target start, or any part it takes opens. The order of
its placements changes nothing. Half in an open seat and half in a seat whose leaver goes on
30 June, it starts on 1 July, and its share of the open seat is priced as an open seat until
then. While any of its seats is on hold it doesn't start, so each part it took stays open
all step: a seat that is recruiting counts its share, and the seat on hold counts nothing, as
a held seat does.

One edge stays as it is. Budget head counts take a position's FTE whatever its start. The
budget books the hiring lag's saving on the seat it comes from, which draws only from the day
it fills.

Checks lists each open seat whose target start is before today under **Late hires**, with
the FTE still open. The map labels an open seat with its status and start, such as
"Recruiting · starts 1 Jun 2027", and so does its bar on the timeline, as the seat stood
in the step the bar starts. Not started goes
unsaid. The Hiring dialog that sets both fields from the map follows in
[#465](https://github.com/espaliahq/espalia/issues/465); until then they are set through
`team_planning_set_position`.

## Approval and carrying a plan out

> Not built. No approval event, permission or change list exists yet; this section is the
> design for them.

Approval is the one process this module owns.

- `PlanApproved` names a scenario and pins a point in the plan stream. What was
  approved is exactly the changes up to that point. A later edit is a new difference
  that needs its own approval.
- A scenario is approved whole. To approve part of one, split it first. See *Splitting a
  scenario*.
- Tenant guardrails are binding at approval and nowhere earlier.
- **Facts Espalia holds** are applied to the Org Graph on approval (R6). Each is recorded as
  `ChangeApplied`. So approving a scenario that changes any of them needs both
  permissions: to approve, and to apply changes to the Org Graph. Without the second the
  approval is refused whole. It is never recorded with its changes left unapplied.
  `PlanApproved`, the Org Graph's events and each `ChangeApplied` are one transaction.
  The plan stream and the Org Graph's streams share an event store, so they commit
  together or not at all. A change the Org Graph rejects fails the whole approval.
- **Facts another system holds** are not written by Espalia. Espalia is the source for
  the implementation: an Operation serves the approved change list, and an agent or a
  person raises each change upstream with their own authority there.

The change list is served only for an approved point, so a draft cannot be carried
out. Each entry has a stable id, its subject, its end state, what it depends on and its
status. One small write goes with it: `ChangeRaised`, with the upstream reference. It
shows a planner what is in flight.

`ChangeRaised` alone does not make a second run safe. An agent can raise a change and
fail before recording it, and two agents can pick up the same entry. The entry's stable
id is the guard. The agent sends it with the upstream request, as an idempotency key or
in the request's text, and looks for it upstream before raising. Looking first
is not atomic: two agents can both look, both find nothing, and both raise. Only an
idempotency key the other system enforces closes that. Without one, a duplicate request
is possible, and a person there has to catch it and withdraw one. If that proves common,
the fix is a claim on the entry in the plan stream, where only one writer can win.
Espalia's own state stays right either way, because done is read from the Org Graph.

Done is still decided by the Org Graph. Nothing the agent reports marks a change done.

## Splitting a scenario

In practice part of a scenario is agreed and the rest is not. `ScenarioSplit` divides one
scenario into two:

```
before:   parent ── S ── descendants
after:    parent ── S₁ (the agreed part) ── S (the rest) ── descendants
```

- The event names the changes that move into the new scenario. The original keeps its
  id, the remaining changes and all its descendants.
- **Nothing anyone sees changes.** The moved changes are now inherited by the original
  where before it set them itself, so it and every descendant resolve to exactly what
  they did. The split only draws a line through the scenario.
- A change moves with every earlier change it overwrites. If the scenario set a level to
  3 and later to 4, moving only the 4 would leave the 3 behind to win. The earlier
  changes for the same subject and facet go across with it.
- Only the latest change to a subject and facet can be named. Naming an earlier one would
  take a newer change across that nobody chose, so the split refuses it as stale: the
  scenario changed since the split was opened, and the editor opens it again.
- The two parts cover the same period. This is a third relation beside `then` and
  `instead`, named `on`: the rest sits on the agreed part. The timeline shows them as one
  column with the agreed part marked.
- The agreed part must stand without the rest. A change cannot move across if it depends
  on one that stays, such as a person placed in a unit the rest creates. The split says
  which changes block it.
- Only a split makes `on`. A fork is `then` or `instead`, and the next step forks from the
  rest, which keeps the original's id, its alternatives and its next step.
- A split step is one step. Cost, capacity and the headcount walk count the pair once over
  the one period, and the timeline gives it one column. A split part can be split again.
- An editor splits from the plan page: "Split off the agreed part…" in a scenario's menu
  opens a page headed with the scenario's name. It lists each change in effect by subject
  and facet, with a box to choose it, and says beside a change which others it can't go
  across without, following each need to what it needs in turn. A unit or position only
  the plan creates goes by the name the scenario gives it. A refused split comes back to
  the same page with the choice kept and the left-behind changes in names. When no part
  could go across without taking every change or leaving a need behind, the page says so
  and offers no form. A split lands on the agreed part's timeline. The baseline and a
  frozen plan refuse with the operation's own message.
- `team_planning_split_needs` gives an MCP client the same list: each change's event id,
  subject and facet, and the changes it needs. A pay change shows its facet, never its
  value, so an editor without see-pay can still move it; its sealed value travels intact.
- `team_planning_split_scenario` splits from an MCP client. It takes the moving changes'
  event ids as `team_planning_history` or `team_planning_split_needs` lists them, and its
  refusal names the event ids that block the split.
- The agreed part can then be approved and carried out. As its changes are done they leave
  the difference, and the rest is what remains to be argued.

## Closing a step

`StepClosed` records the date a step's period ended. From then on:

- The next step resolves over the Org Graph, not over what the closed step planned.
- Changes still pending in the closed step are shown in the next step as carried over.
  This is derived: no event copies them.
- A seat still open at the close opens the day after it. At a close we know the seat is
  still open, so its time to hire runs from the day after, as in a fresh plan.
- The closed step is read as planned against actual, using the Org Graph as of its end (R4).
- Alternatives to the closed step that were not taken are kept with it and no longer
  offered.

### Planned against actual as built

A closed step's row on the plan page, and its bar on the timeline, carry "Planned against
actual…" ([#466](https://github.com/espaliahq/espalia/issues/466)). It opens a dialog that
loads `TeamPlanning::StepOutcome` in a lazy frame, so the plan page pays nothing for it until
someone asks. `team_planning_step_outcome` returns the same read to an agent. Every member
may read it, viewers included.

- **The planned side** is the step as it closed, resolved on the plan's own base.
- **The actual side** is the Org Graph on the step's last day (`ends_on`), as it reads now.
  An archived plan reads it as known on its archive day (`known_on`).
- **Rows key on unit id**, under the plan's name for the unit. A unit renamed since still
  matches, and one retired since keeps its row with nothing on the actual side.
- **Each unit** carries planned and actual heads, and its people by outcome: as planned,
  planned here but not here, here but not planned, and a placeholder hire not filled.
  Someone planned here but not here gets no word on where they went: they may be outside the
  plan's scope, or have left.
- **A seat is filled** only where the plan placed someone in that position and they are in
  its unit on the last day. Nobody new turning up fills it.
- **Heads and names only.** No level, pay, cost or budget, so the read is the same for a
  holder of the see-pay right as for anyone else, and the pay privacy test walks it.
- **On a phone** the table becomes a card per unit.

Known limits, each its own issue:

- The outcome moves as the Org Graph learns more about the step's last day. Freezing it at
  the close is [#477](https://github.com/espaliahq/espalia/issues/477).
- The next step's changes that carried over aren't marked as such:
  [#478](https://github.com/espaliahq/espalia/issues/478).
- Updating to today is refused while a step is closed:
  [#467](https://github.com/espaliahq/espalia/issues/467).
- The Changes tab still lists drift from the plan's original base:
  [#468](https://github.com/espaliahq/espalia/issues/468).
- "The step's last day has passed" uses the UTC date:
  [#469](https://github.com/espaliahq/espalia/issues/469).

## Projections

| Projection | Serves |
|---|---|
| Scenario state | The resolved map for one scenario: units, positions, assignments, reporting. |
| Overrides | Everything a scenario sets, what it replaced, and where that came from. |
| Cost and budget | Approved, funded, remaining and unfunded, per unit and cost centre. |
| Capacity | Per model, per unit, with each person's working. |
| Capability profile | Per unit and per position, under the existing cohort rule. Not built. |
| Timeline | One path through the scenario tree, with lanes and moves. Read on demand by `TeamPlanning::Timeline`, not stored. |
| Headcount walk | Per step and unit: opening, hires, known and expected departures, transfers, closing. Drawn as a lane of the timeline. |
| Timeline figures | Per step: cost, budget and unfunded, and capacity per model, from the step's own reads. Read on demand by `TeamPlanning::TimelineFigures`, not stored. |
| Checks | Every warning. Marking guardrail checks is not built; it waits on guardrails. |
| Change list | The approved changes with their derived status. Not built; it waits on approval. |

Projections must rebuild with every key forgotten. That rebuild is how a deleted plan's
values leave the read models.

## Permissions

- A plan is private to its members, each an editor or a viewer.
- Seeing pay is a separate permission. Without it a member sees band midpoints. See
  [The see-pay right as built](#the-see-pay-right-as-built).
- Approving, and applying changes to the Org Graph, are each to be their own permission,
  once approval is built.
- Every read and write is an Operation, so the web and an MCP client pass the same
  checks.

## Kept possible, not built

**Overlays.** An alternative that can be switched on over the main line and carried
through every later step, so the later steps are not built twice. Nothing is built for it
yet. Three properties of the events keep it possible, and must not be given up:

- A change records an end state for one subject and never refers to the content of its
  parent.
- Subjects a plan creates have ids that are unique in the plan, not in a scenario. The
  same position is the same position in every scenario that inherits it.
- A scenario's parent is a reference in an event, not a place in a stored tree. A
  scenario can later be resolved over a different base.

## Decided, with a known cost

**Erasure inside a live plan.** When the Org Graph forgets a person, the transaction
that writes `PersonForgotten` destroys that person's key in every plan at once. Only the
values sealed under that key become unreadable: their pay and other plan data, a corrected
level or a planned promotion, their capacity, and notes on changes to them. The rest of
what a plan holds about them stays readable against an id with no name: a planned leaving
date, where they are placed and their reporting line. They read as a former member in each
plan and its history.

The notes go because a note follows the key of its change's subject.
One thing can still name them: a note on another change, such as a unit's or a rule's.
That note is free text under the plan's key, so one that mentions the person stays
readable to the plan's members until the plan is deleted
([#110](https://github.com/espaliahq/espalia/issues/110)). The note tools tell planners
to keep personal details out of it. Deleting the plan is the remedy when that is not acceptable.
