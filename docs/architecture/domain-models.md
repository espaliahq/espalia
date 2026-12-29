# Domain Models — ActiveRecord (State-based)

> Read this when: working on Tenant, User, TenantUser, or Person models; adding auth or multi-tenancy logic; writing migrations for these tables.

---

## Aggregate Map

```
┌─────────────────────────────────────────────────────────────────────────┐
│ PLATFORM (cross-tenant)                                                 │
│  FrameworkTemplate (ActiveRecord, no acts_as_tenant)                    │
└─────────────────────────────────────────────────────────────────────────┘

┌─────────────────────────────────────────────────────────────────────────┐
│ GLOBAL (not tenant-scoped)                                              │
│  ┌──────────┐                                                           │
│  │  User     │  Devise auth identity, global_admin flag                 │
│  │  (Devise) │  has_many :tenant_users / :tenants                       │
│  └──────────┘                                                           │
└─────────────────────────────────────────────────────────────────────────┘

┌─────────────────────────────────────────────────────────────────────────┐
│ TENANT BOUNDARY (acts_as_tenant :tenant on all models below)            │
│                                                                         │
│  State-based (ActiveRecord)        Event-sourced (RES AggregateRoot)   │
│  ┌──────────┐ ┌──────────┐        ┌──────────────┐ ┌───────────────┐  │
│  │  Tenant   │ │  Person   │       │  Framework    │ │ Person Dev    │  │
│  │  (config) │ │  (org)    │       │  (blueprint)  │ │ (journey)     │  │
│  └──────────┘ └──────────┘        └──────────────┘ └───────────────┘  │
│                                                                         │
│  ┌────────────┐                    Projections (ActiveRecord read      │
│  │ TenantUser  │                   models, acts_as_tenant)             │
│  │ (membership)│                   ┌─────────────────────────────┐    │
│  └────────────┘                    │ FrameworkState::*            │    │
│                                    │ AssessmentState              │    │
│                                    │ GrowthPlanState              │    │
│                                    │ Reporting::*                 │    │
│                                    └─────────────────────────────┘    │
└─────────────────────────────────────────────────────────────────────────┘
```

---

## Tenant

```ruby
# Schema: tenants
#   id (uuid), name, slug (unique),
#   theme — default | bento | custom
#   custom_theme (jsonb) — a Custom theme's role values: { "brand" => { "light" => "#…", "dark" => "#…" } }
#   settings (jsonb) — font_family

class Tenant < ApplicationRecord
  include Themeable

  has_many :tenant_users, dependent: :destroy
  has_many :users, through: :tenant_users
  has_many :people, dependent: :destroy
end
```

A tenant's theme is Default, the Bento preset, or Custom (ADR-23). Custom stores values only for the roles it overrides; a blank role, light or dark, falls back to Default's. The roles it can set are the ones `theme/roles.css` reads a `--tenant-*` hook for (`Themeable::CUSTOM_ROLES`). The font applies to Custom only; presets carry their own. Additional JSONB columns for `sso_config`, `hris_config`, and `notification_config` are planned for V1 integrations but not yet implemented.

### Setting history

Every change to two settings leaves a row in `tenant_setting_changes`: the setting, its new value and when. `Tenant` writes the row in the save that changes the setting, so the two commit together. It creates the row directly, not through `setting_changes`: a row built through a `has_many` inside a callback stays in the association after a rollback, and the tenant's next save would write it again. Rows are never changed; a saved row is read-only.

| Setting | Read by |
|---|---|
| `time_zone` | `OrgFactPeriod.known_on` and `OrgGraph::ChangesBetween`, through `Tenant#end_of_day_then`: a past day ends in the zone in force at the end of it, and a change made once the day was over leaves it where it was. A change made while the day was still open ends it in the new zone, but no earlier than the change. A day closed in the old zone stays closed when a move backwards makes it today again. Until a day opens in the new zone that hadn't already closed in the old one, a read as of today leaves out what was learned since that day closed: a read of facts known as of today, Team Planning drift, and the Org Graph as-of and changes-between reads when asked for today. From that day on, those reads include it, so a move of more than a day holds back more than a day of it |
| `min_group_size` | No reader. It is a record only: every report, a closed cycle's included, uses today's size, so a row explains why a closed cycle's report changed |

A day before a tenant's first row reads the first row's zone, as that is what was known to be in force. The migration that created the table wrote each tenant's values that day, dated from the tenant's creation. Today's zone is read only for a tenant with no rows at all. A read with no date reads what is known now. A read dated today follows the `time_zone` row above. After a move backwards that makes a closed day today again, this holds back facts recorded after the move too, as the `time_zone` row above sets out.

