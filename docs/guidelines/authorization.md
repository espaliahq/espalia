# Authorization Standards

## Identity Chain

Every request resolves a three-tier identity chain in `ApplicationController`:

```
current_user          → Devise User (global, not tenant-scoped)
  current_tenant_user → TenantUser (membership in active tenant, carries role)
    current_person    → Person (domain org-chart entity, optional)
```

These are cached per-request and available as controller helpers and view helpers. Pundit receives all three via `AuthorizationContext`:

```ruby
# ApplicationController
def pundit_user
  AuthorizationContext.new(
    user: current_user,
    tenant_user: current_tenant_user,
    person: current_person
  )
end
```

Policies access them via delegation:

```ruby
class ApplicationPolicy
  delegate :user, :tenant_user, :person, to: :context
end
```

## Two Permission Systems

### 1. Tenant Roles (TenantUser)

Flat, two-level membership on the `TenantUser` join record:

| Role | Access |
|------|--------|
| `member` | View tenant resources |
| `admin` | Full tenant administration |

Plus `User.global_admin?` for platform-level access.

Check via base policy helpers:

```ruby
def tenant_admin?  # global_admin OR tenant admin
  user&.global_admin? || tenant_user&.admin?
end

def tenant_member?  # any membership
  tenant_user.present?
end
```

### 2. Framework Collaborator Roles

Granular, scoped roles on `FrameworkState::Collaborator`. A person can hold **multiple roles** on the same framework — permissions are the **union** of all held roles (additive, never subtractive).

| Role | Scope | Structural | Content | Bindings | Manage Collab | Rename | See Drafts | Suggest | Comment |
|------|-------|-----------|---------|----------|---------------|--------|-----------|---------|---------|
| `owner` | Framework-wide | Y | Y | Y | Y | Y | Y | Y | Y |
| `editor` | Framework-wide | Y | Y | Y | N | N | Y | Y | Y |
| `role_family_lead` | Role family | Y | Y | For family | Within family | N | Y | Y | Y |
| `role_lead` | Role | Y | Y | For role | Within role | N | Y | Y | Y |
| `capability_category_lead` | Category | Y | Y | N | Within category | N | Y | Y | Y |
| `capability_lead` | Capability | Y | Y | N | Within capability | N | Y | Y | Y |
| `collaborator` | Framework-wide | N | N | N | N | N | Y | Y | Y |
| `viewer` | Published only | N | N | N | N | N | N | N | N |

**Rename** (`FrameworkPolicy#rename?`) is the framework's *identity*, not its
content, so it sits on the manage-collaborators bar — tenant admin or framework
owner — rather than the edit-rights bar the org-structure renames use. Like
those, it is a direct, shape-preserving edit (no suggestion path).

**Scope types:** `nil` (framework-wide), `role_family`, `role`, `capability_category`, `capability` — stored as `scope_type` + `scope_id` on the collaborator record.

**Key scopes on the read model:**

```ruby
FrameworkState::Collaborator::EDIT_ROLES
# => %w[owner editor role_family_lead role_lead capability_category_lead capability_lead]

scope :with_edit_rights   # roles that can directly edit
scope :with_publish_rights # owner + editor only
```

### Suggested Edit Approval Tiers

| Tier | Entity | Who Can Approve |
|------|--------|----------------|
| 1 (light) | RoleIllustration | Any edit-role holder |
| 2 (moderate) | Capability/Category description | owner, editor, capability_category_lead, capability_lead |
| 3 (high) | BehaviouralExpectation | owner, editor, capability_category_lead, capability_lead |

### Assessment Permissions

Access to person development streams is based on the person/manager relationship:

