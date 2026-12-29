# Org Graph — design

> Status: built, in `app/contexts/org_graph/`; [the plan](org-graph-plan.md) records the epics. It began with the person stream,
> which the HiBob sync records and updates ([#46](https://github.com/espaliahq/espalia/issues/46) to
> [#48](https://github.com/espaliahq/espalia/issues/48); rollout in
> [the first-sync runbook](../runbooks/org-graph-first-sync.md)), the structure stream
> ([#52](https://github.com/espaliahq/espalia/issues/52)) and membership
> ([#54](https://github.com/espaliahq/espalia/issues/54)). The
> units view ([#80](https://github.com/espaliahq/espalia/issues/80)) shows them at
> `/tenant/org_graph` to admins, Org Graph editors, unit owners and the people above them
> ([#537](https://github.com/espaliahq/espalia/issues/537)), and to managers, who may place their own reports
> ([#632](https://github.com/espaliahq/espalia/issues/632)); MCP clients read the same tree
> through `org_graph_units`.
> [The index](README.md) lists the companion designs, the mockups and the plan.

The Org Graph is Espalia's best-known view of the organisation: who is in it, what they
do, who they report to and which teams they are in, with the history of how that
changed. The name is deliberate. It describes a shape and claims no authority. Most of
what it holds is another system's fact, mirrored; the rest is Espalia's best effort.

Before the Org Graph, the HRIS sync kept a `people` table current by overwriting it.
Nothing recorded what a row used to say, when someone left, or that a department
changed. Team membership was not held at all.

[Team Planning](team-planning-design.md) is the first module that needs more. It
states seven requirements, R1 to R7, and this design answers them. It is also useful
without planning: a live team is something reports and capability profiles can be read
by.

## The boundary

Holding these facts makes Espalia a small HRIS for whatever the real one lacks. We accept
that deliberately, inside these rules.

- **One provider per kind of fact.** The HRIS, an applicant tracking system, or Espalia. Espalia is the provider of last resort.
- **A polyfill yields.** When an integration starts supplying a fact, it takes over.
  Espalia's copy is compared, disagreements are shown, and the integration's value is used
  from then on.
- **Facts, never processes.** The Org Graph says that something is so. It never runs the
  workflow that makes it so. Onboarding, leave, contracts and pay belong elsewhere.
- **Nothing legal or financial depends on it.** No payroll, no statutory reporting.
- **A fact is added only when a feature needs it**, never because an HRIS would have it.
- **No finance model.** A person's cost centre is a label the HRIS supplies. The Org Graph
  does not model cost centres, accounts or any other financial or accounting identifier,
  and it does not hold the budget. Headcount budget is plan data for now.
- **Every fact Espalia holds shows its age:** who last confirmed it, and when.

One process does live in Espalia: approving a plan. Carrying it out in another system is
that system's process, started by a person or an agent there.

## Three kinds of fact

| Kind | Examples | Where it lives |
|---|---|---|
| Identifier | Name, email, external id | The `people` row only. Never in an event. |
| Operational | Title, level, manager, cost centre, country, FTE and employment type, start and leave dates, team membership | Events, in clear, keyed by person id. |
| Sensitive | A reason for a change, pay | Not captured in a first version. Later, as [shreddable fields](shreddable-fields-design.md). |

Events carry identity by reference, never by value. A manager is an id. So every stream
about a person is pseudonymous once the identifiers are erased, and still replays whole.

Operational facts are history we keep. The protection is in what the Org Graph refuses to
capture: named fields only, nothing else from the HRIS payload, and no free text about a
person.

An event written in clear stays in clear. So until shreddable fields exist, the Org Graph
captures nothing that would need them. Sensitive facts arrive later as new fields that
are shreddable from their first event.

## Streams

### One stream per person

`tenant-{id}/Person-{person_id}`

| Event | Records |
|---|---|
| `PersonRecorded` | The first time the Org Graph sees a person, with the facts as they stood. History starts here. |
| `PersonJoined`, `PersonLeft`, `PersonReturned` | Employment status, with the date. |
| `StartDateChanged` | The start date of someone recorded and not left, when it was unknown or differs. |
| `TitleChanged`, `LevelChanged` | The HRIS's own title and level, before any mapping to a framework. |
| `ManagerChanged` | The new manager's id, or none. |
| `CostCentreChanged`, `SiteChanged` | The cost centre as the HRIS names it. |
| `EmploymentChanged` | FTE and type. |
| `MembershipSet`, `MembershipEnded` | A unit, an allocation, and the role played there. |
| `MembershipMoved` | That a membership moved to another unit, keeping its terms. |
| `MembershipEndMoved` | That an ended membership's last day moved, and from which day. |
| `FactConfirmed` | That a fact Espalia holds is still true, and who said so. |
| `PersonForgotten` | That the identifiers have been erased. |

Every event carries the provider that supplied the fact, the date it took effect, and,
where it came from a plan, a reference to the plan's change.

Two rules hold for the status events:

- **`PersonReturned` is only for the same person.** The HRIS must show the same external id, and the person must not have been forgotten. Anyone else is a new person with a new id. The sync never merges a row into a person by email when that person already holds another external id: it skips the row and reports it for an admin to resolve.
- **Returning restores no memberships.** A returner comes back with none, like a new person.

Dates for the status events and the start date:

- **`PersonJoined` is the move from pending to employed, effective on the start date** when the HRIS holds one, else the sync's date. A hire the HRIS shows before their start date stays pending and joins on the first sync on or after it.
- **`PersonLeft` is effective on the HRIS termination date** when it holds one, else the sync's date. A leaver whose termination date arrives later, or changes, gets a second `PersonLeft` on that date. A termination date before the start date contradicts it, so the sync drops it and dates the leaving by the sync. A rehire's start still ahead doesn't count here: the floor is the start of the spell the leaving closes, as History shows it, so the first sync and every repeat of the row end on the same date. A sync's date before every start the person's stream has recorded may move a leaving later, never earlier: a new leaving on such a date is dated by the sync, whatever floor that leaves, and a correction or a waiting date earlier than the leaving held changes nothing. An admin's marking keeps its own floors.
- **`PersonReturned` is effective on the start date when it falls after the leaving**, else the sync's date, since an HRIS may still hold a returner's first start. A leaver whose rehire has not started yet stays left, and their facts are not compared until they return. Their row may still carry the old termination date, or name the new contract's end, so only a date still to come and before the reported start counts, waiting as an upcoming date. Any other date on it, or any date on a row with no start, changes nothing.
- **`StartDateChanged` supplies or corrects the start date of someone recorded and not left**, effective on that date. `PersonRecorded` carries the start date when the HRIS sends one.
- **The history projection reads employment as beginning on the start date** when one is held, not on the day the sync first saw the person.
- **Country stays absent** until the tenant's field mapping names a field for it. HiBob gives a site no country. Once one is mapped, a site is compared only when HiBob sends both. If the sync can't ask for the country field, someone recorded keeps their site and country as they stand, and a newcomer is recorded with the site and no country.

### One structure stream per tenant

`tenant-{id}/OrgStructure`

| Event | Records |
|---|---|
| `TaxonomyDefined` | The tenant's names for its levels. Redefining it is a change like any other. |
| `UnitCreated`, `UnitRenamed`, `UnitMoved`, `UnitKindChanged`, `UnitRetired`, `UnitReinstated` | A unit's life. Retiring a unit ends each membership in it on that date, as the provider that holds it, whoever supplies the unit now ([#1246](https://github.com/espaliahq/espalia/issues/1246)), unless a succession moves its members to the unit that carries on. Changing the retirement back restores those ends, even ones an HRIS held. `UnitReinstated` changes a retirement back. |
| `UnitSucceeded` | That one or more units carry on from one or more others: a split, a merge, a replacement. |
| `UnitOwnerAdded`, `UnitOwnerRemoved` | Who may edit the unit. |
| `UnitHandedOver` | That another provider supplies the unit from now on, when its level is handed over. Its id, name, parent and members carry on. |
| `LevelProviderSet`, `FactProviderSet` | Who supplies a taxonomy level, or a kind of person fact. See [Providers and provenance](#providers-and-provenance-r5). |

A succession can retire its predecessors in the same step. Each such `UnitRetired`
names the succession and its successors, and its members move rather than leave:

- **One successor (a merge or a replacement):** every open membership moves to it on
  the succession date. The two sides may sit in different structures, since no unit
  changes type: the successor keeps its own, and a predecessor that declares a structure
  withdraws it as it retires. A merge needs the right to change every unit in it, and no
  right over either structure ([#521](https://github.com/espaliahq/espalia/issues/521)).
  A membership whose provider can't place people in the successor ends as that
  provider's, and Espalia places the person there on the same terms, so nobody drops
  out of every team. Their time in the team counts from the succession date.
- **Several successors (a split):** whoever issues the split may name a successor per
  person, and those people move. Anyone not named has their membership ended on that
  date, so they appear in the "in no team" tray for someone to place. The handler never
  guesses. A split stays within one structure, as does a succession that retires nothing.
- **Placements are not stored on the structure events.** They are ordinary membership
  commands issued with the split, sharing its cause. The split step in the unit drawer
  (5.6, [#138](https://github.com/espaliahq/espalia/issues/138)) and applying a plan
  (7.3) supply the names. The drawer's step lists who will be in no team before it applies.

A plan applies a succession through `OrgGraph::StructureCommandHandler#apply_succession`,
built with the approval as its `cause_id:`. In one transaction it moves the people the plan
names, records the succession and retires the predecessors, so every event shares the
approval and the plan change. The approver must be able to change every unit in it. A
placement outside the successors, or for someone in no predecessor, applies nothing.

`OrgGraph::SyncHandlers::RetiredUnitMemberships` does this when a unit retires, in each
member's own stream. Every `MembershipEnded` or `MembershipMoved` it writes has the
retirement as its cause. A plain retirement ends every open membership in the unit on
the retirement date, each as its own provider holds it. A membership that began after
a backdated retirement closes on the day it began. A last day after the retirement,
from a backdated retirement or a leaving corrected past one, is held back to the
retirement date. Its `MembershipEndMoved` names the retirement (`capped_by_id`) and the
day it asked for (`uncapped_on`). Each of a person's periods in the unit that ends after
the retirement is held back, each by its own `MembershipEndMoved`, and changing the
retirement back lifts each one no later than the day the person's next period in the unit
began. Every end move names its period (`period_entered_by`, the event that began it), so
two periods that end on one day stay apart. An end move written before it carried that
names the period its cap moved, when it changes a cap back, and otherwise the period
ending on the day it moves from. A unit with live sub-units still can't be retired, so its members stay where they are.

Units carry their provider too: a unit mirrored from an HRIS team is read-only in
Espalia, and units Espalia holds can hang beneath it. A mirrored unit also carries the
provider's own reference for it, so a rename in the HRIS is recognised as a rename. See
[Which HRIS field a fact comes from](#which-hris-field-a-fact-comes-from).

Membership is a fact about a person, so it lives in the person's stream. A unit's
members are a projection.

`OrgGraph::PersonAggregate` holds one membership per unit, so a person can be in several
units, each with its own allocation and role. An allocation is a share of the person's
time, above 0 and at most 1, or none when the provider states none, as an HRIS field
doesn't. Allocations across units are not summed or capped here: an over-allocated person
is for a plan's checks to flag. The same terms from the same provider write nothing. A
person who has left can't join a unit, and a membership can only be set in a live unit.
`MembershipEnded` dates the last day of one membership and leaves the others.
`MembershipEndMoved` moves that last day to another, and the membership stays ended.
`MembershipMoved` carries a membership to another unit with its allocation, role and
start, so a move is one fact and the person is never ended and added again. A person
already in the destination keeps the membership they have there. For them, and for a
person who has left, the membership they came from ends instead. Leaving ends every membership
on the leaving date; see [How the sync writes](#how-the-sync-writes).

`OrgGraph::Projections::Members` projects the current memberships into `org_memberships`.
An ended membership has no row; its history is in the person's stream. `Person.in_no_unit`
lists the people with no membership of a live unit, for the "in no team" tray.

`OrgGraph::Projections::PeopleColumns` projects `job_title`, `manager_id` and `status` onto
`people` for a tenant cut over to the Org Graph, and writes nothing for any other tenant.

`OrgGraph::StructureAggregate` holds these rules:

- **A change comes from the unit's own provider.** A command names its provider, which
  defaults to Espalia, and a unit refuses a change from any other. So an HRIS team
  rejects an edit made in Espalia and still takes the sync's rename.
- **A unit sits where its kind allows.** Each kind of unit (a taxonomy level) lists the
  kinds its parent may be, and whether it may sit at the top. A parent is live, and is
  never the unit itself or a unit beneath it; a move checks the new parent's chain to
  the root, since kinds may list each other. It checks the chain on every day the move
  covers, so a back-dated move can't loop on a day between other moves. A unit with live sub-units can't be
  retired, and a succession retires the deepest units first. A back-dated move must
  fit its kind's rules on every day it holds, not only today's.
- **A unit Espalia holds can be created from the web and over MCP**
  ([#1015](https://github.com/espaliahq/espalia/issues/1015)). `Operations::OrgGraph::CreateUnit`
  (MCP: `org_graph_create_unit`) creates one beneath a parent, or at the top when the parent is
  left out. "New unit" on the Units view opens the step for the top, and "Add a unit beneath"
  in a unit's drawer opens it for that unit. The step asks for a name, a type and a date, and
  offers only the types that may sit there. A date across a withdrawal of the parent's
  structure also asks for the type on the withdrawn days, which needs the right to change the
  structure above. Creating beneath a unit needs the right to change it; at the top, the
  right to change the structure. A parent the viewer may not create beneath is refused as one
  that isn't there.
- **A unit's type can change in place** ([#401](https://github.com/espaliahq/espalia/issues/401)).
  `change_unit_kind` (MCP: `org_graph_change_unit_kind`, and the unit drawer's type
  select) writes `UnitKindChanged` with the new and old type. Only a tenant admin or an Org
  Graph editor may, and only for an Espalia unit and an Espalia type. The new type must sit
  under the parent's, or at the top, and every live sub-unit must sit under it; one
  refusal names every sub-unit in the way. It may be dated back no further than the unit's
  last change of type, nor past today, and it checks the fit on every day from its date,
  so a parent the unit had before a later move, or a sub-unit since moved away, still
  counts. The drawer offers only the types that fit today.
- **A kind written before kinds stated their rules keeps the rule it had.** No event
  changes. `OrgGraph::Taxonomy` reads an older `TaxonomyDefined` level as: it may sit
  under every level above it in that event's list, and at the top. A level an HRIS
  provides is the one exception: it may sit only under the level directly above it, when
  an HRIS provides that level too, as the mirror has only ever placed it there. The
  aggregate, the projections and the history all read rules through this class.
  `bin/rails org_graph:taxonomy:check` names any live unit sitting where its kind may
  not, and fails on one; it runs per tenant before kinds can state their rules
  ([#391](https://github.com/espaliahq/espalia/issues/391)). It judges each unit by the
  structure in force where it sits, and reports how many structures the tenant has
  ([#494](https://github.com/espaliahq/espalia/issues/494)).
- **An admin states a kind's rules.** `set_kind_parents` (MCP:
  `org_graph_set_kind_parents`) replaces an Espalia kind's list of parent kinds and its
  top switch, and `add_level` can state both up front. A kind that lists itself lets its
  units nest. A kind needs somewhere to sit: a parent other than itself, or the top. A
  change that would leave live units where they no longer fit is refused, naming each
  unit and where it sits. Removing a kind drops it from every list that named it. The
  unit drawer's parent choices, Team Planning's `SetUnit` and the HRIS mirror all read
  the lists through `OrgTaxonomyLevel.taxonomy`, so they offer and accept exactly what
  the aggregate does.
- **A kind an HRIS provides lists at most one parent, an HRIS kind above it, and the
  top.** The mirror reads a unit's parent from one field, so it can place a unit under one
  kind only, and it reads the kinds top first, so that kind must sit above. It never
  lists an Espalia kind and never leaves the top off, since a unit whose people hold no
  value above has nowhere else to go. Stating any other list for an HRIS kind is refused
  naming the HRIS, and so is handing an HRIS a kind whose stated list breaks the rule. A
  kind can't come back to Espalia while an HRIS kind lists it, naming that kind.
- **A kinds change is dated today or earlier, and not before the last one.** A future
  structure belongs in a plan, so a later date is refused. The aggregate keeps every date
  across `TaxonomyDefined` and `LevelProviderSet`, as older streams hold them out of
  order, and compares a change with the latest one that isn't in the future. A
  future-dated change an older stream already holds can't lock out today's changes. The
  refusal names that date.
- **A kind a live plan still places units of can't be removed.** The operation checks
  Team Planning's overrides, as the Org Graph context never reads Team Planning and the
  operation is the only way a kind is removed. Archived and deleted plans don't count.
  The refusal counts the plans: their names belong to their members.
- **A unit comes from its level's provider.** Levels an HRIS supplies sit above every
  level Espalia holds, so the same holds for top-level units as for a parent and its
  child. A dated change Espalia makes reads the level's provider on every day it holds:
  creating a unit, changing its type, converting units into a structure's types or giving
  them back their old ones is refused if an HRIS supplied that type on any of those days,
  and the refusal names the HRIS and the first such day.
- **A mirrored unit carries its reference, and one Espalia holds has none.** Two live
  units never mirror the same reference.
- **A taxonomy level keeps its id through a rename.** A level that still holds a unit
  can't be dropped, and the levels in use keep their order.
- **An unchanged name, parent or taxonomy writes nothing**, so a sync that finds no
  difference adds no event.
- **Succession links only units that exist.** Its successors are live, no unit
  succeeds itself, and no chain of successions loops back. Restating one exactly writes
  nothing. Retiring a predecessor through it follows the usual rules: the predecessor's
  own provider, and no live sub-unit left behind outside the succession.

`OrgGraph::Projections::Structure` projects the current tree into `org_units` and
`org_taxonomy_levels`, and each succession's links into `org_unit_successions`, so a
reader can list a unit's predecessors and successors. The history that reads "was X" is in the stream:
`UnitRenamed` carries the previous name, which the unit activity reads; the history projection (R4) keeps each name as a dated period.

`org_taxonomy_levels` holds each kind's stated `parent_level_ids` and `top`, both null for
a kind that never stated rules. Readers build an `OrgGraph::Taxonomy` from the rows with
`OrgTaxonomyLevel.taxonomy`, so the legacy rule is derived in one place, never stored.
Each row's `structure_unit_id` names the unit whose own structure it belongs to, and is
null for the organisation's structure; `OrgTaxonomyLevel.top_structure` reads it. The
structure in force at a unit is that of the nearest unit above it that declares one, else
the organisation's structure ([#494](https://github.com/espaliahq/espalia/issues/494)). A unit that
retires gives up its structure in the same change. An admin can't date the retirement before
the structure last changed; an HRIS, which is never refused, withdraws it on that day instead.

An admin gives a unit a structure of its own with `declare_structure` (MCP:
`org_graph_declare_structure`), which writes a `TaxonomyDefined` naming the unit, then a
`UnitKindChanged` for each unit it governs, under one cause. The new types are fresh, or a
copy of the structure in force there: `copied_from` names `top` or the unit whose structure
it copies, and each copied type keeps its rules and remembers the type it copies
(`copied_from_level_id`). A type that could sit beneath the unit's own
type may also sit at the top of the copy, since the units directly beneath the unit sit
there. Fresh types can sit anywhere in the
structure until an admin tightens them in Settings. No unit beneath may come from an HRIS.
`withdraw_structure` (MCP: `org_graph_withdraw_structure`) writes a `TaxonomyDefined` with no
levels, and each unit beneath takes a type of the structure above, one Espalia manages.
Either changes back as one group: a withdrawal sends each unit back to the type it held,
even where the declaration made two types one, and a declaration comes back with the same
type ids. A change back is refused once a unit has joined the structure since, or a later
change to its types has overtaken it. A withdrawal can't be changed back once an HRIS
supplies a unit beneath. One entry of the group can't be changed back alone; it gives the
whole group's reason when the group is refused too.

The unit drawer's Structure section names the structure a unit's type comes from. An admin
gives the unit one there, withdraws it, or opens its types, which Settings shows in a panel
of their own (`LevelsPanel`, anchored on the unit). The drawer's parent list offers units in
any other structure, the organisation's included, under "Into another structure, changing
types", only to an admin who may edit both structures. A unit with a structure of its own is
offered them too. A unit in a unit's own structure is also offered "None (at the top)" there,
when a type of the organisation's structure may sit at the top and the admin may add a unit
there. The step it leads to names the structure the unit leaves and the one it
joins, and asks what each type becomes. Each type comes preselected as the one its units
last held in the structure they join, when each held one and they agree, so a move back
puts each where it was; otherwise the type with the same name. The unit's own type lists
only the types that may sit where it lands. The admin can change any of them.

A unit moves into another structure with a conversion: into a unit's own structure, out of
one into the organisation's, or from one unit's structure into another's. The conversion
gives a type of the structure it joins for each type it and the units beneath it hold. The
move writes one `UnitMoved` carrying the conversion, then a `UnitKindChanged` for each unit
it converts, under one cause. Each unit keeps its id, owners, members and history. A unit
with a structure of its own takes a type like any other, and its structure goes with it,
nested in the one it joins; the units beneath it keep their types. A unit an HRIS supplies
keeps the HRIS's type, so a move that would convert it is refused either way.

The move can't be dated after today, or before any change to the units it moves. Each
structure keeps its rules by date, and a change inside one answers to the rules it had on the
change's date ([#498](https://github.com/espaliahq/espalia/issues/498)). So the move can't be
dated before the unit, or its new parent, joined its structure: the day it moved in beneath
the declaring unit, or was created there, or the later day if it left and came back. The
refusal names that day, as it does for a move dated before the structure's first
declaration. A change that would hold on a day its structure stood withdrawn is refused, and
the refusal names the day the structure was declared again. A placement or move beneath a
structure since withdrawn, dated a day it still governed the new parent's children, is refused
too, and the refusal names the day it was withdrawn: the withdrawal retyped those units. A move
into a structure dated across its withdrawal is the exception below. A structure declared further down
governs its own children, so a change beneath it, while it stands, is not refused for the outer
structure's withdrawal. The move must also fit the rules on its date and on every later change,
and the refusal names the day that doesn't fit. The views still show each structure's
current rules. The move needs the right to change both
structures, and the refusal names neither. A conversion on a move that crosses no structure
is refused, and a move that crosses one without a conversion is asked for one.

A move given a `withdrawn_conversion` can be dated across a withdrawal, or a declaration again,
of the structure it joins ([#745](https://github.com/espaliahq/espalia/issues/745)); one without
keeps the refusal above. Each unit takes, on each day, a type
of the rules in force: `conversion` names its type while the structure stood declared, and
`withdrawn_conversion` its type while it stood withdrawn, beneath the parent in the structure
above. A type that structure holds may stay as it is. The move writes its `UnitMoved`, then a
`UnitKindChanged` for each unit on each day its type changes. It needs the right to change the
structure above too. It is refused, naming the day, when the declared days carry different
rules, or when the rules above change within the span: "Payments's structure had other rules
from that day" or "The rules above Payments's structure changed on that day", each asking for
the move to be dated then or later.

The move step asks for `withdrawn_conversion` when its date holds across such a withdrawal
([#983](https://github.com/espaliahq/espalia/issues/983)). It offers each type the types of
the structure above as they stood on the first withdrawn day, leaving out any an HRIS supplies.
For the moved unit's own type it offers only those that fit beneath the parent on every
withdrawn day. A date changed on the step to one across a withdrawal returns to the step to ask.
Someone who can't change the structure above is asked for a later date instead.

The step also takes a move dated into a structure that stood declared then and stands withdrawn
today ([#988](https://github.com/espaliahq/espalia/issues/988)). Today's tree shows no structure
beneath the parent, so the step reads the one the move holds across on its date. It offers each
type the types that structure held on its declared days, and the parent only to someone who may
change that structure. A move the structure refuses for that date names it, shows why and asks
for another date. A move dated after the withdrawal stays a plain move.

The drawer offers such parents for a past date
([#1165](https://github.com/espaliahq/espalia/issues/1165)). Changing its date reloads only
the parent list, keeping a parent already picked while the new date still offers it. For a past
day the list adds a group, "On <date>, into a structure since withdrawn", holding each parent
whose structure stood declared that day and stands withdrawn today. A parent shows there only
when the step would take the move: to someone who may change that structure and the one above
it, on a day neither refuses, and where one of the types the step offers fits. The drawer and
the step read the held structure through one method, `OrgGraphPolicy::UnitRights#held_structures`,
so the two can't drift. Anyone else sees today's list and learns nothing of the withdrawal.

Such a move changes back as one group, on its own date
([#982](https://github.com/espaliahq/espalia/issues/982)). The unit goes back beneath its old
parent, and each type change the move wrote is undone on its own day, to the type the unit
held before the move. Where that type already stood on a later day, the undo writes it again,
and the activity reads "Kept its type". The change back needs the rights the move needed: the
structures the move recorded leaving and joining, and the one above that it held across. A
withdrawal or declaration again that such a move crossed changes back only once the move has:
the refusal names the units that moved into the structure across it.

A unit created beneath a structure can be dated across its withdrawal, or a declaration again,
in the same way, given a `withdrawn_level_id`; one without keeps the refusal it has today.
`level_id` is then its type while the structure stood declared, and `withdrawn_level_id` its
type while it stood withdrawn, each of which that side's rules must hold and the parent must
take on every day. The creation writes its `UnitCreated` at the first day's type, then a
`UnitKindChanged` naming the creation (`created_id`) for each day its type changes, all as one
change. It needs the right to change both structures, as the held move does. The activity shows
it as one change, and so does a plan's drift: the drift result names the units it changed but
leaves out the type changes' dates and types, which the Org Graph's history keeps. Its type change can't be
changed back alone. The creation changes back as one group on its own date, as a held move
does: each type change it wrote is undone on its own day, then the unit retires on its first
day, so it reads as never made. That needs the right to change both structures, and is refused
once the unit has changed since. A withdrawal or declaration the creation crossed changes back
only after the creation has. A change of type needs no
such date: a withdrawal gives every unit it governs a new type, so one dated before it is
refused at the withdrawal day.

A move across structures changes back as one group, needing the same rights. The unit goes
back beneath its old parent, and it and each unit that moved with it go back to the type its
own entry says it held, even where the conversion made two types one. A change back is
refused once a unit has joined or left the moved units since, a later change has overtaken
one, or the structure it goes back to no longer holds a type it held. One entry of the group
can't be changed back alone.

A plan judges its units against today's structures, and an Org Graph unit by the type it
holds today: [team-planning-design.md](team-planning-design.md) says how a plan creates,
retypes and moves units around one.

### The shape of the organisation has a history too

A reorganisation changes the units themselves: what exists, what each is called, where
it sits, even what the levels are named. That is tracked like any other fact.

- **A unit has a stable id.** Its name and its parent are facts about it, each with an
  effective date. A renamed unit is the same unit, and its history reads "was X".
- **Succession is stated, not guessed.** When a plan splits a team or merges two,
  applying it writes `UnitSucceeded`. A reader can follow a team back through a
  reorganisation even when no name survived.
- **Events that belong together say so.** Every event applied from a plan carries that
  plan's approval as its cause. The history can then show one reorganisation as one
  thing, not as forty unrelated edits.
- **Structure reads as of an instant**, the same way the roster does. Last year's team
  profile is read against last year's teams.

### Who may change it

Every member passes the Org Graph's `show?`. The Units view and the history reads need
`show_units?`, as the access table in [authorization.md](../guidelines/authorization.md)
sets out. A manager sees the Units view while anyone below them, at any depth, is active
and not forgotten. Editing the facts Espalia holds is open to:

- **A tenant admin**, always.
- **An Org Graph editor.** A tenant-level role for the people team. An admin gives it,
  and each grant is an event in the tenant's `TenantAccountGrants` stream that says who gave it
  and when.
- **A unit's owners, and the current line above them.** A unit can have several owners,
  with none primary: a product manager and an engineering manager can both own a squad.
  An owner may edit the unit and the units beneath it, structures included, and so may
  anyone they report to, at any depth. A unit with no owner of its own inherits its
  parent's. Retyping a unit needs the right over the structure in force where it sits.
- **A person's manager chain**, for that person's memberships only, while the person is
  active and not forgotten. A design lead can place their designer in a squad they do not own.

Every Org Graph command checks this when a person runs it, and a refusal says who may
make the change. The HRIS sync and the system's own work, such as a retirement moving
its members, run as the system and are not checked.

**Trust, then verify.** No change waits for anyone's acceptance. A manager places their
report in a squad and it is so. What keeps that honest is visibility: every change is an
event with who made it and when, and the Org Graph shows an activity sidebar like the
one a framework has. A unit's owners see what changed in their unit and can change it
back.

Ownership is always stated. It is never derived from reporting lines or from a role in
the unit, because a cross-functional team has no single line to derive it from. When a
unit's last owner leaves, the unit is flagged and inherits its parent's owners until
someone is named. The rights an owner holds follow the reporting line above them; the
ownership itself does not. So a manager change can change who may change a unit without
any change to the unit, and the unit's activity says so
([What changed in a unit](#what-changed-in-a-unit)).

`UnitOwnerAdded` and `UnitOwnerRemoved` live in the structure stream, and any live unit
takes owners, one an HRIS supplies included. An owner leaves when they are removed, or
when they leave the company and their `people` row goes inactive. That is read when the
owners are asked for, so leaving writes no ownership event. A unit nobody up its chain
owns is flagged too (`OrgUnit#needs_owner?`).

### What changed in a unit

`OrgGraph::Projections::UnitActivity` writes one entry per change to a unit or to one of
its memberships into `org_unit_activities`, and `OrgUnitActivity.for_unit(unit_id)` lists
them newest first. Each entry says who made the change, or which provider supplied it,
what it changed from and to, when it took effect and when the Org Graph learned it. A move
between units is an entry in each, naming the other. A succession is an entry in every
unit it names. Each entry keeps its event's `correlation_id`, its cause: the approval a
plan's changes share, or the request that made one direct edit. It keeps `causation_id`
too, though RES rewrites that inside sync handlers, so it names the event that triggered a
handler rather than the cause. An entry also keeps the `plan_id` and `plan_change_id` its
event carried, so an approved change names the plan change behind it.

**One cause reads as one entry.** `OrgUnitActivity.feed(unit_id, page:)` groups a unit's
entries by cause into `OrgUnitActivity::Group`s, newest first, and pages by group, so a
page never splits one. A group's `summary` says what it did in a sentence: "split Payments
into Billing and Ledger" for a succession, otherwise "moved 10 people out and removed 2
people". Its `parts` are the entries underneath. A group needs no table of its own: it is
read from the entries as they stand, so it rebuilds with them. A HiBob sync writes one
cause per run, so a run reads as one entry in each unit it touched.

**Changing it back writes the inverse.** `OrgGraph::ChangeBackHandler` undoes an entry
with a new event that carries `changed_back_id`, the event it reverses. Nothing is
deleted: the feed keeps both, and marks the original with the change that undid it. Ending
a membership puts it back on its earlier terms, a rename takes back the old name, a change
of type takes back the old type, through the same right and fit checks, and a
move goes back where it came from. The inverse takes effect when the original did, so the
fact reads as if the change never happened, unless the caller names a date. It goes through the ordinary handlers under the same actor, so it is refused
wherever the change itself would be. It is refused, too:

- for a change another provider supplied, which belongs in that provider;
- for a change already changed back;
- for a change to a unit retired since, or a move back beneath a parent retired since, which asks for that retirement to be changed back first, naming the unit, or says so where a succession or an HRIS retired it;
- for one a later change to the same fact has overtaken, in any unit it touched, so a
  correction never silently undoes someone else's. The refusal names that change and its date,
  and where another provider supplied it;
- for creating or succeeding a unit, which reshape the structure rather than
  change one fact.
- when the aggregate would write something else, such as ending a moved membership
  because the person has since left.

**A group changes back whole, or not at all.** `change_back_group(cause_id)` undoes every
entry of one cause, across every unit it touched, newest first, so a later part never
blocks an earlier one. Every part must pass the checks above, and a later change counts
against a part only when it came from outside the group. One refused part refuses the lot
and writes nothing. Once one part has been changed back alone, the rest go back one entry
at a time. A part whose change back was itself changed back is in force again, so it goes back
with the rest, unless anything else has changed the same fact since. Its change back takes
effect from the first day its value is in force again, as its change backs and restorations leave
it. It is refused, named, when that day is before the part's own, or after it while another part
of the request changed the same fact, since no single day for its change back leaves that fact
right in between. It is refused too when it went out of force again on a later day, since one
change back can't undo it on every day. An ending or a removal in its chain counts from the
day after its own, as dated history records it, and a change back on the part's own day
withdraws the part with its whole chain
([#1005](https://github.com/espaliahq/espalia/issues/1005)). Where the part and its change back
are dated a day apart, as a membership's start and its ending are, no later day for its change back
fits, so its change back withdraws it on its own day, restoration and all
([#1026](https://github.com/espaliahq/espalia/issues/1026)). That change back can't itself be
changed back, alone or with its group, since dated history doesn't yet bring the withdrawn
restoration back ([#1045](https://github.com/espaliahq/espalia/issues/1045)). A change alone in its request that was
restored this way goes back through its request too.
A unit's feed shows only that unit's parts of a cause, but changing the group
back reverses the cause in every unit it touched, so the sidebar (5.4) must say so. An approved succession is always refused, since it retires a unit. The
inverses share one new cause, so the change-back reads as one entry too.

**A retirement changes back whole** ([#496](https://github.com/espaliahq/espalia/issues/496)).
A unit can't retire while it has live sub-units. Its group holds the unit, the withdrawal of
any structure of its own, and the memberships the retirement ended.

Changing the group back writes `UnitReinstated` for each unit, parents first. Each comes back
beneath the same parent, with the same type and owners, from the retirement's date, so it
reads as never retired. The withdrawn structure is declared again with the same type ids.
Then the members come back on their earlier terms.

Each last day the retirement held back moves first to the day it asked for. It goes no later
than the day before a return, or the day the person joined the unit again. A last day
a leaving set also goes no later than the leaving date now held. A last day set by hand goes
back to where it stood, as a later leaving never moves it. A last day that moved since, or that would not move
later, stays. The change back still runs, and both its preview and the unit's activity say how
many stayed, as a count with no names. `org_graph_change_back_group` returns that count as
`ends_kept`, and `org_graph_activity` previews it as `ends_kept_on_change_back`. The unit's
return lists the retirement's own moves of those ends (`kept_cap_ids`), and the activity marks
them changed back too, so the whole retirement reads as changed back. Each such move says its
last day stayed, its MCP part carries `end_kept: true`, and none offers a change back of its own.
A leaving correction can replace a retirement's move with one of its own. The return then also
lists the retirement's replaced move (`superseded_cap_ids`), and the activity marks it changed
back, lifted or not, without saying its last day stayed.

`UnitRetired` names the withdrawal it made (`withdrawal_id`), and only that structure comes
back. A structure withdrawn by a change of its own stays withdrawn. A retirement written
before retirements named their withdrawal can't tell its own from one made apart from it, so
it is refused when its unit's structure was withdrawn just before it. The structure aggregate
brings back no structure for such a retirement, whoever asks. A structure doesn't come back
with a type id another structure took after the withdrawal, even one that has since let it go,
as history would read that type as the other structure's on the days between.

The change back needs the right to place a unit beneath the parent. It also needs the right
to the structure when one comes back. Both are read again under the lock.

It is refused:

- for a retirement through a succession, whose successors carry on;
- for one an HRIS supplied, or a member an HRIS supplies, named;
- for a unit whose type an HRIS has supplied on any day since its retirement, even one handed
  back since, or whose type was removed on any day since, or whose parent's structure no longer
  holds its type;
- for a parent that gave up its structure over a unit another request retired the same day, or over
  one retired with it that has changed since;
- while the parent is still retired. The refusal says how it went: through a succession,
  or by an HRIS, either of which means it can't come back; or directly;
- while a unit the request moved would go back beneath a parent retired apart from it since, named;
- while a unit the request moved has a type that may no longer sit beneath its old parent;
- while the history holds anyone whose membership the request ended, other than through a retirement,
  as not employed on any day after it ended, even after a return, or whose record gives no date for their
  employment, as bringing them back would cover those days. The refusal says they aren't known to have been
  employed on every day since. That includes someone yet to start, and someone who started later than the day
  after it ended;
- while anyone is still a member of the retired unit, as a retirement that left a membership open would bring it back
  unchecked. Closing that membership, as the [stranded memberships task](../runbooks/org-graph-stranded-memberships.md)
  does, lifts the refusal. That task leaves open the membership of someone since forgotten, so a unit that held one
  can't have its retirement changed back;
- while the history, the structure or the unit activity is rebuilt. The activity is what the change back reads to choose what to bring back, and mid-rebuild it holds only the rows replayed so far.

A retirement whose member the history holds the same way, not employed on some day since, changes back
without them ([#784](https://github.com/espaliahq/espalia/issues/784)). Their membership stays ended, and an
admin can add them back. Before the button, the unit's activity names who will stay out, and says when the unit
will come back empty; after it, the reinstatement says who it was brought back without. `UnitReinstated` carries
their person ids as `left_out_ids`, and `returned_none` when no member it lost came back. A forgotten person
reads as a former member. The page and the write read the same absences; the write reads them again under its
locks, so someone who left after the page loaded stays out too.

No part of the retirement can be changed back alone. Nor can any other change the same
request made to the retired unit, such as renaming it before it retired. Those come back only
with the whole change, as does a unit moved out from under it.

A change the request made to another unit, such as a rename in the same plan, can be changed
back alone, unless the request also declared or withdrew another unit's structure, or moved a
unit between structures. With the whole change, each of those goes back as it would alone,
newest first after the retirement, and needs the same rights. The whole change is refused when
the request changed another structure's types, or when a type change a structure made can't
come back: one a later change has replaced, or one on a unit that has since left the structure,
named. One already changed back alone is passed over. One whose change back was itself
changed back since goes back with the rest, as any group's part does, however many times it
has gone back and forth. One that can't be changed back refuses the whole change, named.

The change back runs through `org_graph_change_back_group` with the retirement's cause. On
the web, the whole-change button on another unit's activity brings it back when the same
request changed that unit too. No web screen reaches a retired unit's own activity yet.

A request that created a unit changes back too. Everything else the request did goes back
first, then the unit retires, a sub-unit before its parent. The retirement takes the latest day
of the parts it undoes, or the day the caller names, which may not be earlier. The unit's
activity reads "Changed back the unit's creation", and the creation is marked changed back.
Retired on its first day, the unit leaves history as if it had never been, so no day shows it
created, renamed or moved; changing that retirement back brings its creation back.
A request that also retired the unit changes back the same way: the retirement goes back on
its own day first, and every later change the request made to the unit goes back on its own
day, which withdraws it. Then the unit retires on its first day, however late the request changed
it, as nothing outside the request changed it. A part changed back on its own day before then leaves
no later day either, however its chain went back and forth, and an owner change restored on a later
day goes with it. A part back in force from a later day keeps the unit live until that day.
When a sub-unit or such a part keeps the unit past its first day, the unit retires on the latest
day they hold: a later change that goes back on its own day adds no day.
A retirement changed back on its own day no longer dates its parent's
last change, and a unit retired on its first day counts no day live in the structure's checks.
It needs the right to change the unit, read again under the lock.

It is refused once anything outside the request has changed the unit: a rename, a member who
joined or left, or a unit placed beneath it. It is also refused beside a change to a unit's own
structure or a move between structures. A creation changes back alone only when it was all its request did.

Every write to a stream holds a lock on it until its transaction ends: the person's stream
for a membership, the tenant's structure stream for the rest. A change-back takes those
locks before it checks anything, the structure's first and then each person's in id
order, so no change to the facts can land between the checks and the inverses.

The feed starts from the Org Graph's first event, so a deploy that adds it rebuilds it
(`REBUILD_ON_DEPLOY=org_graph/unit_activity`) wherever Org Graph events exist. Without that
history a membership's earlier terms would be missing.

The sidebar that shows this is 5.4 ([#137](https://github.com/espaliahq/espalia/issues/137)). It sits beside the opened
unit on a wide screen and below it on a phone, 25 groups a page. A group of one reads as
its part, naming the person it moved; a larger group gives a summary and opens to its
parts. Each says who made it, or which provider supplied it, when it took effect and when
the Org Graph learned it, with any plan reference. "Change it back" appears only where it
would work for the reader: `ChangeBackHandler#refusal` and `#group_refusal` run the same
rules and the same rights the change-back enforces, without locks or writes, and the entry
shows the reason instead. A page checks each whole change once, however many of its parts
it lists. A group that touched other units says how many it changes back.
A refusal only the write can find, such as a person who has since left, still comes back
as a flash. The same feed is `org_graph_activity` over MCP, and `org_graph_change_back` and
`org_graph_change_back_group` write the inverses.

Who was made an Org Graph editor, and who stopped being one, belongs to no unit. It shows
in the organisation's own activity: the sidebar shows it when the tenant has no units yet,
and a link beside a unit's feed opens it. Over MCP it is `org_graph_activity` with no
`unit_id`. A grant can't be changed back from there; the entry says to use the settings.

**A reporting-line change shows where it changed who may change a unit**
([#537](https://github.com/espaliahq/espalia/issues/537)). `OrgGraph::ReportingLineChanges`
finds the manager changes, for an owner of the unit or of a unit above it, or for anyone above
such an owner, read from `org_fact_periods` as the history held it on the day each took
effect. An owner appointed after that day, an owner whose ownership had ended, an owner who
had left and a retired unit give no entry; someone above an owner then, though not now, still
does. A change is a new manager, or none where there was one: a person's first named manager
is not one, even after periods recorded with none, nor is the same manager from another
provider. Each counts from when the Org Graph first learned that manager from that date, by
whichever event: History re-learns a period whenever a later change ends it, and a provider
that takes over restates it. Before the dated walk, it narrows the changes to people ever
above anyone who ever owned the unit or a unit ever above it, visiting each once. The dated
walk runs once a day, not once a change: the units above, their owners and each owner's line
as held that day. So a reorganisation that changes thousands of managers on one day is one
walk a statement. Each statement reads the next candidates the page needs, as many as the
page holds, after the last one the statement before it read, and walks only their days. A
change learned between two statements sorts ahead of both, so the read neither repeats nor
skips a change. Each statement reads the knowledge current when it runs, so a backdated
correction committed mid-read can move an older change across the cursor; it shows correctly
on the next load. The dated walks stop at a cycle and at 64 steps. The statements share 2 seconds, each getting what is left, and none
starts once they are spent. Past that, the first page lists the unit's groups without
reporting-line changes, says they couldn't be loaded and offers no older page; over MCP,
`reporting_lines_unavailable` is true and `next_page` false. A later page can't be cut without them, so it shows no entries, only that notice and a
link back to the first page; over MCP, `page_unavailable` is true too.

The entry has no activity row. The feed derives it when it is read and merges it with the
groups by when the Org Graph learned it, newest first, then cuts the page: 25 entries a page,
groups and changes together, up to page 1,000, which offers no next page. A later page is
refused as bad input: a parameter error over MCP, a 400 on the web. A group learned at the same
moment as a change goes first. For a reader who sees only that who may change it changed,
changes in a row that took effect on the same day merge into one entry before the cut, however
far apart the Org Graph learned them. That entry shows the day and the latest time learned, and
its id is an opaque digest that names no event. A unit with no reporting-line changes pages
exactly as its groups alone do. It can't be changed back: its cause never matches an activity
cause, and the entry says to change the reporting line itself, in its provider when that isn't
Espalia. An admin or Org Graph editor reads whose line changed and who supplied it. Anyone else
who may read the unit learns only that who may change this structure changed, and when, with no
person or provider; over MCP that entry sets `person_id`, `person_name` and `by` to null. A
forgotten owner is named only as a former member, in the full entry, and never by id.

### Keeping a fact current

An HRIS keeps its own facts fresh. A fact Espalia holds stays true only while someone
keeps it so, so each one shows its age.

- **`FactConfirmed` says a fact still holds**, and who said so. It names the fact, a
  membership by its unit or a person fact by its key, and never copies the value, so a
  confirmation can't disagree with the fact. Only a fact Espalia holds, for someone who
  hasn't left, can be confirmed, and a membership only in a live unit. Like any person
  command, a confirmation is refused once the tenant hands the fact or the unit to an
  HRIS, even before the next sync rewrites it.
- **A handover ends a fact's age.** The HRIS's next write names it as the provider, and
  the fact drops out of `org_fact_ages`.
- **A fact is stale** when nobody has changed or confirmed it within the tenant's
  threshold, `Tenant#org_graph_config.staleness_days`, a quarter by default.
- **Age runs from when the Org Graph learned of a change**, not from its effective date,
  so a membership backdated to last year doesn't arrive already stale.
- `OrgGraph::Projections::FactAges` keeps each fact's last change and confirmation in
  `org_fact_ages`, and `OrgFactAge.stale(tenant)` lists the stale ones, oldest first. A
  leaver's facts are never listed, nor a membership of a retired unit. Changing one half
  of a pair, such as a site, leaves the other half's age alone.

- **A stale fact shows a quiet flag** ([#142](https://github.com/espaliahq/espalia/issues/142)):
  "Not confirmed since" a date, and who last checked it. It shows in the Units view's member
  rows, the unit drawer's member list and the person drawer's teams and employment.
  `OrgGraph::StaleFacts` reads them for the people on screen, and nothing shows when
  nothing is stale.
- **"Still true" confirms a fact as of today.** Whoever may change a membership may confirm
  it; a person's own facts take an admin or Org Graph editor (`OrgGraphPolicy::Confirmations`).
  A pair, such as site and country, is confirmed together. MCP confirms through
  `org_graph_confirm_fact`, and `org_graph_person_get` says which facts are stale.
- **An HRIS-held fact is never flagged**, since each sync confirms it. The person drawer
  says so.

Units' own facts, their names and parents, have no confirmation yet, and the person's
history doesn't show confirmations.

### What happens to `people`

The identifier columns stay as they are: mutable, written by the sync, and the only place
a name or an email is stored. The other columns become a projection of the person's
stream.

In practice that means `job_title`, `manager_id` and `status`, one tenant at a time. A
tenant is cut over once every person has a stream that starts with `PersonRecorded` and a
rebuild reproduces every row ([runbook](../runbooks/org-graph-people-cutover.md)). A
tenant's first HRIS sync cuts it over, its people and then its Person Development, before
it writes anyone. If either cut-over refuses, that sync writes nothing and the next sync
tries again as the first. If the Org Graph is rebuilding its structure or a projection the
cut-over writes, or another job is holding off the cut-over, the first sync waits and runs
later. Any other sync on a tenant that isn't fed is refused. When the sync creates a
person's row it sets their first `job_title` and `status`; from then on the projection
writes `job_title`, `manager_id` and `status`. The sync also writes `department` to the
row; a person's level is their level fact alone. Nothing writes `level_id` or `role_id`: a person's role
and level in a framework live in Person Development. Once a tenant is fed, Person
Development's assignments, role and level moves, offboarding and reporting managers follow
the Org Graph ([runbook](../runbooks/org-graph-person-development-cutover.md)).

The existing Person Development events (`PersonRoleChanged`, `PersonLevelChanged`,
`ReportingManagerRecorded`) are about a person's place in a framework and stay. They
exist only for people mapped to a framework role, which is why they cannot serve as the
Org Graph.

The flow is HRIS, then Org Graph, then Person Development. The sync writes the Org Graph
and issues no Person Development commands. A handler on the Org Graph's events applies the
title mapping and issues them, so there is one write path whichever provider supplies a
fact. A sync for a tenant whose people the Org Graph doesn't hold, or whose Person
Development it doesn't feed, refuses to write until the tenant is cut over to both.

## How the sync writes

Today the adapter assigns attributes and saves. Instead it compares each incoming row
with the Org Graph's current projection and issues a command for each difference. A sync
that finds nothing changed writes nothing.

A person who disappears from the HRIS gets `PersonLeft` once, dated by the first sync
that misses them. For someone recorded as employed whose start date is still ahead, it
is dated by that start date, since nobody leaves before they start; a pending hire who
disappears leaves on the date of the sync. Someone who comes back keeps their stream and
gets `PersonReturned`; the earlier `PersonLeft` stays in history as what we believed then.

A leaving date after the sync's day waits until that day comes
([#943](https://github.com/espaliahq/espalia/issues/943)). Someone a sync first sees as
left with a later date leaves on the sync's day, as before, and the stream records
`UpcomingLeavingDateRecorded` with the later date. A sync that sends a later date for a
leaver records the same event and leaves the leaving date where it is. HiBob stops
returning most people soon after they leave, so without it the date would stay at the
sync's day for good. The upcoming date stands when a sync sends no date or stops
returning the person. It gives way to:

- a different later date, which replaces it;
- the leaving date the stream already records, which drops the upcoming date
  (`UpcomingLeavingDateDropped`, reason `superseded`);
- a different date on or before the sync's day, which a sync corrects to as before. The
  corrected `PersonLeft` clears the upcoming date, so no drop event is written;
- a later date that a floor on the leaving rules out, which is never recorded and drops
  any upcoming date. For someone who has started, a start still ahead is no floor: they
  leave on the sync's day, and a later date HiBob sends is recorded and written on its day
  like any other. A hire who never started keeps the leaving where the first sync put it,
  so a date before their start is never recorded;
- a return, a marking or the person being forgotten, each of which clears it;
- disconnecting the HRIS or saving another account, after which
  `OrgGraph::DropDisconnectedUpcomingLeavingsJob` drops every date that HRIS sent with
  reason `disconnected`, keeping any the new account has sent since.

A sync records no upcoming date once the HRIS settings it began with have changed: it
asks, under the tenant's lock, inside the person's transaction. Each date it records carries
the keyed digest of the HRIS account it ran under (`connection_digest`). On the date's day
the job drops one another account sent, with reason `disconnected`, rather than write it;
a date recorded before syncs carried the digest counts as the current account's. The first
sync to send that date again under an account records it once more with the digest, keeping the
day it first arrived (`upcoming_since` on the event). Once the new account has sent it, a drop
for the old account keeps it.

`OrgGraph::ApplyUpcomingLeavingsJob` runs hourly and writes each date on its tenant's own
day (`Tenant#today`). It writes through `CommandHandler#apply_upcoming_leaving`, the same
correction a sync makes, so every date check still runs, and the `PersonLeft` it writes
carries `upcoming_since`, the day the date arrived. If the provider no longer supplies the
person's status, the job drops the date with reason `refused` and reports it. For a tenant whose
HRIS sync is off, or that has no HRIS connected, it writes nothing: its dates wait, and the
first run once the sync is on again writes those due. It still drops a due date as `refused`
there once the provider no longer supplies the person's status. It reads the switch for each
person, once their stream is locked (`Tenant#saved_hris_sync`), so a sync turned off mid-run
writes nothing after. It finds the
dates due in `org_graph/upcoming_leavings`, so it skips a tenant while that projection or
`org_graph/structure` rebuilds, or while its people cut-over runs, and writes their dates
on the next run. Retention reads `OrgLeaver`, which an upcoming date doesn't touch, so a
leaver counts from the date the stream records until the job writes the later one.
`org_graph_person_get` shows it as `upcoming_leaving`.

A failed or partial sync marks no missing person as left, in the Org Graph or in
`Person.status`, so both read the same set of absent people. Someone HiBob still returns
as inactive is Pass 2b's, and leaves unless the brake holds. A sync is failed or partial when any of these holds
([#51](https://github.com/espaliahq/espalia/issues/51#issuecomment-6856499516)):

- the request fails;
- the response is empty;
- the response has no employee list, or carries a cursor (HiBob never pages it);
- the employed people missing from the response, together with the employed people it
  marks inactive, are more than 10% of the tenant's employed HRIS-held people **and**
  more than 5 people (the brake). People already inactive in `Person.status` do not
  count towards it. The sync result reports the counts and the thresholds.

A response that passes those tests and omits a few people, at or below the brake, is not
partial: those people have left. The brake is deliberate: a partial response looks
exactly like a mass leaving, and a leaving stays in history. The next sync decides
afresh. There is no override or per-tenant setting; a story for a manual override can
follow if a real mass leaving ever needs one.

Every tenant the sync runs for is cut over (story 1.4) and fed (story 9.1), so the stream is
the only writer of `status`. Pass 3 does not mark a person inactive around a failed absence
write, and nothing retries within the run. The failure delays offboarding by one sync and is
reported in the result's errors. The next sync decides absence afresh and writes the
`PersonLeft`, dated that day, which marks them inactive, and the feed offboards them. If
that sync is empty, trips the brake or fails the write again, the one after tries.

Leaving ends every open membership on the leaving date (story 2.5).
`OrgGraph::SyncHandlers::LeaverMemberships` runs on `PersonLeft`, as the system, and ends each from the person's stream in the leaving's
transaction, with the leaving as each end's cause. A membership that changed after a backdated
leaving ends on the day it changed. A later `PersonLeft` that corrects the date moves each end the
leaving made to the new date with a `MembershipEndMoved` caused by the correction, never before the
membership's last change. A move to a later date stops at its unit's retirement; a move to an earlier
date doesn't look at the retirement, so an end can stay past a retirement dated before it. An end
someone set or changed by hand stays.
A returner comes back with no membership, and a new person appears with none. No position is
created for anyone automatically. A leaver who was a unit's only owner leaves it flagged as having
none, as [Who may change it](#who-may-change-it) describes; leaving writes no ownership event.

A tenant admin or Org Graph editor can mark someone as left, or as returned, when Espalia
holds their employment status ([#700](https://github.com/espaliahq/espalia/issues/700)).
They do it from the person drawer, or over MCP with `org_graph_record_leaving` and
`org_graph_record_return`, each of which waits for approval in the app, as a change to someone
else's access does. Both go through `OrgGraph::CommandHandler#mark_left` and
`#mark_returned`, which write the same `PersonLeft` and `PersonReturned` a sync writes, with
provider `espalia` and `marked_by_id` naming who marked it. So the same subscribers end their
access, memberships and cycles, and the activity read shows who marked whom. An admin whose
login has no person leaves `marked_by_id` empty, so the activity read shows Espalia as having
marked it. The handler refuses:

- a tenant whose people the Org Graph doesn't hold yet;
- someone whose status an HRIS supplies, and someone forgotten;
- marking yourself, or a login with no person that carries your address;
- an editor marking someone whose leaving would end an admin's access, admitted or not.
  Only a tenant admin can. `Person#reaches_admin?` reads the same logins the last-admin check
  counts. The operations check it before reading anything else about the person, once the
  caller holds the base right, and the handler checks it again under its lock, and once more
  after the marking is written, under the lock a role change holds, with the person read afresh;
- a leaving that would leave the tenant with no admitted admin, counted as
  `HrisSyncIssue.check_no_admin` counts them, inside the leaving's transaction. Marked
  leavings and returns take turns on one lock per tenant, so each sees the last one's ending.
  Every leaving of someone active checks again once it is written, under the lock a role change
  holds while it counts admins and with the person read afresh, so the two see each other. A sync can still
  land beside one, so the leaving then runs `check_no_admin` itself and raises the issue if no
  admin remains;
- a date after today, before they started, or early enough that they would already be due
  for forgetting. The refusal names the earliest date allowed. A return can't be dated before
  the leaving.

Someone a projected tenant never recorded is first recorded from their row, as the cut-over
records it, then left, in one transaction; a refused leaving records nothing. Only someone
active whom no HRIS carries is recorded this way; anyone else is refused. Marking a leaver
again with another date corrects the date, whoever wrote the leaving; the memberships the
first leaving ended move with it, as leaving describes above, and the tool and the drawer both say so. Both operations return
the date the Org Graph now holds, never the one asked for. Marking a leaver again with the date
already held writes nothing, and the tool and the drawer both say nothing changed. Marking
someone returned who hasn't left is refused with "They haven't left".

A return brings back their access but not their memberships or cycles, and no token from
before. A leaving takes effect the day after its date, so a return dated on the leaving date
is recorded for that next day: History holds both on one day, and the later write wins, so
every read shows them as never having left, while History and activity keep both entries.
The drawer's notice and the tool's result give the date recorded. A later leaving can't take
effect before the latest standing return; one dated the day before it takes effect with it and
withdraws it, so after a same-day undo an admin can still end their access that day. Nor can it
go before the leaving that return followed, which a sync's return dated on its own leaving day
would otherwise allow. Once a
return is withdrawn, the memberships the leaving before it ended are that leaving's again, so a
correction moves them. That leaving stays the floor only while one of them has changed since the
return, as that one can't move. A later leaving dated on or after the withdrawn return brings it
back, its memberships end on the leaving before it again, and History shows the return as learned
when that leaving was. While it stays withdrawn, and after any later return, History dates that
absence from the leaving before it, or from the withdrawing leaving if that one is earlier still,
as the memberships do. A sync's leaving dated
before the latest standing return is recorded on the sync's day, and a sync's correction to a date before
it is ignored; only a marking may be dated the day before it. A hire who left before starting can't be returned; they are recorded again as a hire.
Once an HRIS adopts their row and holds the fact, its sync overrules the marked status. It
doesn't date that leaving before a standing return: the leaving takes the sync's day.

A return recorded while the person is already back replaces the one before it. History then reads as if the earlier return was never recorded. A return holds the person employed on every day from its date, so it also erases any leaving, or pending record, dated after it.

The person aggregate settles the start date in the same command, so History and the aggregate agree on it. It sorts each start when the return settles it, against the leaving as the stream then holds it, so a corrected leaving re-sorts every start recorded before it. A start dated on or before the leaving corrects the first spell, and a later one starts the new spell. A return dated by the day after the leaving cancels that leaving, and the start goes back to the first spell's, with any correction made since. If no start was held then, it goes to the start History reads. A later return takes the latest start recorded since the leaving and dated after it. After a leaving recorded with no date there is no first spell, so every start since the leaving counts. The settled start is never later than the return, and never before an absence History still reads: either gives way to the return's own date. With no start to settle on, the start held stays if History shows it.

The settle is a `StartDateChanged` marked `settles_return`, and it keeps the provider that set the date. History drops a start recorded under the return it replaces, or while the person was away, so the aggregate folds the person's status events as History does and writes the settle unless History already reads the start the aggregate holds. A stream recorded before this keeps its earlier reading until its next corrected return.

While someone is away, the aggregate holds two starts: the one recorded, which the next spell takes on a return, and the one History shows, the start of the spell their leaving closed ([#1115](https://github.com/espaliahq/espalia/issues/1115)). A start recorded since the leaving and dated after it leaves no floor of its own, so a correction to the leaving is held to the start History shows. That holds while a return stands too ([#1178](https://github.com/espaliahq/espalia/issues/1178)): a leaving on or after the return closes the time back it opened, so it can't fall before the start History shows for that time back. A leaving dated before the return withdraws it instead, so only the return's own floors bind it, and the refusal for a date between the return and that start names the date that would withdraw the return. A start recorded in the withdrawn time back goes with it: the recorded start falls back to the one that stood when the return was recorded, and a later leaving that brings the return back brings that start back with it. The withdrawn return also keeps the start History showed for its time back ([#1196](https://github.com/espaliahq/espalia/issues/1196)). A leaving on or after it brings the return back and closes that time back again, so it can't fall before that start; a marking is refused and names it, and a sync's date is held at the leaving the stream holds. A sync can't withdraw a return, so it holds such a date at the leaving the stream holds.

Once a corrected return stands, no start change may leave a day that holds a fact recorded under the return outside employment in History: the aggregate writes the start on a copy and folds it, as it does for a later return. A start dated before an absence History still reads, or after the return, is held off even when it strands no fact, since either would move the settled start off the return. Every HRIS sync resends its start, so from an HRIS a held-off start writes nothing, and from Espalia it is refused, naming the absence, the return or the fact. The HRIS's start is then held nowhere until [#1028](https://github.com/espaliahq/espalia/issues/1028) decides where it goes.

An admin or Org Graph editor corrects a return, or a start date, from the person drawer or over MCP with `org_graph_correct_return` and `org_graph_correct_start_date` ([#1035](https://github.com/espaliahq/espalia/issues/1035)). Both wait for approval in the app, take the same right as a marked return, and refuse someone correcting their own record. They go through `OrgGraph::CommandHandler#correct_return` and `#correct_start_date`, which run under the same lock and checks as a marking. A corrected return can't go before the leaving it followed, nor after today. A start held after that leaving is the day they came back, so it moves with the return, and the notice and the tool say so. One on that leaving's date is recorded for the next day, which cancels the leaving in History: the start then goes back to the first spell's instead of moving. A correction can't go earlier: to undo the leaving otherwise, change it back. A start date is corrected only for a hire yet to start, or someone at work who has never left: History reads no one else's start, so every start the command takes is the one History then shows. Correcting a start after a leaving waits on History holding each spell's start ([#1028](https://github.com/espaliahq/espalia/issues/1028)). A start can't be after today for someone who has started, and a hire who left before starting is recorded again rather than corrected. Both corrections carry the date the caller read, and are refused, naming the date now held, when it has changed since. Every other refusal is the aggregate's, word for word.

A corrected return is refused when a membership or fact recorded under the returns since the leaving would fall out of employment. The aggregate writes the return and its settle on a copy of itself and folds the result as History does, so the refusal follows History rather than a rule of its own. A fact on a day History read as employed must still read so. Only facts History still holds count: a membership changed back on its own date is withdrawn, and an end the system moved was never recorded by anyone. The refusal names the earliest such fact and writes nothing. `OrgGraph::PersonStatusSequencesTest` tries every sequence of three status commands over six dates and holds each accepted step to History. If change back ever learns to undo a return, it must undo the settle with it.

The first sync after this ships writes `PersonRecorded` for everyone. Nothing earlier can
be reconstructed.

## Reading as of an instant (R4)

Each fact has two times: when it took effect, and when the Org Graph learned it. A history
projection keeps one row per fact, per period of validity, per time learned. A correction
adds a row with a later learned time. It never overwrites the row it corrects, or the Org
Graph could no longer say what it knew before. From it:

- `OrgGraph::AsOf` gives the roster, the structure, its kinds of unit and the memberships
  in effect on a day. Each kind comes with its provider and where it may sit.
  By default it reads what the Org Graph knows now, so a later day includes the changes
  already recorded for it: a hire who starts then, a move or a leaving scheduled for it.
  With `known_on` it reads what was known at the end of that day in the tenant's time zone
  (#469), so for a tenant in Sydney a fact learned that afternoon counts as known that day.
  People come back as
  ids, and callers join names, so a forgotten person reads as a former member. MCP clients
  read it through `org_graph_as_of`. Its summary names no one and is open to tenant members
  who may open the Units view; its full mode, with each
  unit's owners, each person's facts and every membership, is open to tenant admins and
  Org Graph editors. Beside the live units, the class gives the units
  retired by that day, as each last stood, and the successions recorded, each held apart,
  and the ids of the people who had left by then, whom the roster drops. Team Planning's
  status read uses them; `org_graph_as_of` leaves them out, and
  `org_graph_changes_between` reports retirements and successions over MCP.
- `OrgGraph::ChangesBetween` lists what changed between two days as typed changes: joined
  and left; a person's fact changed; a membership started, ended or changed; a move from
  one unit to another; a unit created, renamed, moved, given a new type, retired or succeeded; an owner added
  or removed. Each carries the day it first holds, when it was learned, its provider and its
  event, so a headcount walk or "compare with a date" can group and count them. A joining
  carries every fact, membership and unit ownership the person holds on their first day, as most are recorded while they
  are pending. By effective
  date it lists what took effect after the first day, up to and including the last: the
  steps from `AsOf` on one day to `AsOf` on the other, with the same `known_on`. By learned
  date it lists what the Org Graph learned after the end of the first day, up to the end
  of the last, each read at the end of the day in the tenant's time zone as `known_on` is, whatever day it took effect. A
  change it learned before the window and no longer believes, such as one changed back on
  its own day or a value a correction replaced, comes back `withdrawn`, and the summary
  counts it apart. A correction to an earlier value leaves a later change standing unless
  it turns that change into another kind or into no change at all. MCP clients read it
  through `org_graph_changes_between`. Its summary counts changes by kind and is open to
  tenant members who may open the Units view; its full
  mode lists each change and is open to tenant admins and Org Graph editors.
- The Units view's "Compare with a date" (5.7) reads through `ChangesBetween`, in either
  mode. `OrgGraph::DateComparison` marks units new, renamed, moved, given a new type or succeeded in today's
  tree, lists who joined, left or moved on each unit's card, counts each kind and lists the
  units retired in the window. The window lives in the URL, so a comparison can be shared.
  Every link, form and redirect on the Units view and its drawers carries it
  (`OrgGraphComparison`, `Views::Tenant::OrgGraph::KeepsComparison`), so no action there
  drops it; only Clear does.

"As of" is by the time the Org Graph learned a fact. A plan pinned to last Tuesday sees what
was known last Tuesday, even if a backdated correction arrived since. The correction
shows up as drift.

The projection is `org_graph/history`, and it writes one table, `org_fact_periods`. A row
names its subject (a person, a unit, a succession or a kind of unit, by id), the fact, a key (the unit,
for a membership; the person, for a unit's owner; empty otherwise), the value and its
provider. Two windows place it:

- `effective_from` to `effective_to`, the days the value held. The end is exclusive, and
  open while the value still holds.
- `learned_at` to `superseded_at`, the time the Org Graph believed the row. An event that
  changes a period supersedes it at the event's time and adds its replacement. A row is
  edited only to close it, by setting `superseded_at` and the superseding event; its value
  and dates never change, so `known_at(instant)` and `in_effect_on(date)` are plain range
  checks.

The dates follow the events:

- A membership's end, a unit's retirement, an owner's removal and a leaving date are each
  the last day, so the next period starts the day after.
- A leaving ends whatever came after it: a later status, or a return dated after it.
- A return dated before a leaving takes effect cancels the leaving, as the person holds
  them employed from then on. A read as known before the return still shows the leaving.
  A leaving recorded with no date is cancelled the same way. The memberships the leaving
  ended stay ended, as on any return.
- A move ends one membership and starts the other on the same date.
- Employment starts on the held start date when there is one. A start date before the
  latest leaving belongs to an earlier spell and changes nothing.
- A return restores nothing: a membership ended by leaving stays ended.
- A change-back on the same date as the change it reverses withdraws that change, as
  though it never took effect. On a later date it is an ordinary change.
- `PersonForgotten` changes nothing here. The rows hold ids, and the history stays.
- A kind of unit has one fact, `kind`: its name, its place in the list, its provider
  and, once stated, its rules. Removing the kind ends it. Older streams can date a change
  to the kinds before an earlier one; a kind's change then starts on its last change's
  date, so the order of events decides. A new change dated after today, or before the
  latest one dated today or earlier, is refused.
- A unit placed from a past date must fit its kind's rules on every day the placement
  holds, as this history shows them, not only today's. So a Squad can't move under a
  Squad dated before the day Squads may nest. A day before the unit's kind, or its
  parent's, joined the list isn't checked, so an HRIS backfill dated before a kind was
  added still lands.
- A change to the kinds dated in the past, or to who provides one, covers every placement
  held since its date, including placements that later moves or retirements ended. So
  Squads can't stop nesting from a day a Squad still sat under another, and a kind can't
  pass to an HRIS from a day one of its units sat where the HRIS rule forbids. A unit
  still holds its place on the day it retires. The refusal names the unit and the first
  day it no longer sat there, and the change can be dated from that day.

Three rules hold across history, `AsOf`, `ChangesBetween` and the live tables
(`org_memberships`, the `people` columns). First, a fact dated before one already held
fills in the days before it and leaves the later fact in force; on the same date, the
fact learned last wins. Second, a membership counts on its end date and not the day
after, and a move counts the person in the new unit only, from its date.
Third, a change-back on the same date as the change it reverses withdraws that change in
`org_memberships` and the person aggregate too, so terms the change replaced come back
there as they do in history. Both fold memberships through `OrgGraph::MembershipFold`.

Production already holds events of every type it reads, so the deploy that ships it needs
`REBUILD_ON_DEPLOY=org_graph/history` to fill it. Without it, predeploy's `verify` stops
the deploy.

## Applying a change (R6)

Facts Espalia holds change in two ways. Both issue the same commands.

- **From a plan.** Approval applies the plan's changes, each tagged with the change it
  came from.
- **Directly.** Someone permitted edits the structure. A first version needs little
  here, because a first plan applied whole creates the structure.

Every command takes the plan change it came from as two opaque ids, `plan_id` and
`plan_change_id`, and writes both on each event it produces. A retirement's member
moves carry them too. A direct edit carries neither, nor does any event written before
the reference existed. The Org Graph never reads them.

The Org Graph Operations for the changes a plan makes take the same reference and a cause
([#193](https://github.com/espaliahq/espalia/issues/193)). They refuse it unless the caller may apply
that plan's changes, which nobody may until the may-approve right (Team Planning 8.1).

The approval is the cause. A handler built with `cause_id:` gives every event it writes,
a sync handler's included, that id as its `correlation_id`. Without one, events keep the
request's, so one direct edit still reads as one change. The activity feed groups by
`correlation_id`. Undoing a change is a new change with its own cause.

Either way the change carries an effective date, so a move can be recorded as having
happened on the first of the month. A change may be backdated, but a fact's dates stay in
order: a membership can't end before its latest change or restart before the last one
ended, and a unit can't change before it was created, retire before its latest change, or
sit beneath a parent that didn't yet exist.

Facts another provider holds cannot be changed here. They change when the sync says so.
Every person command is refused unless its provider holds what it writes: the tenant's
setting for that kind of fact, or for a membership, its unit's own provider. A unit keeps
the provider it was created with, which was its level's then, and a membership moves only
into a unit the same provider supplies. The setting reaches only people who carry that
provider's external id: anyone else, added by hand or with an account, is Espalia's for
every fact, so Espalia edits them and the sync never writes them. The error names the
provider that does. The sync reports a refused person and carries on with the rest.

## Providers and provenance (R5)

Each kind of fact names its provider, per tenant. For structure the setting is per
taxonomy level, so an HRIS can own departments and teams while Espalia holds the squads
beneath them.

The setting lives in the structure stream as `LevelProviderSet` and `FactProviderSet`,
so each change keeps its date and who made it. A fact or a level has exactly one
provider, and it's Espalia until another is set. A unit comes from its level's provider,
and the levels an HRIS provides sit above every level Espalia holds. That check on the
setting replaces the first version's check on each unit. A level that holds live units
keeps its provider until a handover (6.8) moves it. A new level names its provider when
the taxonomy adds it, so a level can be added above one an HRIS provides.

The kinds of person fact, each naming the events it covers:

| Kind | Events |
|---|---|
| `employment_status` | `PersonJoined`, `PersonLeft`, `PersonReturned`, `StartDateChanged` |
| `title`, `level`, `manager`, `cost_centre` | `TitleChanged`, `LevelChanged`, `ManagerChanged`, `CostCentreChanged` |
| `site` | `SiteChanged` (site and country) |
| `employment` | `EmploymentChanged` (FTE and type) |

The HiBob sync writes `employment_status`, `title`, `level`, `manager`, `site` and `employment`. Each must name the HRIS as its provider, or its writes are refused; how it comes to is below. `cost_centre` stays Espalia's until the field mapping (6.4) names a field.

An HRIS supplies some facts by default: employment status, title, level, manager, site
and employment
(`OrgGraph::StructureAggregate::HRIS_FACTS`). Saving a configured HRIS hands it each of
those whose provider nobody has chosen, and a predeploy task does the same for tenants
already connected. This records what was already true, since the sync has always
overwritten those columns on `people`; it is not a handover. A fact whose provider was
ever chosen keeps it, so a re-run reaches only facts added to the list since.
Disconnecting hands nothing back: that is a handover too.

The field a fact is read from is part of the same setting: `FactProviderSet` carries `fields`, so naming a field names its provider too. Cost centre and a site's country can be mapped today.

When a provider is added for a fact Espalia has been holding, the two are compared.
Agreement is silent. A disagreement is listed for someone to resolve, and the provider's
value becomes the Org Graph.

### Which HRIS field a fact comes from

A fact the HRIS provides names the field it is read from, per tenant. Common facts
start with a sensible default, such as the HRIS's own job title and department fields.
An admin can choose another.

- **Fields are chosen from a list, never typed.** The settings screen reads the HRIS's
  field catalogue and offers its fields by name. Nobody pastes a field id.
- **A structure level names one field.** When the HRIS provides a level, each distinct
  value of its field is a unit at that level, and a person's value is their membership.
  A blank value means the person has no unit at that level.
- **The screen shows what a field gives before it is chosen:** how many units, how many
  people, how many blank. A field that yields one unit per person is plainly the wrong
  one.
- **A unit sits under the unit above that its people share.** The HRIS states no parent,
  so the parent is read from the people.
- **Levels the HRIS provides sit above every level Espalia holds.** Espalia's units can
  hang beneath a mirrored unit. A mirrored unit never hangs beneath one of Espalia's.
- **An HRIS field gives one unit per person per level.** It carries no allocation and no
  role. A person split across two teams can only be held by Espalia.
- **Choosing a field for a level Espalia has been holding is a handover.** The two are
  compared as above, and the disagreements are listed. Each unit's match is suggested by
  name and confirmed by a person (6.8, below).

A list field keeps a unit through a rename. Its values have ids of their own, so the
unit's external reference is the value's id, prefixed with the field's path
(`work.department/261985129`) so two levels' values can never collide. A new label is
`UnitRenamed`: the history reads "was X". A free-text field has only its text, which
becomes the reference in the same way. A renamed value there looks
like one unit emptying and another appearing, and the Org Graph does not infer a link.
Someone can state the succession. The screen says which kind each field is.

#### How a sync mirrors a level (6.7)

`Hris::LevelMirror` runs after the people are recorded, one level at a time, top first.

- **Withheld is not blank.** A record that leaves the field out changes nothing for that
  person. A field sent empty ends their membership at the level.
- **Units come and go with the list.** A value someone holds is created as a unit. A
  list item that is archived or gone retires its unit, and the memberships it held end
  with it. A text value retires once nobody holds it and no record withheld the field.
- **A hand-added person keeps their place.** Espalia may put someone the HRIS doesn't
  know into a mirrored unit, and the sync never touches that membership.
- **A parent needs every voice and two syncs.** A unit sits under the unit above only
  when all its people with a value there agree. A unit nobody reads a parent for keeps
  the one it has. A new parent is written only when two syncs in a row read the same
  one; the first reading waits in `hris_unit_parent_proposals`.
- **Brakes.** Ended memberships and retired units each stop at the absence brake people
  have: more than 10% and more than five, and none of that kind is written. The members a
  retiring unit still holds count as ended memberships, so a tripped membership brake
  holds those retirements back too. A sync that can't read the field lists mirrors nothing.
- **One cause per change.** Each unit change and each person's membership change is its
  own correlation, written by SYSTEM with the HRIS as provider and dated the sync's day.

A unit whose people sit under different units above keeps its parent and is listed in
the sync's result as split, for someone to resolve. Espalia never picks a majority.

A parent read inside a unit's own structure ([#494](https://github.com/espaliahq/espalia/issues/494))
is never written, since the HRIS's types belong to the organisation's structure. A new unit starts with
no parent and an existing one keeps its own. Each is kept as a sync issue, shown to admins on
the HRIS page and in the unit's drawer, until a sync no longer reads it there.

#### Handing a level over, and back (6.8)

`Hris::LevelHandover` compares a level Espalia holds with the field it would come from,
then switches it. The operations are `integrations_hris_level_handover` (the comparison),
`integrations_hand_over_hris_level` and `integrations_hand_back_hris_level`. The settings
screen (6.9, below) hosts them.

- **Suggested by name, confirmed by a person.** Each unit gets the value whose label
  matches its name, and the values its members hold, with how many hold each. Nothing is
  matched until an admin confirms a value for the unit.
- **Every unit is resolved first.** A unit with no value is succeeded into a matched unit,
  which moves its members there, or retired. The comparison also lists values with no
  unit, people whose value differs from their unit, people the HRIS sends blank, and
  people added by hand. Those may stand: the switch moves, ends or keeps them as a sync
  would. A value matches one unit only, and a unit that can't retire today (it has live
  sub-units, or a change dated later) blocks the switch until someone deals with it.
- **Every unit must still fit.** A level an HRIS provides sits only beneath the HRIS
  kind its list names (by default, the HRIS level directly above it), so the switch is
  refused, naming the units, while one sits elsewhere. Move those units first. Adding an HRIS level between two others is refused
  the same way.
- **One cause, one transaction.** The switch records the field as the level's source,
  gives each matched unit its value (`UnitHandedOver`), writes each succession and
  retirement, hands the HRIS the memberships of the people it reads, and mirrors the
  field once. A failure anywhere writes nothing. A new unit has no parent until a sync
  reads one. Each unit's feed shows the handover as one entry under that cause, naming
  the provider and the field it now comes from, never the value; handing back reads the
  same way.
- **A fingerprint refuses a stale comparison.** It covers the field's values, the units,
  the memberships, the matches and the resolutions. The switch is refused if any of them
  changed since the admin read it.
- **The brake asks for a count.** The comparison counts the memberships the switch ends
  with nothing in their place, and the units it retires. Over the brake, the switch goes
  ahead only when the caller passes both counts exactly as the comparison gave them, as
  forgetting confirms its count. The sync's own brake is unchanged.
- **Over MCP only with approval.** The comparison is a plain read. Both switches need
  in-app approval and the comparison's fingerprint, so an agent cannot switch on a
  comparison nobody read.
- **Handing back undoes no history.** The level and its units become Espalia's again and
  lose their references. Units and memberships stay as they are; successions and
  retirements made by the handover stand. The brake does not apply in reverse.

#### The settings screen (6.9)

`/tenant/org_graph/settings` gathers the Org Graph's settings on one page
([#126](https://github.com/espaliahq/espalia/issues/126)). A tenant admin and an Org Graph
editor reach it, and the Units view links to it. An editor sees it in the app's own layout,
with the unit types and freshness only: they add, arrange and remove types and set the
staleness threshold, but see no Sources panel, field picker, handover, forgetting or editors
([#781](https://github.com/espaliahq/espalia/issues/781)). On each type whose source an admin
would choose, the editor reads "A tenant admin chooses where this type is read from." That is
an empty type while an HRIS is connected (the admin picks its field), an empty type an HRIS
supplies (the admin hands it back), and a type holding units that an HRIS supplies or could
take over (the admin hands it over or back)
([#804](https://github.com/espaliahq/espalia/issues/804)). Each panel writes through the
Operations above, so the screen and MCP share one implementation.

- **Where each fact comes from.** Each fact's provider, and, for a fact the HRIS supplies,
  the field it is read from. A field is previewed before it is chosen.
- **Unit types.** Each unit type's provider and the live units it holds, named. An empty type is read from a field
  directly. An admin adds a type, which starts at the bottom, and ticks the types each one can sit
  under, and whether it can sit at the top ([#390](https://github.com/espaliahq/espalia/issues/390)).
  The form carries the rules it was drawn with, so a page left open can't undo another admin's change.
  A type an HRIS supplies sits at the top, or under one type above it that the HRIS supplies. A save
  that would leave live units where they no longer fit is refused, naming them; move them first.
  An admin removes a type Espalia holds that no unit has ever held, retired units included
  ([#148](https://github.com/espaliahq/espalia/issues/148)). Such a row has no Remove, and
  names the retired units it held. The Org Graph itself is less strict
  ([#494](https://github.com/espaliahq/espalia/issues/494)): a type goes, dated, once no unit,
  live or retired, holds it on that date or after, and no live plan places a unit it created
  at it, so a tenant-wide type can retire after its units move into a unit's own structure. Earlier days keep it, and reading as of one shows it
  by name. A removal dated before the last day a unit held it is refused, naming that day. The
  panel follows in a later change. Remove sits in the row's kebab menu and asks first. A type an HRIS provides is handed back first, and the last
  type stays.
- **Handing a level over.** A level with units is compared with a field. Each unit gets
  one call: match a value, succeed into another unit, or retire. The calls start from the
  suggested value, and the switch appears only once the calls are compared and nothing is
  left to decide. The switch carries that comparison's fingerprint, and over the brake it
  asks for both counts. A level the HRIS holds is handed back from the same panel.
- **Keeping facts fresh.** The staleness threshold, and how many facts have passed it.
- **Forgetting.** The retention period, who reaches their date today, and the schedule.
  Without a forgetting key the panel says forgetting isn't set up and offers no switch.
  There is no button to forget one person.
- **Who may edit.** The Org Graph editors, added and removed by name, each with the date
  it took effect and who added them.

Frames that read the HRIS load eagerly, so the page never waits on it.

#### What the sync needs for this

The HiBob adapter is most of the way there, and the gaps are small.

- It can already read the field catalogue and the named lists. Nothing calls either yet.
- It requests a fixed set of fields, with department the only structural one, plus the
  level field and the fields the tenant's mapping names (6.4).
- The level field is set by pasting its raw id. The picker replaces that.
- It asks for both the stored value and the display text. The mapper reads them as a
  pair (`ResponseMapper#field_value`), and the mirror keys units on the stored id.
- It requests the field each mirrored level names, beside the others.

A unit's parent comes from the HRIS type its kind may sit under. When its people sit under
two different units of that type, it keeps its parent and is listed for someone to
resolve, as a disagreement is (settled in 6.7).

#### Are HiBob's list values stable ids?

Yes, for items with numeric ids, which is what a company's own list items get. HiBob's
documentation says so, and a read-only check against one live deployment confirms the
parts it could see. One case is still open: older items whose id is their original
name. The sandbox check in [#61](https://github.com/espaliahq/espalia/issues/61) would
settle it. Each adapter needs the same check before a rename can be trusted to it.

What the documentation confirms:

- **A list field stores the item's id, not its label.** [Fields and lists
  metadata](https://apidocs.hibob.com/docs/fields-metadata) says a list field holds "the
  list item's string ID rather than its value", and "List items - store the backend ID".
  The id is text for HiBob's own lists and a number for items a company added.
- **Department is such a field.** The same page lists `work.department` as type `list`,
  with `listId` `department`. The [read
  contract](https://apidocs.hibob.com/docs/people-read-api-contract) shows its machine
  value as a number: `"/work/department": { "value": "209192163" }`.
- **A rename changes the label and keeps the id.** The fields page warns that an id
  which looks like a label "may have been renamed, and will have a different display
  value". Its example item keeps `"id": "Animals"` while `value` and `name` become
  `"Pets"`. [Updating a list
  item](https://apidocs.hibob.com/reference/put_company-named-lists-listname-itemid)
  addresses the item by its id, and "Providing a name will rename the list item value."
- **The adapter already receives both.** It sends `humanReadable: "APPEND"`, which per
  [people search](https://apidocs.hibob.com/reference/post_people-search) adds a
  `humanReadable` node beside the machine values. `ResponseMapper` reads the label from
  that node. The raw employee, id included, is already kept in `hris_raw_data`.

What one live deployment confirms, read-only:

- **A person's stored department is the list item's id.** Every stored `work.department`
  matched an item id in the department named list, and that item's name matched the
  person's human-readable label.
- **A picker can tell a list field from free text.** The field's metadata has type
  `list`, and `typeData.listId` names the list to read.
- **A list item says when it is retired.** Each item has `id`, `name`, `value`,
  `archived` and `children`. `archived` is the signal to retire a mirrored unit.
  `children` means a list can be a tree; the department list seen was flat.

What is still open:

- **Item ids are mixed.** Newer items have a numeric id that differs from their name.
  Older items use their original name as their id, so id, name and value are the same
  text. HiBob's `Animals` example suggests such an item keeps the old text as its id
  through a rename, but nothing read-only can show it.
- **A rename in HiBob's settings screen is assumed to do what the API does.** The
  documentation describes the API. An admin is more likely to rename in the screen.

Neither changes the design. A unit's external reference is the item's id, whichever
kind it is. If a legacy item's id did change on a rename, the sync would see one unit
emptying and another appearing, which the design already handles: someone states the
succession. Archiving a department and adding a new one looks the same, since the new
item has a new id.

For whoever builds 6.5: the named-list response carries the same entries under both
`items` and `values`, and each person also has a flat `/work/department` key holding
`{"value": <stored id>}`, with no human-readable text.

The check that would settle the rest, against a sandbox with two disposable departments,
one with a numeric id and one legacy item whose id is its name:

1. `POST /v1/people/search` with `fields: ["root.id", "work.department"]`,
   `humanReadable: "APPEND"` and a filter on a test person in each department. Note
   `work.department` and `humanReadable.work.department`.
2. Rename both departments in HiBob's settings screen, not through the API.
3. Repeat the search, and `GET /v1/company/named-lists/department`.

A rename is stable if `work.department` is unchanged, the human-readable label shows the
new name, and the named list shows the same item id with the new `value`. Record the
result for each kind of id separately.

## Forgetting a person (R7)

- A tenant sets a retention period for people who have left. The default is seven years from the
  leaving date. "Never" is allowed.
  - The period and the schedule switch are events on the tenant's `TenantSettings` stream
    (`RetentionPeriodSet`, `ScheduledForgettingEnabled`, `ScheduledForgettingDisabled`),
    projected to `tenant_retention_settings`. A run reads its settings from that row, and holds
    the stream's lock shared for each erase, so a settings change waits for it. A tenant with
    no row reads as seven years, schedule off. A nil `retention_years`, on the row or an event,
    means never. `PersonForgotten` records the tenant's period at the time of the erase.
    Shortening the period turns the schedule off in the same commit, so an admin confirms a
    fresh count before turning it back on. Setting a period where it was never counts as
    shortening. Setting it to never leaves the schedule on, with nobody due, until a period
    is set again.
  - Only a tenant admin may change them, through `Operations::Tenants::UpdateRetentionPeriod`,
    `Operations::Tenants::EnableScheduledForgetting` and
    `Operations::Tenants::DisableScheduledForgetting`. An Org Graph editor may not. How long
    to keep a leaver is the organisation's data-protection decision, not a change to its
    structure.
  - `OrgLeaver.due_to_be_forgotten(tenant)` returns the person ids of the leavers whose
    period has ended, and nothing else. The leaving date is the latest `PersonLeft`'s, so a corrected date counts.
    For a person the HRIS stopped returning, it is the day the sync noticed. Someone who
    returns drops off the list. A leaver whose rehire has not started yet stays on it, since
    the sync writes nothing until they start, so 8.2 checks the HRIS before it erases anyone.
  - `org_graph/leavers` reads event types production already holds, so its first deploy sets
    `REBUILD_ON_DEPLOY=org_graph/leavers` to fill it.
- At the end of the period, or on request, the identifiers are erased from the `people`
  row and `PersonForgotten` is written.
- Only a person who has left can be forgotten. A request about someone still employed is
  refused: the HRIS is the source of their identifiers and the next sync would write them
  back. They are removed there first.
- Projections act on that event. The person renders as a former member. Positions, teams and
  past plans keep their history.
  - The row's name becomes "Former member" (story 8.3), and a check constraint holds every
    forgotten row to it. Read models join `people` for names rather than copying them, so every
    screen, export, MCP read and report shows the stand-in, a raw pluck included.
    `test/integration/forgotten_person_audit_test.rb` walks every MCP read to keep it so.
  - `org_graph/leavers` drops the person, so they leave the due list. The other Org Graph
    projections hold ids and no identifiers, so they keep their rows unchanged. The history
    projection (3.1) doesn't handle `PersonForgotten`: its rows hold ids, and the history stays.
  - Each person is forgotten in one transaction: the row, the tenant membership, the names
    stored notifications copied, their key in every Team Planning plan, and the event with
    its synchronous projections. A run that
    dies partway leaves each person forgotten or untouched, so no checkpoint is needed.
  - The tenant membership is kept, deactivated and unlinked from its login. A login no other
    tenant holds gets new credentials and a cleared address, which end its password, sessions,
    Google link, reset token and MCP access, and leave nothing on the row that identifies the
    person. A login still a member elsewhere, or a global admin, keeps its address and keeps
    signing in, and loses only this tenant's MCP tokens, grants and calls awaiting approval.
  - The erase locks the person's logins after their row and before the grants lock, as
    provisioning does, and checks that the grants lock unlinked no login it hadn't locked.
- The schedule ships off. A tenant admin turns it on with the count a dry run gives, and
  forgetting one person on request stays off MCP. Operating it, the key and what a restore
  undoes: [org-graph-forgetting.md](../runbooks/org-graph-forgetting.md).
- Free text that names the person, in evidence, comments, feedback and alignment notes, is
  kept. It belongs to its author as much as its subject, so forgetting one of them leaves
  it for the other ([org-graph-forgetting.md](../runbooks/org-graph-forgetting.md#what-is-not-erased)).
- The sync must not undo it. An HRIS often keeps returning a person long after they
  leave, and a sync that upserts every row it is given would write the name back. The
  row keeps a keyed hash of the external id, enough to recognise the person and nothing
  to identify them by. The sync skips a matching row until the HRIS shows the person
  employed with a start date that has arrived. Then the sync creates a new person, or
  adopts a row with no HRIS id that holds the same email. In the same transaction it
  clears the hash from the forgotten row. Later syncs match that record by its external
  id, and it is never linked to the forgotten one. The sync's side of this guard is
  `Hris::Hibob::Adapter#sync_people` and every method it calls. Among them are the key
  check, the shared cut-over lock, `upsert_person`, `back_at_work?` and
  `without_forgotten_manager`. A new adapter must carry all of it. The forgetting run's
  side is `active_external_ids`, which each adapter implements.
  `Hris::Hibob::Adapter#active_external_ids` spares anyone the HRIS shows as employed or
  starting. The run asks only while an HRIS is connected.

Operational facts are retained. In a small organisation they can still point to one
person: the only principal designer in a team is identifiable without a name. We accept
that for operational history. Whether identifier erasure satisfies a given legal request
is for the organisation running Espalia to decide. Removing one person's stream entirely
can be added later, at the cost of gaps in history.

## How this answers Team Planning

| # | Answer |
|---|---|
| R1 | The existing person id. Identifiers stay in the `people` row. |
| R2 | The person stream, written by the sync. The sync must also bring in site and country, FTE and employment type, and start date, and any field a structure level names. |
| R3 | The structure stream, with its own history and succession, and membership events in the person stream. |
| R4 | The history projection. |
| R5 | A provider and a confirmation on every event. |
| R6 | The membership and unit commands, with an effective date and a source. |
| R7 | `PersonForgotten`. |

## Not in a first version

- Reasons for a change, and anything else sensitive.
- Mapping an HRIS value onto a unit Espalia already holds, by hand. A level the HRIS
  provides mirrors its field's values as they are. At a handover each unit's value is
  suggested by name and confirmed by a person, and what does not match is listed.
- Positions from an applicant tracking system, and pay from a pay integration.
- A full editing screen for structure.
- Suggesting succession. A direct edit that retires one unit and creates another records
  no link between them. The Org Graph never infers one. Later it can suggest a link from
  shared members, for someone to confirm.
