# Runbook: Feed a tenant's Person Development from the Org Graph

Use this to move a tenant's framework assignments, role and level moves, offboarding and reporting managers from the HRIS sync to the Org Graph (story 9.1). Afterwards `OrgGraph::SyncHandlers::PersonDevelopmentFeed` reconciles a person's Person Development stream on every change to their title, level, manager or employment, and `OrgGraph::PersonDevelopmentSweepJob` reconciles everyone after each sync. The sync itself assigns, moves and offboards no one, and refuses a tenant that is not fed.

Only HRIS-held people are fed. Someone Espalia holds keeps the assignment people gave them.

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
   - anything else, marked **(unexpected)**: an assignment, move or offboarding the old sync should already have made. Any of these stops the cut-over.
   - **could not be read**: each id with its reason. Any entry here stops the cut-over too.

   It ends with a `confirmation:` code, a digest of the ids under those three headings.

2. If there are unexpected changes, look up the ids in a console. Usually the old sync could not apply a mapping (an unmapped title, a missing level) or the person changed since the last sync. Fix the mapping, or run a sync, then dry-run again.

3. Apply it, passing the confirmation the dry run printed:

   ```bash
   bin/rails "org_graph:person_development:cut_over[<tenant id>,<confirmation>]"
   ```

   It recomputes the changes, reading each person's Org Graph stream again, and refuses unless the same people would have their managers cleared or be offboarded, and nothing unexpected appeared. Someone who returned since the dry run no longer counts as a leaver, so the apply refuses. A confirmation from an earlier dry run, including one printed before leavers were counted, no longer matches, so dry-run again. If it refuses, dry-run it again and check the new ids. It ends `fed from the Org Graph: yes` once it has made those changes and kept the cut-over.

4. Run a sync. The job log's `person_development=` lists what the handler did during the sync, and a `[OrgGraph::PersonDevelopmentSweep]` line follows with the sweep's counts. Both should be empty for a tenant whose people did not change, with `errors` at 0.

## What changes for a fed tenant

- A new title or level reaches Person Development as one role or level change, even when both change in one sync.
- A leaver is withdrawn from the open cycle, then unassigned, when their `PersonLeft` is written. A sync the absence brake holds writes no `PersonLeft` for the people HiBob stopped returning, so it withdraws none of them. Someone HiBob still returns as inactive is a leaver all the same.
- A returner is assigned again from their current title.
- A manager is recorded when the HRIS names one, and cleared only when the HRIS itself recorded none. A withheld or unreadable manager field leaves it alone.
- A title mapping edited between syncs lands with the next sync's sweep.
- A command the domain refuses rolls back alone, is logged, and is counted under `errors`; the sweep tries again after the next sync.
- While a projection the feed reads is rebuilt, every reconcile is refused. The sweep skips everyone, since the rebuild empties the assignments it picks from, and counts them under `skipped_while_rebuilding`; the next sync's sweep catches them up.

## Going back

A cut-over is one-way. The HRIS sync no longer assigns, moves or offboards anyone, so a tenant handed back would have no Person Development at all. The way back is to revert the code that removed that, then clear `person_development_fed_at`.