A closed cycle's report uses today's size, so an admin who changes it changes closed cycles' reports too. Lowering it shows groups those reports hid until then; raising it hides groups they showed. The rows record when each change happened.

A recorded size must be a whole number: the model and a check constraint refuse anything else.

**The limit.** `update_column`, `update_all` and raw SQL that change either setting skip the callback and leave no row, so the record misses the change, and a past day would end in the old zone after the new one took over. The recorded write check and the `Espalia/WritesMustBeDeclared` cop guard those, and nothing else does (see [direct-writes.md](direct-writes.md)). A save that skips validation with no whole size, such as a blank one, fails as a whole: the record refuses the row, and the tenant is left as it was.

---

## User (Devise — Global Identity)

```ruby
# Schema: users
#   id (uuid), email (unique, global), encrypted_password,
#   global_admin (boolean, default: false),
#   color_scheme (string: auto | light | dark, default: "auto"),
#   reset_password_token, reset_password_sent_at, remember_created_at
#
# NOT tenant-scoped — a single User can belong to multiple tenants

class User < ApplicationRecord
  devise :database_authenticatable, :registerable, :recoverable,
         :rememberable, :validatable

  has_prefix_id :usr

  has_many :tenant_users, dependent: :destroy
  has_many :admitted_tenant_users, -> { admitted }, class_name: "TenantUser", inverse_of: :user
  has_many :tenants, through: :admitted_tenant_users
  has_many :tenants_including_left, through: :tenant_users, source: :tenant

  attribute :global_admin, :boolean, default: false
end
```

### Access when a person leaves

An account reaches a tenant only while the tenant admits its person: the person hasn't left and hasn't been forgotten (`Person::ADMITTED`). A membership with no person is admitted unless its login's address names someone who has left the tenant, or it is tied to someone the tenant no longer admits or whose row is gone. An unlink with reason `cleared` or `forgotten` ties a membership to the person it was linked to (`tenant_users.tied_person_id`), whatever address its login later carries; an admin's unlink frees it. `TenantUser#ensure_person!` gives such a membership no person, so no screen admits it again by making one. It comes back only when something links it to an admitted person: `Person#ensure_user!` for a person carrying its login's address, or an admin's link. Saving that address alone links nothing. That holds only while the person it is tied to has left. A membership tied to someone forgotten, or whose row is gone, has ended: every link refuses it with `AccountGrants::Aggregate::MembershipEnded`, and forgetting doesn't count it as a reason to keep its login's password. `Person#ensure_user!` for a person carrying its login's address ends it (`PersonlessMemberships#end_tied_for_good!`), ends the login's MCP access in that tenant, and gives the login a fresh membership in the same transaction: a plain member with no role or grants from the one that ended. A person's address is unique in their tenant, so no one admitted can share it. The check reads the database at each request, so a returner, or a newcomer who takes the address once the leaver's row no longer carries it, is admitted with no admin step. `User#tenants` goes through `TenantUser.admitted`, so it lists only those tenants. `User#tenants_including_left` lists every membership, for screens that must show where the account once belonged.

The link command refuses a person who has left with `AccountGrants::Aggregate::PersonLeft`, as it refuses a forgotten one with `PersonForgotten`. It reads their status inside its own transaction. So `TenantUser#ensure_person!`, finding such a person by address, links nothing and creates no other person, and every caller handles the refusal as it handles a forgotten person. Under the grants lock it also reads the account row again and refuses, with `AccountGone`, one that has ended or that another login now holds, before it records anything; a membership an address change ended after the caller read it is never linked. Opening an account's page (`Tenant::UsersController#show`) reads its person and never calls `ensure_person!`, so a visit creates and links no one: an account nobody has signed in to keeps the Link and Remove cards. The account's own sign-in calls it, and so do a role change and a framework-role assignment, which need the person.

Taking a person out of admission ends the MCP tokens, grants and calls awaiting approval of their login, and of any login with no person that carries their address or is tied to them: a `Person` save does it inside its transaction, and `OrgGraph::SyncHandlers::LeaverMcpAccess` does it for the Org Graph's leavings, which the people columns projection writes without callbacks. Both run again when the person is taken back, so a token from before they left never returns with them. A rebuild replays no handler, so it ends nothing.

