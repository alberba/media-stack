# Releases and upgrades

An Instance follows published releases of the Template. Renovate proposes image
bumps on main; compatible ones are merged and released automatically (see
[Automatic releases and upgrades](#automatic-releases-and-upgrades)), and maintainers
test and bundle the rest into a release. What's Up Docker
(the monitoring Profile) reports upstream image updates, not tested Template
releases, and must not replace this upgrade procedure.

Optional [automatic security updates](profiles.md#automatic-security-updates) install
verified upstream fixes through an Instance-owned image override. Those pins take
precedence over bundled image tags; review them when moving to a Template release.
Major app changes remain manual, even if an upstream image also fixes vulnerabilities.

## Versioning and maintainer checklist

Use stable SemVer tags `vMAJOR.MINOR.PATCH`:

- Major: manual intervention, removed Profiles, renamed settings, or incompatible
  App data migrations. Declare all manual steps and database downgrade limits.
- Minor: new Profiles/settings and compatible image bumps.
- Patch: compatible fixes.

Before releasing, add `docs/releases/vX.Y.Z.md`, using the headings below. All
releases, including patches, need notes. The upgrade command displays every note
between the installed version and its target. A major release always requires
Operator confirmation. Use `Breaking changes: yes` for an incompatible migration
in any release (prefer a major).

```markdown
# vX.Y.Z
Breaking changes: no

## Images bumped
- Old and new image tags, including the Worker when applicable.

## New settings
- Name, default, purpose; write None when there are none.

## New Profiles
- Name and purpose; write None when there are none.

## Fixes
- Operator-visible changes.

## Manual steps
- Ordered steps to perform before continuing, or None.
- Database migration/downgrade limits and the backup needed to restore App data.
```

Run `scripts/release.sh vX.Y.Z`. It requires a clean main branch, validates the
Core, each Profile individually, all Profiles together, GPU and Worker configs,
runs all `tests/*.test.sh` (including the provider check against the pinned
Gluetun image), and then creates an annotated local tag. Validation is shared with
CI through `scripts/check.sh release`, which also runs lint and builds local
images. Use a dedicated Linux test machine: the real-app Wiring test starts a
second scratch stack. See [testing and failure diagnosis](agents/testing.md) for
prerequisites, CI coverage and preserved logs. It uses a temporary .env
and never reads Instance secrets. Tests needing root must run with sudo. Review
the resulting tag, then publish explicitly:

```sh
git push origin vX.Y.Z
gh release create vX.Y.Z --verify-tag --title vX.Y.Z --notes-file docs/releases/vX.Y.Z.md
```

The first release must tag a commit in the public Template history. Publish tags
in ascending version order on main; never move a published tag. Verify on a real
Instance before publishing, including enabled Profiles and the VPN. Test results
with simulated Docker do not replace this check.

## Operator commands

From the Instance clone (requires Bash 4+, Git, curl, Python 3 and Docker Compose):

```sh
scripts/upgrade.sh --version
scripts/upgrade.sh --list
scripts/upgrade.sh --dry-run             # defaults to latest stable GitHub Release
sudo scripts/upgrade.sh [vX.Y.Z]
sudo scripts/upgrade.sh --rollback
```

The script fetches published stable Releases from `alberba/media-stack`, fetches
their tags from origin, and refuses dirty tracked files or untracked Template
files. Ignored Instance files, including .env, remain in place. Dry-run fetches
metadata/tags but changes no checkout, version record, .env or running services.
Version state lives in `.git/media-stack-upgrade/`, outside the Template.

Existing clones infer their base from the latest reachable release tag. A commit
beyond it is reported as unreleased. Unknown/local/fork commits require an
explicit `--assume-version vX.Y.Z`; without reachable releases, specify a base
published release as well. This selects a changelog base, not a claim that the
local code matches it. Keep a full clone, not a shallow clone.

Read every intermediate release's manual steps. With the backup Profile enabled,
the script takes a backup before changing code
or asking for manual steps. Otherwise it prints the backup instructions. It asks
for explicit confirmation immediately before each breaking release; perform that
release’s manual steps before confirming. Missing settings prompt to run the target
`setup.sh` (current values are defaults) or fill just the missing variables.
Only confirmed new settings are appended in the latter mode. init.sh runs at
each intermediate release, followed by pull, build of local images, up and a
bounded wait for verify.sh. Settings from intermediate releases are therefore
processed even when jumping several versions. The script clears exported Template
settings so Compose and init.sh both read .env.

If an upgrade fails, its original checkout, attempted target and last verified
release remain recorded. `--version` reports the last verified release. The script
offers rollback and exits unsuccessfully even if rollback
succeeds. You can also rerun `--rollback`. Rollback restores the previous code
and images, rebuilds local images, and verifies the Instance; it preserves .env
and all App data. A failed rollback keeps recovery state so it can be retried.

**Rollback does not undo database migrations.** Restore App data from the backup
when release notes require it: [backup guide](backup.en.md). New .env settings
remain after rollback. Restart your Worker with the release's matching Tdarr
image after an upgrade or rollback.

## Automatic releases and upgrades

Compatible changes flow from Renovate to the Instance without the Operator
([ADR-0005](adr/0005-automatic-compatible-releases.md)):

1. **Renovate** merges minor, patch and digest updates once CI passes. Major
   updates and Tdarr (which must match the Worker's node) stay as PRs.
2. **Automatic release** (`.github/workflows/auto-release.yml`, daily at 02:00 UTC
   or on demand) runs `scripts/auto-release.sh` on main once CI is green. Merges
   accumulate on main during the day and are cut as a single batched release
   ([ADR-0008](adr/0008-batched-daily-releases.md)). It writes
   `docs/releases/vX.Y.Z.md` from the history, commits it, tags and publishes the
   release: minor for image bumps, settings or stacks, patch otherwise. It does
   nothing, and the maintainer releases by hand with `scripts/release.sh`, when the
   range since the last release has a major image update, a `BREAKING CHANGE`, a
   Worker change or release notes already being prepared.
3. **Unattended upgrades** on the Instance. Install the daily timer once:

   ```sh
   sudo scripts/upgrade.sh install            # daily at 04:30 in TZ
   sudo scripts/upgrade.sh install --at 03:15
   systemctl disable --now media-stack-upgrade.timer   # turn it off
   ```

   It runs `scripts/upgrade.sh --unattended`: the normal upgrade (backup, init,
   pull, up, verify) without prompts. It applies releases in order and stops before
   the first one that needs the Operator (major version, `Breaking changes: yes` or
   a new setting missing from `.env`), reporting it once. A failed upgrade rolls
   back code and images automatically. Results go to the journal
   (`journalctl -u media-stack-upgrade`), and the hub reports a failed deployment or a
   held release. It shares the security updater's lock,
   and Git runs as the clone's owner. Releases are fetched over HTTPS.

Security pins from [automatic security updates](profiles.md#automatic-security-updates)
take precedence over release tags. When a release reaches or passes a pinned
version of the same image, the upgrade removes that pin (`scripts/security-update.sh
release-pins`); rollback restores the previous pins. Pins without a tag are kept.


## Seguir los merges aprobados (NAS y servidor de apps)

`sudo scripts/upgrade.sh install --follow-merges` instala un seguidor de releases cada
cinco minutos para la Instancia. Añade `--apps-server` para el servidor de apps. Este
modo considera el merge la autorización para versiones major y minor y sustituye al
temporizador antiguo de releases compatibles: no actives ambos sobre el mismo checkout.
El ciclo de seguridad independiente puede seguir activo; ambos comparten bloqueo.

Solo se consumen releases con manifiesto de CI en `main`. Solo se paran y recrean los
servicios afectados en cada host. La transacción guarda datos antes de la actualización
y restaura también esos datos si falla la salud, a diferencia del rollback de código e
imágenes del comando de actualización antiguo. Consulta [Servidor de apps](apps-server.md)
y [ADR-0007](adr/0007-merged-release-deployment.md).
