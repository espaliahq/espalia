# Runbook: Restore an admin to a tenant that has none

A tenant needs an admin it still admits: one whose person hasn't left and hasn't been forgotten. When every admin has left, the tenant still has members but no one who can manage it.

Espalia notices this from the tenant's own state after every HRIS sync, role change, new account, link or unlink, destroyed membership, admin's personless membership ending and marked leaving or return, and daily for every tenant. The first time it finds at least one admitted member and no admitted admin, it records an `HrisSyncIssue` of kind `no_admin` and reports `HrisSyncIssue::NoAdmin` to the error tracker, handled, with the tenant id and nothing else. It doesn't report again while the state lasts. The issue clears itself at the next check after an admitted admin exists again, or once no admitted member is left. If the state comes back later, it reports again.

## What the report means

The tenant named by `tenant_id` has at least one admitted member and no admitted admin. Nobody in it can change roles, settings or permissions until an operator makes someone an admin.

A global admin doesn't count as the tenant's admin, so a tenant run only by a global admin raises this report too, by design.

## Steps

Running this against production needs the operator's own go-ahead. Get it before step 3, along with the organisation's request naming the person to promote.

1. Confirm the tenant still has no admitted admin. In a Rails console:

   ```ruby
   tenant = Tenant.find("<tenant id>")
   ActsAsTenant.with_tenant(tenant) { TenantUser.admitted.where(role: :admin).exists? }
   ```

   `true` means an admin is back, and there is nothing to do. Ask the tenant itself, not the issue row: a check that failed leaves no row, while the tenant still has no admin.

2. Find the account of the person the organisation named. It must belong to someone the tenant admits, and the person must hold exactly one account:

   ```ruby
   account = ActsAsTenant.with_tenant(tenant) do
     TenantUser.admitted.where(person_id: Person.admitted.find("<person id>").id).sole
   end
   ```

3. Make that account an admin through the role command, as the system. Put a reference to the request you are acting on, such as its ticket id, in `correlation_id`, so the role event records why it was made:

   ```ruby
   ActsAsTenant.with_tenant(tenant) do
     AuditMetadata.with(acting_via: :system, correlation_id: "<request reference>") do
       AccountGrants::CommandHandler.new.set_role(account, "admin")
     end
   end
   ```

4. Repeat step 1. It now prints `true`. The role command also checks the tenant's state when it finishes, so the issue row is gone:

   ```ruby
   ActsAsTenant.with_tenant(tenant) { HrisSyncIssue.find_by(kind: "no_admin") }
   ```

## Never update the row

Don't set `tenant_users.role` by hand. The account grants stream holds every role change with who made it and when, and the role command checks the change there before it writes the row. A row updated by hand disagrees with the stream and records no reason.
