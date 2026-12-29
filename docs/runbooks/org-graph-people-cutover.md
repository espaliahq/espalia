# Runbook: Cut a tenant's people columns over to the Org Graph

Use this to hand a tenant's `people.job_title`, `manager_id` and `status` to the Org Graph person streams (story 1.4). Afterwards `OrgGraph::Projections::PeopleColumns` is the only writer of those three columns, so the row always agrees with the stream. The HRIS sync refuses to run for a tenant until it is cut over, as it writes those columns only through the streams. Readers of `people` see no change.

The other columns stay with the sync. Name, email and external id are identifiers and never go in an event. `department` waits for a level mirrored from an HRIS field (6.7). `level_id` and `role_id` are the framework mapping, which E9 moves. The `hris_level_ordinal` column is dropped: a person's level is their Org Graph level fact.

## Before you start

A tenant on its first HRIS sync (`Tenant#hris_first_sync?`: no sync has finished, no one came from the HRIS, and neither cut-over has run) needs neither this runbook nor the Person Development one: that sync cuts it over to both, then syncs. Any other tenant, such as one holding people from a sync that stopped partway or one cut over by hand, follows the steps below. If that cut-over refuses, follow [When the first HRIS sync refuses](#when-the-first-hris-sync-refuses); if it keeps waiting, [When the first HRIS sync waits](#when-the-first-hris-sync-waits).

No sync runs for such a tenant until it is cut over, so the cut-over records anyone the Org Graph doesn't hold yet from their row, as of the cut-over day. Once the tenant is cut over to both, its next sync writes HiBob's facts as they differ ([org-graph-first-sync.md](org-graph-first-sync.md)).

The sync reads the flag once, at its start, so the cut-over refuses to run while that tenant's sync is running. If it says `A sync is running`, wait for the sync to end and run it again.

## Deploy

The deploy that ships this projection needs `REBUILD_ON_DEPLOY=org_graph/people_columns`. Events of its types already exist, so predeploy will not stamp it on its own, and `verify` fails without the rebuild. The rebuild is quick and changes nothing: no tenant is cut over yet, and for a tenant that isn't, the projection writes nothing. Remove the variable after the deploy.

## Steps

1. Dry-run it for one tenant. It does the whole cut-over and then rolls it back:

   ```bash
   bin/rails "org_graph:people:cut_over[<tenant id>]"
   ```

   It prints counts and person ids, never names or emails:
   - **recorded from their row**: people with no stream yet, such as someone added by hand or on first sign-in. A person with an HRIS external id is recorded as that provider's, and anyone else as Espalia's.
   - **leavers dated by**: how many inactive people took their leaving date from each source, best first. *hris termination date* is the termination date in the HiBob record the row last stored. *row updated* is the day the row last changed, used when that was before the cut-over day; any later write to the row moves it, so it can fall after the person truly left. *first recorded* is the cut-over date, for a leaver with no other evidence. A termination date after the cut-over day dates nothing yet: while the HRIS sync is on, someone recorded as HiBob's holds it as an upcoming leaving date, stamped with the account saved then, which corrects their leaving on its day. Retention counts from this date, so a large *first recorded* count means those leavers are kept longer than the tenant's period says.
   - **could not be recorded**: each id with the class of the error that stopped it. Any entry here stops the cut-over.
   - **differs from the stream**: for each column, the people whose row disagrees with what their stream rebuilds. Any entry here stops the cut-over too.

2. To read the full error for an id that could not be recorded, ask for it in a console. It records that one person as the cut-over does and rolls the record back, so it keeps nothing:

   ```ruby
   OrgGraph::PeopleCutover.new(Tenant.find("<tenant id>")).failure_for("<person id>")&.full_message
   ```

   If there are differences, look up the ids in a console. The usual one is `manager_id`: a row the old sync wrote can keep a manager HiBob dropped, while the stream records the loss. If the stream is right, accept it in step 3. If the row is right, record the correction in the stream first (see *If it goes wrong* in [org-graph-first-sync.md](org-graph-first-sync.md)), then dry-run again.

3. Apply it:

   ```bash
   APPLY=1 bin/rails "org_graph:people:cut_over[<tenant id>]"
   ```

   Add `ACCEPT_STREAM=1` to take the stream's values for the differences the dry run listed. It ends `cut over: yes` when it has kept the cut-over.

4. Run a sync. `errors=` should be 0. A title, manager or status HiBob changed now reaches the row through its event, and someone HiBob stops returning gets `PersonLeft`. A failed absence write delays offboarding by one sync and is reported: the person stays active with an entry in `errors`, and the next sync writes their `PersonLeft`.

## When the first HRIS sync refuses

A tenant's first sync runs both cut-overs, in one short transaction, before it writes anyone. Everyone added by hand or on first sign-in is recorded as Espalia's, and the sync then adopts those HiBob holds by email. When either cut-over refuses, both roll back, the sync writes nothing, and the job logs `[HrisSyncJob] Sync refused for tenant <id>` with this runbook to follow and, while error messages are logged, the reason in counts, column names, kinds of change and, when the changes are not the ones confirmed, a 12-character digest of them. It never names a person or gives their email or id. The dry-run in step 1 lists the ids behind it. The HRIS page tells the tenant's admins the first sync wrote nothing and links here. The tenant is still never synced, so each scheduled sync refuses the same way until you act.

1. Dry-run the people cut-over, as in step 1 above, and read the ids it lists.

2. Fix what you can, then apply the people cut-over. A row that differs from its stream usually holds a manager the stream can't record, such as someone set as their own manager. Correct the row, dry-run again, and apply once it lists no differences:

   ```bash
   APPLY=1 bin/rails "org_graph:people:cut_over[<tenant id>]"
   ```

   To take the stream's values for the differences that remain, add `ACCEPT_STREAM=1`. Step 3 stops until this apply ends `cut over: yes`.

3. Feed the tenant: dry-run, then apply, as in [org-graph-person-development-cutover.md](org-graph-person-development-cutover.md). A tenant that has never synced holds no HRIS people, so the dry run lists no changes; apply it with the confirmation it prints.

4. Run a sync. It now runs as any fed tenant's does, adopting the people HiBob holds by email.

A hand-entered manager that HiBob replaces on the day of the first sync leaves no reporting-line entry, as both periods start that day.

## When the first HRIS sync waits

A first sync waits, writing nothing, while a sweep or an erasure holds off this tenant's cut-over, or while the Org Graph structure or a projection the feed reads is rebuilt. The job tries again every ten minutes. After six tries it stops, logs `[HrisSyncJob] Sync stopped waiting for tenant <id>`, and the HRIS page tells the tenant's admins to press Sync now.

1. Check that no rebuild is running and no sweep or erasure job is stuck for the tenant.
2. Press Sync now on the HRIS page, or wait for the next scheduled sync.

A first sync that stops after the cut-over commits leaves the tenant cut over and fed but never synced. That needs nothing from you: the next sync runs as any fed tenant's does.

## When the first HRIS sync fails

A first sync that ends on any other error, such as HiBob refusing the API key or failing after its retries, notes it on the HRIS config while the tenant's first sync is still to come. The job's own line names the error: `[HrisSyncJob] Auth failed for tenant <id>` for a refused key, and otherwise the job's failure and the error report. The HRIS page shows no error text. For a refused key it tells the tenant's admins to check the service user id and API token and save them again; for any other error it tells them the first sync failed and to press Sync now.

1. Find the job's failure or log line for the tenant, and read the error report for its class.
2. For a refused key, ask the tenant's admin to check the HiBob service user and save it again. For a HiBob outage, wait for it to pass. Otherwise, fix the cause the error names.
3. Press Sync now on the HRIS page, or wait for the next scheduled sync. A sync that finishes clears the note.

## There is no way back

A cut-over is for good. The HRIS sync has no direct write to the three columns to hand them back to, and the streams keep everything. To correct a person's title, manager or status, record the change in their stream.