A login with no person doesn't outlive the address that tied it to someone. When a person's address changes, admitted or not, each membership in that tenant with no person whose login carries the old address ends through `PersonlessMemberships#end!`, the same ending forgetting uses: the membership is forgotten, the login is closed (`close_login`), a `no_admin` issue is recorded if it was the last admin and the tenant still has an admitted member (when the tenant is left with no admitted member, none is recorded and one already recorded is cleared), and its connections drop after commit. A `no_admin` result never holds the save off. `LoginFollowsAddress` takes its locks in this order: the person, then those logins in the same id-ordered batch as the person's own, then it writes every login's address, and only then takes grants locks, one tenant at a time in tenant id order, for this tenant's left-behind memberships and for the other tenants a moved login's old address refused in (`PersonlessMemberships::Endings`). Provisioning and forgetting take them in the same order, and nothing that holds a grants lock writes an address another transaction could be writing too. A login found after the logins are locked rolls the save back with `PersonlessMemberships::LoginAppeared`; the HiBob sync records that as the one row's error. Logins linked to the person are untouched and move with the address. Someone who later takes the old address signs up afresh with no admin step.

A login's own address change works the same way in every other tenant. When a login's address changes, each of its memberships with no person that a leaver holding the old address refused in another tenant ends through `PersonlessMemberships#end_refused!`, after the address is written and before commit. Every change of a login's address goes through `User#replace_credentials!`. The ending reads the leaver rule again under that tenant's grants lock, against the old address, so a leaving committed before the lock is caught. It checks every tenant the login belongs to, linked or not, so a link undone before that lock is caught too. `LoginAddressRepair` writes the address first only when the repair changes it. A followed address goes through `User#replace_credentials!` alone. A clear writes the address, then takes its unlinks' and the endings' grants locks in one pass in tenant id order. An unlinking repair writes no address and takes its unlinks' locks in that same order. The login is still a member where it moved, so only the membership ends; a `no_admin` issue is recorded there if it was the last admin and the tenant still has an admitted member; when the tenant is left with no admitted member, none is recorded and one already recorded is cleared. A membership with no person whose address names no leaver, and a membership linked to the leaver, are untouched.

`User#access_ended?` is true when the account has at least one membership and none of them is admitted. It costs one query, asked on every request. A global admin, and an account with no membership yet, keep their access. When access has ended, sign-in with a proven password or Google identity is refused with "access has ended". A wrong password and a reset request get the same answer as for an unknown address.

The forms that take a typed address don't say whether an account has it. Devise runs in paranoid mode: a reset request redirects to sign-in with one notice for any address, blank and malformed ones included, and sign-in gives one message for a wrong password and an unknown address. The reset request only looks the address up and queues `Users::ResetPasswordInstructionsJob`, which makes the token and sends the mail, so the request makes no token and sends no mail, no raw token is stored in the queue, and a failed enqueue answers as an unknown address does. A disputed address (`User#address_disputed?`) gets the same answer, and the job sends nothing. The tenant's admins see that login under *Sign-ins to settle*, and a Google sign-in with the address tells the person to contact an administrator. Google sign-in refusals stay specific, since they follow a verified Google identity, not a typed address.

`color_scheme` is the person's own Auto / Light / Dark choice. It lives on User, not the tenant, so it follows them across tenants and no tenant can lock it. Auto follows the operating system; Light or Dark is written to `<html data-scheme>` (ADR-23).

### Global admin audit

