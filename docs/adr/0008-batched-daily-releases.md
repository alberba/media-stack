# Releases are cut as one daily batch, not per merge

Supersedes the publication trigger in ADR-0007. Cutting a release on every
green merge produced many versions in a few days — each one a separate
follower transaction on every host that follows merges, with its own
snapshot, service restarts and in-progress window. Merges now accumulate on
main and the automatic release workflow cuts a single release per day
(02:00 UTC, or on demand), still gated on a green CI run on the exact main
commit it tags.

The rest of ADR-0007 is unchanged: a release still carries the deployment
manifest identifying the CI-tested source commit, opted-in hosts still poll
published releases every five minutes, and per-host follower transactions
still apply only the affected services. `scripts/auto-release.sh` already
summarises the whole range since the previous tag, so batched notes cover
every accumulated bump. Major image updates, breaking changes and Worker
changes still stop the automatic path and wait for a manual release.

## Consequences

- A merged compatible bump can wait up to a day before it is released and
  deployed. Urgent security fixes keep their own path through the security
  monitor's verified pins (ADR-0006), which do not wait for a release.
- Hosts see at most one automatic deployment transaction per day instead of
  one per merge, and the hub no longer observes a deployment in progress
  several times a day.
- If main's head has no green CI run at the scheduled time, that day simply
  produces no release; the next day batches everything again.
