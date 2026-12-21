# Runbook: Feed a tenant's Person Development from the Org Graph

Use this to move a tenant's framework assignments, role and level moves, offboarding and reporting managers from the HRIS sync to the Org Graph (story 9.1). Afterwards `OrgGraph::SyncHandlers::PersonDevelopmentFeed` reconciles a person's Person Development stream on every change to their title, level, manager or employment, and `OrgGraph::PersonDevelopmentSweepJob` reconciles everyone after each sync and once a day. The sync itself assigns, moves and offboards no one, and refuses a tenant that is not fed.

Only HRIS-held people are placed. Someone Espalia holds keeps the assignment people gave them, and the feed records their reporting manager from the Org Graph. The cut-over neither lists them nor issues anything for them: the sweep that follows it brings their reporting managers into line, as it does in every fed tenant.

## Before you start

The tenant's people must be cut over first ([org-graph-people-cutover.md](org-graph-people-cutover.md)); the cut-over refuses otherwise.

The cut-over refuses to run while that tenant's sync is running. If one says `A sync is running`, wait for the sync to end and run it again. The cut-over also refuses while `person_development/current_assessment`, `assessment_cycles/current_state` or `frameworks/published_state` is rebuilt; run it again once the rebuild ends.

No deploy step: the change adds one nullable column and no projection.

## Steps

1. Dry-run it for one tenant:

   ```bash
   bin/rails "org_graph:person_development:cut_over[<tenant id>]"
   ```

   It reconciles every HRIS-held person without issuing anything and prints, for each kind of change, how many people it would touch and their ids, never names or emails:
   - **clear manager**: people whose HRIS recorded that they have no manager while Person Development still holds one. The old sync never cleared a lost manager, so these are expected. Before this release a withheld `reportsTo` was written as "no manager", so check each id against HiBob before you confirm them. If HiBob names a manager for one, stop: the next sync cannot correct it, so raise it before cutting over.
   - **leaver withdraw** and **leaver unassign**: people whose Org Graph stream says they left, but who are still enrolled in an open cycle or assigned to a framework. These are expected too: the apply withdraws and unassigns them, as the feed does for any leaver, including one already forgotten.
   - anything else, marked **(unexpected)**: an assignment, move, manager record or offboarding the old sync should already have made. Any of these stops the cut-over, unless you accept the feed's changes ([below](#when-person-development-has-drifted-since-the-last-sync)).
   - **could not be read**: each id with the class of the error that stopped it. Any entry here stops the cut-over too.

   It ends with a `confirmation:` code, a digest of the ids under those three headings.

2. To read the full error for an id that could not be read, ask for it in a console. It reconciles that one person as the dry run does, issues nothing and rolls back:

   ```ruby
   OrgGraph::PersonDevelopmentCutover.new(Tenant.find("<tenant id>")).failure_for("<person id>")&.full_message
   ```

   If there are unexpected changes, look up the ids in a console. Usually the old sync could not apply a mapping (an unmapped title, a missing level) or the person changed since the last sync. Fix the mapping and dry-run again. A sync cannot settle them, since it refuses a tenant that is not fed; when they are changes the feed should make, follow [the drift section](#when-person-development-has-drifted-since-the-last-sync).

3. Apply it, passing the confirmation the dry run printed:

   ```bash
   bin/rails "org_graph:person_development:cut_over[<tenant id>,<confirmation>]"
   ```

   It recomputes the changes, reading each person's Org Graph stream again, and refuses unless the same people would have their managers cleared or be offboarded, and nothing unexpected appeared. Someone who returned since the dry run no longer counts as a leaver, so the apply refuses. A confirmation from an earlier dry run, including one printed before leavers were counted, no longer matches, so dry-run again. If it refuses, dry-run it again and check the new ids. It ends `fed from the Org Graph: yes` once it has made those changes and kept the cut-over.

   The apply holds the Org Graph structure's lock exclusively from its start to its commit, so Org Graph writes in that tenant wait for it: a sign-in that records a new person, an edit to someone's facts, a structure change. Measured locally, an apply for 300 HRIS-held people took 3.6 seconds (100 took 0.9), about 12 ms a person. The dry run takes no such lock. The apply can't preview before taking it: what it confirms and refuses rests on that preview, and a change landing between the two would go unchecked.

4. Run a sync. The job log's `person_development=` lists what the handler did during the sync, and a `[OrgGraph::PersonDevelopmentSweep]` line follows with the sweep's counts. Both should be empty for a tenant whose people did not change, with `errors` at 0.

## When Person Development has drifted since the last sync

Person Development can drift from the HRIS between a tenant's last sync and its cut-over. A title mapping edited since then gives a **change level** or **change role**. A title mapped since then gives an **assign**. Someone assigned without the reporting manager the HRIS names, in any framework they are assigned in, gives a **record manager**. The strict cut-over refuses each of these, and its refusal names `ACCEPT_FEED=1`.

With `ACCEPT_FEED=1`, the cut-over lists those four kinds under their own headings, with counts and ids, and the apply makes them through the feed, reading each person again inside the same locked transaction. Its confirmation covers every listed kind and id.

1. Dry-run it with the flag:

   ```bash
   ACCEPT_FEED=1 bin/rails "org_graph:person_development:cut_over[<tenant id>]"
   ```

2. Read every listed id before you confirm, in a console, against the HRIS and the mappings. Check that each assignment, move and manager is the one the person should have. The confirmation digests each listed person's id by kind and, under `ACCEPT_FEED`, the framework, role, level and manager ids each change would write. The apply refuses if any of those differ from the dry run's, but it cannot tell whether the dry run's were right: that check is yours.

3. Apply it, with the flag again:

   ```bash
   ACCEPT_FEED=1 bin/rails "org_graph:person_development:cut_over[<tenant id>,<confirmation>]"
   ```

   The flag is per run and stored nowhere. A confirmation printed by a dry run without it never matches an apply with it, so dry-run again with the flag.

The flag never accepts a withdrawal or unassignment for someone who has not left, or anyone listed under **could not be read**. Those still stop the cut-over.

## What changes for a fed tenant

- A new title or level reaches Person Development as one role or level change, even when both change in one sync.
- A leaver is withdrawn from the open cycle, then unassigned, when their `PersonLeft` is written. A sync the absence brake holds writes no `PersonLeft` for the people HiBob stopped returning, so it withdraws none of them. Someone HiBob still returns as inactive is a leaver all the same.
- A returner is assigned again from their current title.
- A manager is recorded when the HRIS names one, and cleared only when the HRIS itself recorded none. A withheld or unreadable manager field leaves it alone.
- A title mapping edited between syncs lands with the next sync's sweep.
- A command the domain refuses rolls back alone, is logged, and is counted under `errors`; the sweep tries again after the next sync.
- While a projection the feed reads is rebuilt, every reconcile is refused. A reconcile an Org Graph change set off is queued as `OrgGraph::PersonDevelopmentReconcileJob`, which runs again about once a minute until the rebuild ends, 60 runs at most. An HRIS sync counts it under `retried`. The sweep skips everyone and counts them under `skipped_while_rebuilding`. The first sweep after the rebuild, after a sync or the daily one, catches them up.

## Going back

A cut-over is one-way. The HRIS sync no longer assigns, moves or offboards anyone, so a tenant handed back would have no Person Development at all. The way back is to revert the code that removed that, then clear `person_development_fed_at`.
