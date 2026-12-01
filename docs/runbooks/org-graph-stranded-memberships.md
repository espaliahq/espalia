# Runbook: Close memberships in retired units

Retiring a unit closes the memberships in it. `org_graph:stranded_memberships` finds any membership still open in a retired unit and closes it the same way:

- If the retirement named exactly one successor and that unit is still live, the member moves to it.
- Otherwise the membership ends, on the day the retirement would have ended it.

Each change goes through the Org Graph commands, as the system, so the person's history and every projection agree.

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

   Each line reads `[<tenant id>] <n> stranded: <n> ended, <n> moved, <n> already closed, <n> failed`. A member the successor already holds, or who has left, counts as ended.

3. Run the dry run again. Every tenant should print `0 stranded`.

## What to expect

- Running it twice is safe. The second run finds nothing to close.
- Each membership is closed in its own transaction, under the structure's shared lock and the person's lock, and checked again there. One an editor or a sync closed meanwhile counts as already closed.
- A forgotten person's membership is left alone, and counts as already closed.
- While a tenant's member list is being rebuilt, the task prints `not closed: the member list is being rebuilt; run this again once it ends` for that tenant and carries on with the rest.
- A membership that fails is reported to the error tracker with its tenant id, and the run carries on. Run the task again once the cause is fixed.