| Action | Who |
|--------|-----|
| Self-rating | Person themselves (`record.person_id == person.id`) |
| Manager rating | Recorded reporting manager **OR an active rating delegate** |
| View assessment | Person, **anyone in their manager chain** (direct, skip-level, …), **the recorded reporting manager while employed and remembered** (`RecordedRaterRead.still_here?`), **an active delegate**, **or a tenant/global admin** (HR view). Chain ancestors above the reporting manager and admins view read-only (static rating pills); delegates see alignment read-only |
| List the assessments below you: home recent activity, the Assessments nav link, MCP `resources/list`, and open explorations on `/assessments` and in `assessments_mine` | Everyone below the viewer in the line (`Person#line_below`, the one walk the Org Graph's `report_ids` also uses). It runs through managers who have left or were forgotten, keeps reports who have left and drops forgotten ones; a viewer who has left or was forgotten lists no one. "Awaiting you" on the home page stays the direct manager's own to-do list; the cohort card shows the subtree |
| Start / complete / re-open alignment | Reporting manager only — never a delegate, the assessee, or an admin outside the chain. **Per role** (ADR-22): `start_alignment?(role_id:)`, `complete_alignment?(role_id:)`, `reopen_alignment?(role_id:)`; `role_id: nil` is the home role |
| Record an agreed value | Assessee or reporting manager, while some alignment is in progress (`create_alignment_rating?`); the cell must be one an in-progress alignment reads (checked per cell by the Operation) |
| Read comments and evidence (`PersonDevelopmentCommentPolicy#index?`/`show?`, `EvidencePolicy#index?`/`show?`, the MCP `comments_list` and `evidence_list`, and the assessment page's `AssessmentVisibility#viewer_sees_all_evidence?`) | Everyone who views the assessment, plus the recorded reporting manager (`RecordedRaterRead`) while they are employed and remembered. The recorded manager outside the chain reads only: posting a comment, managing links and changing evidence keep their own rules |
| Grant / revoke a rating delegation | Any ancestor manager (`Person#managed_by?`) or a tenant admin |
| Read one feedback request (`EvidenceRequestPolicy#show?`), the report thread on the Feedback page, and `asked_by_them` in MCP `evidence_requests_list` | The requester and the requestee. For a request someone made about themselves, everyone above them in the line (`Person#line_below`), read only: no reply, decline, nudge or cancel, and nothing marked read. Delegates, the recorded reporting manager and admins who are not a party don't read it. `conversations_line_requests_test.rb` and `evidence_requests_list_about_test.rb` hold both lists to the policy |
| Unassign from framework (`unassign?`) | Tenant admin only — a destructive org-structure change, not the assessee or their manager |
| Declare / close an exploration of another role (`start_exploration?` / `close_exploration?`) | The assessee, the reporting manager or an active delegate (`rating_participant?`) — no open cycle needed. View-only ancestors and admins outside the chain read it but can't declare or close |
| Growth plan | Person proposes, manager agrees |
| Read the free-text reasons on lifecycle events (`view_lifecycle_reasons?`): why someone was unenrolled, unassigned or moved, why a delegation was granted | The manager chain and tenant admins — not the assessee, and not a rating delegate outside the chain, though `show?` admits both |
| Report on a cycle (`AssessmentCyclePolicy#cohort?`, `attainment?`, `evidence_report?`) and list the cycles to report on (`report_index?` + `AssessmentCyclePolicy::Scope`) | Tenant admins see every cycle; anyone else the cycles with a non-withdrawn participant in their subtree. The scope and `cohort?` must agree, and a policy test holds them together |

**A forgotten person's record is closed to everyone, admins included.**
`AssessmentPolicy#show?`, `EvidencePolicy#index?` and
`PersonDevelopmentCommentPolicy#index?` ask `ForgottenSubjectRefusal`
before their own rules. The author of feedback about them can still withdraw it
(`EvidencePolicy#withdraw?`). The lists follow the policy:

- **Dropped:** a manager's assessment lists and hub (`ReviewableAssignments`),
  recent activity, evidence requests, the feedback export, and calibration's
  dots, cards and evidence wall. `ViewableAssessments` never links to them,
  and its parity test covers a forgotten report.
- **Counted, with no detail:** cycle, cohort, attainment and coverage figures,
  the team map, and calibration's aggregates and population count. The cohort
  shows them as a "Former member" row with no link, id or progress, and the
  population as a bare "Former member" row a curator can still remove.

**Recorded-authoritative manager.** `manages_assessee?` reads the reporting
manager captured on the PersonDevelopment stream
(`RecordedReportingManager.recorded_manager_ids_for`), held while that
manager is employed and remembered (`RecordedRaterRead.still_here?`, the same
check the recorded manager's reads use), and falls back to
the live `Person.manager_id` only when the stream has never recorded one (manual /
non-HRIS tenant, or pre-backfill). An assessment recorded as having no manager
gives the manager right to nobody; the manager chain keeps its reads.
Notifications and calibration name the manager through the same rule
(`RecordedReportingManager.effective_manager_id_for`, or
`effective_manager_ids_for` for a listing, three queries whatever its size).
Deliberate trade-off: in an HRIS tenant a freshly promoted manager
can't rate until the next sync records them.

**Per-role alignment (ADR-22).** Alignment is started, completed and re-opened
against a role. For the home role (`role_id: nil`, or the home role's id) the
predicates read the participation's status exactly as before — start needs
`started`, complete `aligning`, re-open `aligned`. For another role they read
that role's `AssessmentCycleRoleAlignment` row: start needs a live participation
and no row yet (it does not wait for the home role), complete needs the row
`aligning`, re-open `aligned`. `view_alignment?(role_id:)` is true for another
role only once its row exists — the home role being `aligned` says nothing about
it. Pundit's `authorize` passes no arguments, so the Operations
(`Operations::Assessments::AlignmentLens#authorize_alignment!`) ask the per-role
predicates directly; the milestone controllers `authorize … :show?` and let the
Operation refuse.

**Freeze is per cell, not a policy gate.** `create_self_rating?` /
`create_manager_rating?` now ask only whether the participation still takes
ratings (a live one does, whatever the home status): a started alignment freezes
only the cells its role reads, so an aligning participation still takes ratings
on the cells a lens adds. The rating Operations refuse a frozen cell with the
reason (`RatingCell#refuse_frozen_cell!`), and the aggregate backs them.

**Delegated manager rating.** A reporting manager whose report is seconded into
another team can delegate the manager *rating* (not alignment) to someone closer
to the work. `create_manager_rating?` is `(manages_assessee? ||
active_rating_delegate?) && individual_ratings_editable?`;
`active_rating_delegate?` consults `ManagerAssessmentDelegation.active` (status +
non-expired). Alignment predicates stay `manages_assessee?`-only, so a delegate
rates but never starts, completes, or records alignment. Grant/revoke
(`delegate_manager_rating?` / `revoke_manager_rating_delegation?`) reuse the
manager-chain (`Person#managed_by?`) plus `tenant_admin?` — wider than the direct
manager because a skip-level or HR may set one up. Delegate writes are still
fully attributed (`rated_by_id`), and the rating event carries `via_delegation`.

### Org Graph Permissions

`OrgGraphPolicy` (authorize against `:org_graph`) says who may change units and
memberships. Every predicate that names a unit takes it as an argument, since
Pundit's `authorize` passes none.

| Action | Who |
|--------|-----|
| See the Org Graph (`show?`) | Any tenant member |
| The Units view, a unit's activity sidebar, `org_graph_units` and `org_graph_activity` for a unit, and the summaries of `org_graph_as_of` and `org_graph_changes_between`, which also need membership (`show_units?`, [#537](https://github.com/espaliahq/espalia/issues/537)) | A tenant admin, an Org Graph editor, anyone who owns a live unit or whose reach covers one, and any active member with an active, remembered person anywhere below them in the reporting line, through managers who have left (`manages_someone?`, [#632](https://github.com/espaliahq/espalia/issues/632)), who sees every unit's members by name and each unit's activity but no allocations, job titles or levels. An admin sees it in the admin layout, anyone else in the app's, under "Organisation" |
| A person's drawer, showing only their teams, with no allocations (`show_person?(member)`) | A tenant admin, an Org Graph editor, or anyone in the person's manager chain who also opens the Units view (`show_units?`), while the person is active and not forgotten. The person's name links to the drawer only for them (`OrgGraphPolicy::Viewer#person?`). A manager places their reports from it and from a unit's Add form, whose typeahead lists only their reports |
| The organisation's own activity, a person's drawer with their facts and history, and `org_graph_person_get`, stale facts and `org_graph_stale_facts`, and change it back, with `org_graph_change_back` and `org_graph_change_back_group` (`edit_structure?`; a change-back also needs the rights to make the inverse change) | A tenant admin or an Org Graph editor. Anyone else `show_units?` admits sees no stale flags, opens only the people they manage, and over MCP reads each change as one they can't change back |
| `org_graph_as_of` and `org_graph_changes_between` in full mode, with each person's facts, memberships and a unit's owners (`edit_structure?`). Summary mode names no one and needs `show?` and `show_units?`, so the caller must belong to the tenant | A tenant admin or an Org Graph editor. An owner, anyone whose reach covers a unit, and a manager get summary mode only |
| Add, rename or remove a type in the organisation's structure, or say where it can sit (`edit_taxonomy?`, which is `edit_structure_of?(nil)`) | A tenant admin or an Org Graph editor. Adding a type an HRIS supplies needs `choose_source?` too |
| Give a unit a structure of its own, withdraw it, change its types, or move a unit into it (`edit_structure_of?(unit)`, [#494](https://github.com/espaliahq/espalia/issues/494)), and the structure's own page at `/tenant/org_graph/structures/:unit_id/edit` with `org_graph_unit_structure` ([#537](https://github.com/espaliahq/espalia/issues/537)) | A tenant admin, an Org Graph editor, or anyone whose reach covers the unit. A move in also needs `move_unit?`, and its refusal names no structure |
| Choose who supplies a fact or a level, add a type an HRIS supplies, hand a level to the HRIS and back, claim facts for an HRIS, and read the HRIS fields to choose from, on the web or with `org_graph_set_fact_provider` and `org_graph_set_level_provider` (`choose_source?`) | A tenant admin |
| Person facts and their confirmation, a root unit (`edit_structure?`, `create_unit?(nil)`) | A tenant admin or an Org Graph editor (`TenantUser#org_graph_editor`) |
| Mark someone as left or returned, or correct their return date or start date, from the person drawer or with `org_graph_record_leaving`, `org_graph_record_return`, `org_graph_correct_return` and `org_graph_correct_start_date` (`mark_status?(person)`, [#700](https://github.com/espaliahq/espalia/issues/700), [#1035](https://github.com/espaliahq/espalia/issues/1035)). The operations check `edit_structure?` before they read the person, then `mark_status?`, and the handler checks both again under its lock. The drawer shows the controls through `OrgGraphPolicy::PersonRights#status?`, `#return?` and `#start_date?` | A tenant admin or an Org Graph editor, for someone whose status Espalia holds, never themselves. Only a tenant admin may mark someone whose leaving ends an admin's access, admitted or not (`Person#reaches_admin?`); an editor is refused. A unit owner or manager is refused with the same words for any id |
| Rename, retire or own a unit, or add a unit beneath it (`edit_unit?`, `create_unit?(parent)`) | The above, or anyone whose reach covers the unit |
| Change a unit's type (`change_unit_kind?(structure_unit)`), or change that back | Rights over the structure in force where the unit sits. An owner of the unit alone can't, since its type belongs to the structure above it |
| Move a unit (`move_unit?(unit, new_parent)`) | Rights over the unit and over its new parent; a move to the root needs `edit_structure?` |
| Record a succession (`record_succession?(units)`) | Rights over every unit it names |
| Set, end or confirm a membership (`edit_membership?(member, unit)`, through `place?(member, unit)`) | Anyone in the member's manager chain while the member is active and not forgotten, or whoever holds rights over the unit. A refusal names the member only while they're active and the caller may open the Units view, which lists them; anyone else, and an id that matches no one, reads "that person". The membership and unit-owner tools run this check before they look the person up, so a caller without the right never learns whether the id names anyone |
| Move a membership (`move_membership?(member, from, to)`) | The manager chain while the member is active and not forgotten, or rights over both units. Its refusal names the member as a set or an end does |

The unit and structure write tools (`Operations::OrgGraph::UnitWrite` and
`TaxonomyWrite`) first need `show?`, then `show_units?`, before they look up
anything the caller sent. Recording a leaving or a return checks
`edit_structure?` there instead. Every caller `show_units?` refuses hears the
same sentence, `OrgGraph::Authorization::UNITS_REFUSAL`: "You can't make this
change. A tenant admin or an Org Graph editor can." It names no unit, person
or right, so it tells them nothing about what they sent. A caller it admits
then meets the check the table names, whose refusal may name the unit. During
a structure rebuild, everyone hears the rebuild's message from this gate
instead, admins and editors included, on the web as over MCP, since the gate
runs inside `OrgGraph::Projections::Structure.read`.

A caller's **reach** (`OrgGraphPolicy::Reach`) is every live unit owned by an
active person in their subtree, themselves included, and every unit beneath
those. So an owner's manager, and their manager's manager, hold the owner's
rights. A retired unit keeps its owners but gives them nothing. A retired unit
beneath one in reach stays in reach, though, so its last memberships can be
ended and it can be named as a predecessor. Ownership is always stated on a unit, never derived from the
reporting line; only the rights follow the line. Rights inherit downward:
owning Payments gives rights over every squad beneath it, even one with owners
of its own. A caller who has left reaches nothing, and an owner who has left
drops out of their managers' reach. A manager in between who has left doesn't
break the line. A request builds the reach once; a command builds it for
each check, so its check under the structure's lock sees the line as it
stands. Every structure command checks again under that lock, against the
caller as the database holds them then. So an owner removed, or a caller
deactivated, demoted, unlinked from their person or stripped of the editor
grant while the command waited, is refused. A membership command checks again under the structure's lock, shared, and
the member's. Owners are written under the structure's lock, so an owner
removed while the command waited is refused. For a tenant cut over to the
Org Graph, the member's manager is written under the member's lock, so a
manager taken off the member while the command waited is refused too. For a
tenant not yet cut over, the HRIS sync writes the manager to the row outside
any person lock. The change is read again, but can still land between the
check and the write. The managers further up the line sit on other people's
streams. They are read again, but one can change between the check and the
write. Closing that would mean locking every stream up the chain, so
structure and membership commands both accept it. A check builds one however many
units it names, so a command's check under the lock builds at most three (a
move between structures checks the move and each structure), and
a screen asking which changes it may change back shares one across them all.
A level handover, already holding the structure's lock, reads its caller
again once and shares one policy across every member it places. That one check
refuses to run unless the lock is held. An admin role or editor grant taken
away while it places them isn't seen until it ends. A unit or person the Org Graph
doesn't hold is left to admins and editors, except that the manager chain can
still end a membership of a unit that is gone.

The commands check the policy too, as a second layer behind the controller's
own `authorize :org_graph, …`, which every action still calls. Every handler
names its actor. A person's context is checked against every command it runs,
and recorded as the person who made each change:

```ruby
OrgGraph::StructureCommandHandler.new(actor: pundit_user).rename_unit(unit_id, "Pay", effective_on:)
OrgGraph::CommandHandler.new(actor: pundit_user).set_membership(person_id, unit_id, provider:, effective_on:)
```

A refused command raises `OrgGraph::Authorization::Refused`, a
`Pundit::NotAuthorizedError` whose message names who may make the change.
`ApplicationController` handles it like any other refusal and shows its own
generic flash; a controller that wants the reason on screen rescues it and
shows `error.message`, as `Assessments::RatingsController` does.

A view that offers the changes asks `OrgGraphPolicy::UnitRights` which controls to draw
for one unit: rename, move and its parent choices, owners, members, each member's
destinations, and whether it may split, merge (and into which units) or retire. The unit drawer's controllers build it and pass it to the view, so the
view never asks the policy itself.

The system's own writes pass `OrgGraph::Authorization::SYSTEM`: the HRIS sync,
a retirement moving its members, the HRIS fact claim, a rake task. Nobody is
acting, so nothing is checked. A handler built with no actor, or with `nil`,
raises `ArgumentError`, so a screen that forgets to pass one fails instead of
skipping the check. Pass `SYSTEM` only where no person drives the write.
`SYSTEM` may change the organisation's own structure. It can't give a unit a
structure of its own, change one, or move a unit between structures: those are
a person's call, and so is a unit's type inside one. The move needs the right
to change both structures, and its refusal names neither.
`TenantUser#ensure_person!` records a new person's stream as `SYSTEM` even when
an admin triggers it, since provisioning a person for an account is the
system's act and must never fail a member's sign-in.

### Team Planning Permissions

`PlanPolicy` says who may reach a plan. A plan holds pay and notes, so only its
members may: no other role opens one.

| Action | Who |
|--------|-----|
| Create a plan (`create?`) | A tenant admin, or a planner (`TenantUser#team_planner`, granted by an admin through `team_planning_add_planner`; see [Where editor and planner grants live](#where-editor-and-planner-grants-live)) |
| Open a plan, list its members, leave it (`show?`, `leave?`) | Its editors and viewers |
| Rename or delete it, add, re-role or remove its members (`update?`, `destroy?`, `manage_members?`) | Its editors |
| List frozen plans, delete one unread (`manage_frozen?`, `destroy_frozen?`) | A tenant admin, and only while the plan is frozen |

A member must be an active, unforgotten person, so a leaver or a forgotten
member loses their plans at once. A plan always keeps an editor: the aggregate
refuses to lose its last one, and the handler refuses to lose its last editor
who is still in the organisation. A plan whose editors have all left or been
forgotten is **frozen**: its viewers still read it and nobody changes it. A
tenant admin sees only its id, the day it froze and its viewer count, and may
delete it with a reason that `PlanDeleted` keeps.

To anyone outside a plan it reads as an unknown id, and `PlanPolicy::Scope`
lists only the caller's own plans. `test/integration/team_planning_privacy_test.rb`
walks every Team Planning tool as a tenant admin, an Org Graph editor, a
planner, a global admin and a plain member, and a new tool joins the walk on
its own.

### Where editor and planner grants live

An admin who makes someone an Org Graph editor or a planner writes an event to
the tenant's `TenantAccountGrants` stream (`tenant-{id}/TenantAccountGrants`):
`OrgGraphEditorAdded`, `OrgGraphEditorRemoved`, `PlannerAdded` or
`PlannerRemoved`. Each names the account, its person, the date it took effect
and who gave or took back the grant: their person, or, for someone with no
person here such as a platform admin, their login in `added_by_user_id` or
`removed_by_user_id`, with the membership they acted through in
`acting_account_id`, or `as_platform_admin: true` when they had none. Readers
name them from that membership, so a login that comes back after it was
forgotten isn't taken for its new holder. Role and link events do the same. The editor and
planner lists, and the Org Graph's activity feed, name such a granter as the leaving confirmations name a
confirmer: "A platform admin" from that flag, "An admin" for a member with no
person, or a former member once forgotten. A leaving or return marked in
Espalia records its marker the same way, in `marked_by_id` or
`marked_by_user_id`. The feed names a member with no person who marked one
"An admin or editor", since either may, and so names a marking stored before
the membership was recorded with it. Holders are
keyed by account, so a person who comes back with a new account starts
without the old one's grants.
The stream used to be `AccountGrants`. Its events are linked into the new
stream under the lock, and nothing is linked back.

The `account_grants/account_flags` projection writes
`TenantUser#org_graph_editor` and `TenantUser#team_planner` from those events,
and the policies read the columns. Nothing else writes them: grant and remove
through `AccountGrants::CommandHandler`, as the four editor and planner
operations do.

`events:reconcile` treats the flag as the truth. A flag set with no
grant recorded becomes an `already_held` addition with no grantor. A recorded
grant whose flag is clear, or whose account is gone, becomes a removal. An
account with no person is recorded too, with no person. A destroyed account's
removal is only recorded at the next deploy's reconcile, and a flag written
outside the operations reads as `already_held` with no grantor.
Predeploy runs it before and after a rebuild of the flags
([projection-rebuild.md](../runbooks/projection-rebuild.md)), and a failure for
any tenant fails the deploy. The projection's reset writes the stream's
holders rather than clearing the flags, so a rebuild that stops before its
replay loses no grant. Each grant or removal first records what the
account's flag says when the stream disagrees, since a release before the
stream changed only the flag.

### Where the tenant role lives

An account's role, `member` or `admin`, is recorded in the same stream:
`AccountRoleSet` names the account, its person, the role, the date and who set
it, and `AccountRoleRemoved` marks an account destroyed or forgotten. The
projection writes `TenantUser#role` from them. Change a role through
`Operations::Tenants::SetAccountRole` (MCP `tenants_set_account_role`), which
the users screen calls. It names the account by its person, or by `account_id`
for an account with no person yet, so an admin role there can still be taken back. A new account is inserted with its first role and
recorded at once with `AccountGrants::CommandHandler#record_new_account`.

An admin removes an account with no person through
`Operations::Tenants::RemoveAccount` (MCP `tenants_remove_account`). Under the
grants lock, `AccountGrants::CommandHandler#remove_account` records each grant
it holds and its role removed, naming the admin, and
`PersonlessMemberships#remove!` ends the row in the same transaction. The row
is kept, marked forgotten, and the login closes as `#close_login` closes one
at any other ending: a login that belongs to another tenant, or a global
admin, keeps its address and password, and any other gets new credentials and
a cleared address. An
account with a person ends when that person leaves or is forgotten instead.

The aggregate refuses to demote the last admin, counting only live accounts.
Before each change it records any role the table holds and the stream
doesn't, so an account a factory or the previous release wrote is counted
too. `events:reconcile` does the same for every account at deploy.

An account's link to its person lives there too. `AccountLinkedToPerson`
names the account, the person, how they were matched (`sign_in`,
`hris_email`, `provisioned` or `admin`) and who linked them;
`AccountUnlinkedFromPerson` gives a reason (`forgotten`, `admin`,
`account_removed` or `cleared`). The projection writes `TenantUser#person_id`
from them. Link through `TenantUser#link_to!`, never by writing the column.
The aggregate refuses an account already linked, a person another account
holds and a forgotten person. Forgetting unlinks the person's accounts
through `AccountGrants::CommandHandler#unlink_forgotten` before it erases
them, recording first any link only the table holds. The `account_links`
reconciler records links the table holds and the stream doesn't, as it does
for roles, and logs any person two accounts share.

Such a person can lose a right but not gain one ([#562](https://github.com/espaliahq/espalia/issues/562)).
The add tools for planners and editors refuse them, as `SetAccountRole` does.
The remove tools take the right from every linked account, an admin's too, so
a later demotion can't bring it back. `AccountGrants::CommandHandler#remove_from_person`
reads the accounts under the grants lock and clears them in one transaction.
They refuse only a person whose accounts are all admins and carry no grant.
`Operations::PersonAccounts` finds the accounts for these four and for
`SetAccountRole`.

`org_graph_editors`, `team_planning_planners` and their add and remove tools
give each holder `since`, `added_by` and `already_held` from the stream. Editor
grants also show in the Org Graph's organisation activity
(`org_graph_activity` with no `unit_id`), behind `edit_structure?`. They can't be changed back there: the refusal points to the settings.

## Policy Conventions

### File locations

```
app/policies/
  application_policy.rb                    # Base — default deny, tenant helpers
  framework_policy.rb                      # Framework CRUD + collaborator checks
  assessment_policy.rb                     # Person/manager access
  concerns/
    framework_collaborator_permissions.rb  # Reusable collaborator role resolution
```

### Naming

- One policy per resource: `FrameworkPolicy`, `AssessmentPolicy`
- Custom action names over generic CRUD: `create_illustration?`, `create_self_rating?`, `update_settings?`
- Convenience methods for views: `admin?` on FrameworkPolicy for conditional rendering

### Default deny

`ApplicationPolicy` denies all actions by default. Subclass policies explicitly opt in:

```ruby
class ApplicationPolicy
  def index?   = false
  def show?    = false
  def create?  = false
  def update?  = false
  def destroy? = false
end
```

### Collaborator permissions via concern

Include `FrameworkCollaboratorPermissions` in any policy that needs collaborator role checks:

```ruby
class FrameworkPolicy < ApplicationPolicy
  include FrameworkCollaboratorPermissions

  def create_illustration? = tenant_admin? || framework_collaborator_can_edit?

  private

  def framework_collaborator_can_edit?
    return false unless person.present?
    collaborator_roles.can_edit?
  end
end
```

The concern provides: `collaborator_roles`, `has_any_collaborator_role?`, `can_suggest?`, `can_publish?`, `can_manage_collaborators?`, `can_approve_tier?(tier)`.

**`collaborator_roles` is a loaded value object, not a relation.** A person holds
a handful of roles at most, and one edit-mode render asks several questions of
them (`edit?`, `edit_structure?`, `publish?`, plus
`Frameworks::SuggestionApprovalAuthority`'s tiers) — each of which used to be its
own `EXISTS`. `Frameworks::CollaboratorRoles.load` reads the roles once and
answers every predicate in memory; controllers that also build the approval
authority pass their loaded copy to it (`Frameworks::SuggestionAuthority
#framework_collaborator_roles`) so the request loads them exactly once. Add new
predicates to the value object rather than reaching for a scope + `exists?`.

## Impersonation ("view as another user")

A tenant admin can experience the system from another user's perspective. The design overrides the **lower two tiers** of the identity chain rather than swapping the Devise session: `current_user` stays the real admin, while `current_tenant_user` / `current_person` resolve to the impersonated target. Every policy and view then renders as the target sees it, automatically, because they all read from `pundit_user` / the identity chain.

Rules baked into the implementation:

- **Read-only.** Enforced at two layers — `ApplicationController` blocks unsafe HTTP methods while impersonating (`Impersonatable#enforce_impersonation_read_only`), and `Operations::Base` refuses any non-`:read` operation when `AuditMetadata`'s `impersonator_id` is set (the domain backstop). The impersonation, tenant-switch, and Devise controllers are exempt so the user can always stop, switch, or sign out.
- **Bulk exports are refused too, even though they are reads.** Both layers above let a GET / `:read` operation through, so an Operation that hands out data in bulk checks `AuditMetadata.current[:impersonation_active]` in its own `policy_check` and raises `Pundit::NotAuthorizedError` (`Operations::Reporting::FeedbackExport` is the example). Viewing as someone is for seeing what they see, not for walking off with a file under their identity.
- **Within-tenant, non-admin targets only.** `ImpersonationPolicy#create?` requires the actor to be a tenant admin and the target to be a same-tenant, non-admin, non-global-admin, non-self membership. The single load-bearing rule: **never impersonate someone with more privilege than yourself** (no escalation).
- **Authority is always the real admin.** The policy is evaluated against `Impersonatable#real_context`, never `pundit_user` (which is the impersonated context once active). It is **re-checked every request** — a revoked admin role or a target promoted to admin ends the session mid-flight, failing closed to the real admin's own view.
- **Auto-expiry.** A hard 30-minute TTL (`Impersonatable::TTL`), no refresh-on-activity. Also cleared on tenant switch and sign-out.
- **Audit.** While impersonating, events carry `actor_id` = the target and `impersonator_id` = the real admin, so the immutable stream names both identities (belt-and-suspenders, since writes are blocked).
- **Web-only.** MCP builds its `AuthorizationContext` from the token, never from session, so it ignores impersonation by construction — do not bridge them.

## Key Files

| File | Purpose |
|------|---------|
| `app/models/authorization_context.rb` | Value object wrapping User + TenantUser + Person |
| `app/policies/application_policy.rb` | Base policy — default deny, `tenant_admin?`, `tenant_member?` |
| `app/policies/framework_policy.rb` | Framework access + collaborator-based edit/publish |
| `app/policies/assessment_policy.rb` | Person/manager assessment access |
| `app/policies/concerns/framework_collaborator_permissions.rb` | Reusable collaborator role queries |
| `app/read_models/framework_state/collaborator.rb` | Collaborator read model with role scopes |
| `app/models/frameworks/collaborator_roles.rb` | One viewer's roles on one framework, loaded once and answered in memory |
| `app/controllers/application_controller.rb` | Identity chain helpers, `pundit_user`, `rescue_from` |
| `app/controllers/concerns/impersonatable.rb` | Impersonation session: context override, read-only guard, expiry, re-auth |
| `app/policies/impersonation_policy.rb` | `create?` — who a tenant admin may "view as" |
| `app/controllers/impersonations_controller.rb` | Start (`create`) / stop (`destroy`) impersonation |
| `app/components/shell/impersonation_banner.rb` | Sticky read-only banner shown while impersonating |

## Anti-patterns

```ruby
# Bad — manual role check instead of Pundit
before_action :authorize_admin!
def authorize_admin!
  redirect_to root_path unless current_user.global_admin? || tenant_user&.admin?
end

# Bad — delegating auth to command handler only 
# "Authorization is enforced in the command handler" — don't do this
# we want authorization to be enfored in controller and command handler for defense in depth

# Bad — querying policies in views
def view_template
  if FrameworkPolicy.new(auth_context, @framework).admin?  # wrong
    render_admin_ui
  end
end

# Good — controllers compute permissions via policy() and pass boolean flags to views
def initialize(framework:, is_admin:)
  @framework = framework
  @is_admin = is_admin
end
```