`global_admin` makes an account an admin in every tenant. Every change to it leaves a row in `global_admin_changes`: the account's id, the new value, where the change came from and when. `User` writes the row in the save that changes the flag, so the two commit together. Every check on the source runs before the write, so the row can fail only in the database, and Postgres then aborts the whole transaction, flag included. The save locks the account's row and reads the stored flag first, so a copy loaded before another change, saving the value already stored, records nothing: one change, one row. A copy that names a source and sets the flag back to the value it loaded, after another save changed it, would change nothing, so it is refused: a validated save fails on `global_admin` with a message to reload and try again, and one that skips validation raises `User::GlobalAdminChangedElsewhere` ([#630](https://github.com/espaliahq/espalia/issues/630)).

A save that changes the flag must name its source first. Without one, a validated save fails with an error on `global_admin_source`, and a save that skips validation raises `User::GlobalAdminSourceMissing`. Either way the refusal comes before the write, so nothing is saved:

| `source` | Set by |
|---|---|
| `admin_task` | `bin/rails admin:create` |
| `seed` | `SeedAdmin.bootstrap!` |
| `console` | An operator changing the flag by hand: `user.update!(global_admin: false, global_admin_source: "console")` |
| `baseline` | Only the migration that created the table, one row for each account that held the flag then. The model refuses it. |

Global admins read the rows, newest first, on the Global admin audit page (`/settings/global_admin_changes`, in the user menu only for them) and through the `system_global_admin_changes` tool, both through `Operations::System::GlobalAdminChanges` ([#618](https://github.com/espaliahq/espalia/issues/618)). A row names its account by the email on the `users` row, or as a deleted account with its id. Times are UTC, as the rows belong to no tenant.

A saved row is read-only, so the model can't change, destroy or delete it. A row holds no tenant, name or email, and no foreign key, so it outlives its account. Forgetting a person unlinks their account in that tenant but keeps the global `users` row, so the audit still points at it and adds nothing of its own. Devise's cancel-account route (`DELETE /users`) deletes an account, as does a delete by hand; either way its rows keep an id that names nobody.

**The limit.** `update_column`, `update_columns`, `update_all`, `insert_all`, `upsert_all` and raw SQL skip the callbacks and leave no row. Three things guard them, and nothing else does. The recorded write check fails on a write to `users` from a file `config/write_ownership.yml` doesn't name. The `Espalia/WritesMustBeDeclared` cop flags a persistence call in an undeclared file (see [direct-writes.md](direct-writes.md)). Neither can tell which column a declared file writes. A database check constraint refuses any `source` outside the list, so raw SQL that writes a row can't invent one.

The same holds for the audit table itself. The class-level `delete`, `delete_by`, `delete_all`, `update_all`, `insert_all` and `upsert_all`, and raw SQL, on `global_admin_changes` skip the read-only guard. Only the write-ownership check and the cop stand in their way, as `app/models/user.rb` is the one declared writer.

---

## TenantUser (Tenant-scoped Membership)

```ruby
# Schema: tenant_users
#   id (uuid), tenant_id, user_id, person_id (nullable),
#   role (string, default: "member")
#   Unique index on [tenant_id, user_id]

class TenantUser < ApplicationRecord
  acts_as_tenant :tenant
  has_prefix_id :tnu

  belongs_to :tenant
  belongs_to :user
  belongs_to :person, optional: true

  ROLES = { member: "member", admin: "admin" }
  enum :role, ROLES, default: :member

  validates_uniqueness_to_tenant :user_id
end
```

`TenantUser.admitted` holds the memberships whose person the tenant still admits, plus those with no person whose address names no leaver and that are tied to no one it no longer admits. It is a subquery, never a join, so it holds through `includes`, `eager_load` and `joins`. Only admitted admins count as a tenant's last admin.

TenantUser carries the user's role within a tenant and optionally links to a Person domain entity. The `person_id` association is the bridge between authentication (User → TenantUser) and domain (Person). The link is recorded on the grants stream and written by its projection; change it with `TenantUser#link_to!` (see [authorization.md → Where the tenant role lives](../guidelines/authorization.md#where-the-tenant-role-lives)).

---

## Person (ActiveRecord)

```ruby
# Schema: people
#   id (uuid), tenant_id, name (string), email,
#   job_title, department, role_id, level_id,
#   external_id, hris_source, status, hris_raw_data (jsonb),
#   manager_id (uuid, nullable, self-referencing)

class Person < ApplicationRecord
  acts_as_tenant :tenant
  has_prefix_id :per

  belongs_to :manager, class_name: "Person", optional: true
  has_many :direct_reports, class_name: "Person", foreign_key: :manager_id, dependent: :nullify
  has_one :tenant_user, dependent: :nullify
  has_one :user, through: :tenant_user
end
```

---

## Controller Boundary (resolving tenant and person)

```ruby
class ApplicationController < ActionController::Base
  before_action :authenticate_user!
  set_current_tenant_through_filter
  before_action :set_tenant

  def current_tenant_user
    @current_tenant_user ||= current_user.tenant_users.find_by(tenant: ActsAsTenant.current_tenant)
  end
  helper_method :current_tenant_user

  def current_person
    @current_person ||= current_tenant_user&.person
  end
  helper_method :current_person

  private

  def set_tenant
    tenant = Tenant.find_by(id: session[:current_tenant_id])
    set_current_tenant(tenant)
  end
end
```

Domain-facing code (commands, events, projections) references `person_id`, never `user_id`.

---

## Template Library (cross-tenant)

```ruby
# framework_templates table (NO tenant_id, NOT acts_as_tenant)
#   id, name, description, author_tenant_id (nullable),
#   published_at, tags (string[]), snapshot (jsonb)

class FrameworkTemplate < ApplicationRecord
  # NOT acts_as_tenant — cross-tenant resource
  belongs_to :author_tenant, class_name: "Tenant", optional: true
end
```

Fork operation: deserialise snapshot → emit `FrameworkCreated` + all structural/content events into a new tenant-scoped stream.
