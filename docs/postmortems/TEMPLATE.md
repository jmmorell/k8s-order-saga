# NNNN: <title>

Blameless format: describe what the system and the process did, not who erred. Every time and
number comes from `docs/evidence/drills/<drill>/` or `git log`; anything missing is written
`TODO(author)`. Delete the prompts when the section is filled in.

- Date: <YYYY-MM-DD>
- Drill: `<drill>` (evidence in `docs/evidence/drills/<drill>/`)
- Status: draft | reviewed by the author

## Summary

One paragraph: what broke, for how long, how it was noticed and how it was fixed.
Evidence: all of the files below, condensed.

## Impact

What users and the saga felt: orders cancelled or stuck, SLO ratio, emails sent, anything that was still serving.
Evidence: `*-metrics.txt` (payments, inventory, completed orders, `saga:slo_good_ratio:rate5m`), `*-alerts.txt`.

## Timeline (UTC)

One line per event, `HH:MM:SS` UTC, oldest first: the break commit and push, the first symptom, the alert, the email, the diagnosis, the revert, the recovery.
Evidence: `*-events.txt` (all namespaces, absolute UTC times), `*-emails.txt`, `*-alerts.txt` (`activeAt`), `*-nodes.txt` (condition transition times), `*-apps.txt`, `*-rollout.txt`, `*-git.txt` and `git log --format='%h %cI %s'`.

## Detection

How the problem was noticed: which alert fired, how long after the break, whether the email arrived, and what no alert caught.
**Time to detect (MTTD)** = the time the alert is FIRING (Prometheus `activeAt` plus the rule's `for`, equivalently the FIRING state time; the email time is later because of Alertmanager grouping) minus the time Argo CD synced the break commit. State it in minutes and seconds.
Evidence: `*-alerts.txt` (`activeAt` of each alert), `*-apps.txt`, `*-events.txt` and `*-git.txt` (when Argo CD synced the break commit), `*-emails.txt` (Created time of each FIRING and RESOLVED mail, for the delay after FIRING).

## Root cause

Why it happened, down to the mechanism: the change, the missing check, the assumption that failed. Say why the system allowed it, not who made it.
Evidence: `*-git.txt`, `git show <commit>`, `*-rollout.txt`, `*-events.txt`.

## Resolution

What was done to restore service, in order, and why it worked (for a Git-driven drill: the revert commits and Argo CD syncing them).
**Time to recover (MTTR)** = the time the workload is healthy again (Argo CD `Healthy`, the SLO ratio back, or the rollout complete) minus the revert push time. State it in minutes and seconds.
Evidence: `*-git.txt` (revert commit time), `*-apps.txt` and `*-metrics.txt` (healthy again), `*-events.txt` and `*-rollout.txt` (rollout complete), the `after-*` files.

## What went well / badly

Two short lists: what limited the damage or sped up recovery, and what slowed it down or was luck.
Evidence: `*-alerts.txt`, `*-emails.txt`, `*-rollout.txt`, `*-nodes.txt` (for example old pods still serving, a node lost).

## Follow-ups

Concrete actions, each with an owner and a place to track it (`docs/backlog.md` or an issue): a missing alert, a threshold, a runbook, a test.
Evidence: the gaps named in the two sections above.
