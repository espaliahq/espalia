# Runbook: Close memberships in retired units

Retiring a unit closes the memberships in it. `org_graph:stranded_memberships` finds any membership still open in a retired unit and closes it the same way:

- If the retirement named exactly one successor and that unit is still live, the member moves to it, unless another provider supplies the successor and refuses the move.
- Otherwise the membership ends, on the day the retirement would have ended it.

Each change goes through the Org Graph commands, as the system, so the person's history and every projection agree.

It is a one-off repair, run by hand, with no schedule. It takes about 26 ms a membership on a development machine, so a tenant with 1,000 stranded memberships takes under a minute; allow a few times that against a remote database. The dry run takes a single query per tenant.

## Steps

1. Run the dry run. It changes nothing and prints one count per tenant:

   ```bash
   bin/rails org_graph:stranded_memberships
   ```

   Each line reads `[<tenant id>] <n> stranded`. It names no one.

2. Close them:

   ```bash
   APPLY=1 bin/rails org_graph:stranded_memberships
   ```

   Each line reads `[<tenant id>] <n> stranded: <n> ended, <n> moved, <n> already closed, <n> failed, <n> left open, <n> without a retirement record`. A member the successor already holds, who has left, or whose move the successor's provider refused, counts as ended. A tenant with nothing stranded prints `[<tenant id>] 0 stranded` alone. A tenant whose member list or structure is being rebuilt prints `skipped`, and one that raised prints `failed` and its error class; run the task again for those.

3. Run the dry run again. A tenant whose run closed every membership prints `0 stranded`. Otherwise it prints as many as its run left open, found without a retirement record, or failed to close, since a failed close leaves its membership open.

## What to expect

- Running it twice is safe. Once a run closes every membership, the next finds nothing to close. After a run that left some open or failed to close some, the next finds those again.
- Each membership is closed in its own transaction, under the structure's shared lock and the person's lock, and checked again there. One an editor or a sync closed meanwhile counts as already closed.
- The task leaves a membership open, and still counts it, when the member list shows it but the person's own history doesn't hold it, or when the person has been forgotten. Look into each tenant that reports one: a member list that disagrees with the history clears with a rebuild ([projection-rebuild.md](projection-rebuild.md)).
- The task also leaves open, and counts apart, a membership in a unit the member list shows as retired but whose structure stream holds no retirement. With no retirement to follow, it guesses neither a successor nor a date. The Org Graph's commands always record a retirement, so a count here means the unit list disagrees with the structure stream, which a rebuild clears.
- While a tenant's member list or structure is being rebuilt, the task neither counts nor closes its memberships. It prints `skipped: the member list or the structure is being rebuilt; run this again once it ends` for that tenant, in a dry run too, and carries on with the rest.
- A rebuild of the member list or the structure that starts during a tenant's run waits until that tenant's run ends. The check holds for the whole run, not just its start, so no membership is closed while either is rebuilt.
- A membership that fails is reported to the error tracker with its tenant id, and the run carries on. So is a tenant whose count fails: it prints `failed: <error class>`. Run the task again once the cause is fixed.
