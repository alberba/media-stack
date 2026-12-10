# Profiles

A Profile is an optional group of services on top of the Core. Turn Profiles on by
listing them in `COMPOSE_PROFILES` in `.env`, fill in the variables of their section of
`.env`, then:

```sh
scripts/init.sh         # checks what the Profiles need, creates their App data folders
docker compose up -d
```

A name in `COMPOSE_PROFILES` that is not a Profile makes `scripts/init.sh` stop and list the
valid ones, so a typo no longer leaves a service silently off.

Turning a Profile off again (removing it from `COMPOSE_PROFILES`) leaves its App data in
place. Stop its containers with `docker compose --profile <name> down <service>...` or
`docker compose up -d --remove-orphans`.

| Profile | Services | Ports | Guide |
| --- | --- | --- | --- |
| `backup` | backup | — | [backup.md](backup.en.md) |
| `vo` | radarr-vo, sonarr-vo (behind the VPN) | 7879, 8990 | [below](#vo) |
| `jackett` | jackett (behind the VPN) | 9117 | [below](#jackett) |
| `seeding` | qui, cleanuparr | 7476, 11011 | [below](#seeding) |
| `cleanup` | maintainerr | 6246 | [below](#cleanup) |
| `dashboard` | homarr | 7575 | [below](#dashboard) |
| `monitoring` | beszel, beszel-agent, wud | 8090, 3000 | [below](#monitoring) |
| `proxy` | npm (Nginx Proxy Manager) | 80, 443, 81 | [below](#proxy) |
| `remote` | tailscale | — | [below](#remote) |
| `extras` | issue-automator, mousehole (behind the VPN), tor, filebrowser, subtitle-prewarm | 5056, 5010, 8085 | [below](#extras) |
| `transcode` | tdarr (server only) | 8265, 8266 | [transcode.md](transcode.md) |

Services behind the VPN share gluetun's network: gluetun publishes their ports, other
containers reach them by name (`http://radarr-vo:7879`), and they reach each other, and
Prowlarr, at `http://localhost:<port>`.

## vo

A second Radarr and Sonarr for an original-version library, next to the Core ones. They
use the same `DATA_ROOT`, so imports are still hardlinks.

The Wiring connects them like the Core ones ([wiring](wiring.en.md)): root folders
`/data/media/movies-vo` and `/data/media/tv-vo`, qBittorrent categories `movies-vo` and
`tv-vo` (so each manager only imports its own downloads), Prowlarr apps at
`http://localhost:7879` and `http://localhost:8990`, the same Jellyfin libraries, and a
second, non-default Radarr and Sonarr server in Seerr. Their quality profile prefers the
original language. Bazarr only talks to one Radarr and one Sonarr, so it keeps the Core ones.

## jackett

Jackett is only a Torznab bridge for indexers Prowlarr has no definition for; Prowlarr
stays the one place Radarr and Sonarr get indexers from.

1. Open Jackett at `http://<host>:9117`, set an admin password, and set FlareSolverr to
   `http://localhost:8191` (Jackett shares the VPN's network with it).
2. Add the indexer in Jackett and copy its **Torznab feed** URL and Jackett's API key.
3. In Prowlarr, add an indexer of type **Generic Torznab** with that URL, replacing the
   host with `localhost:9117`, and the API key.

The indexers, their logins and cookies live in `APPDATA_ROOT/jackett` (covered by the
`backup` Profile), never in this repo.

## seeding

- **qui** (`http://<host>:7476`): a faster web UI for qBittorrent. Add qBittorrent at
  `http://qbittorrent:8080`.
- **cleanuparr** (`http://<host>:11011`): removes stalled, slow or unwanted downloads
  and can clean up torrents whose files no longer have a hardlink in the library. Add
  qBittorrent at `http://qbittorrent:8080` and Radarr/Sonarr at `http://radarr:7878` and
  `http://sonarr:8989`. It sees downloads at `/data/torrents`, the same path as
  qBittorrent.

Las políticas de seeding para públicos y privados y los ejemplos de qui están en
[las reglas de compresión y protección de torrents](transcode-rules.md), en español.

## cleanup

Maintainerr (`http://<host>:6246`) deletes library items by rules you write (e.g. watched
by everyone and older than a year). Connect Jellyfin (`http://jellyfin:8096`), Seerr
(`http://seerr:5055`), Radarr and Sonarr by name.

## dashboard

- **Homarr** (`http://<host>:7575`): a start page. Set `HOMARR_SECRET_KEY` first
  (`openssl rand -hex 32`) and keep it in your password manager: Homarr encrypts its
  integrations with it.
  To add the **VPN** widget, create a **Gluetun** integration with URL
  `http://gluetun:8000` and the API key from `GLUETUN_CONTROL_API_KEY` in `.env`
  (`scripts/init.sh` generates it when empty). Test the integration, then select it
  in the VPN widget to show the VPN status, public IP, country and provider.

On an existing Instance, run `scripts/init.sh` to create the control server key,
then `docker compose up -d` to apply it. This recreates gluetun and the services
sharing its network, briefly interrupting downloads and indexer access. All control
server routes require the key; persisted roles in `/gluetun/auth/config.toml` are
ignored so they cannot leave routes open. Port 8000 stays internal to the media network.

Homarr, Beszel and What's Up Docker mount it read-only. Note that `:ro` only protects
the socket file: whoever can reach the socket can still call the whole Docker API. Keep
these UIs off the internet (see [proxy](#proxy)).

## monitoring

- **Beszel** (`http://<host>:8090`): host and container metrics, with alerts.
  1. Start the Profile, open Beszel and create the admin account.
  2. **Add system**: any name, and `/beszel_socket/beszel.sock` as host. Copy the public
     key and the token it shows into `BESZEL_AGENT_KEY` and `BESZEL_AGENT_TOKEN`.
  3. `docker compose up -d beszel-agent`. The agent keeps restarting until then.
- **What's Up Docker** (`http://<host>:3000`): lists containers with a newer image in
  its interface. It has no notification trigger: what needs the Operator appears in the
  hub (Maintenance and Deployments), not here.
  Log in with `WUD_ADMIN_USER` and `WUD_ADMIN_PASSWORD`; it checks at
  `WUD_CRON`. The Template's own images are bumped by Renovate; this one shows what your
  Instance actually runs.
- **Trivy security monitor** (`security-monitor`): reads available image updates from
  WUD using `WUD_ADMIN_USER`/`WUD_ADMIN_PASSWORD` on `SECURITY_SCAN_CRON` (default
  06:00 in `TZ`). Compares each running image with its published candidate, using
  the same vulnerability database and the host's architecture. Candidates are
  scanned directly from the registry without installing them in Docker.
  Counts a correction only when a candidate corrects HIGH/CRITICAL CVEs found
  in the running image. CVEs repeated across packages are counted once per image.
  Existing vulnerabilities alone, a package fix without an image update, and
  candidates still affected by the CVE do not count. A correction requires all
  affected packages to remain inventoried with changed versions and the CVE to be
  absent at every severity; missing metadata or EOL coverage is not proof of a fix.
  This conservative check can miss fixes that remove a dependency entirely.
  Auto-updates are off by default. The same correction is not counted again while that
  image is running, even if later tags also fix it; failed comparisons never count as a
  correction. It sends no notice of its own: the result is in the comparison files and
  `last-status.json`. Cache, full reports, comparisons, the history of counted
  corrections and `last-status.json` live under `APPDATA_ROOT/security-monitor`.
  Detection depends on image package metadata and does not cover all app advisories.
  The service is limited to 768 MB RAM and one CPU;
  temporary scan files use its disk-backed App data folder.
  Run now with `docker compose exec security-monitor python3 /app/main.py run`.

  Its healthcheck requires a running scheduler and a successful scan completed
  within the last 48 hours. A fresh Instance stays unhealthy until its first scan;
  run the scan manually to verify it immediately.
  For optional host-side automatic security updates, see below.

### Automatic security updates

On a systemd Linux host, opt in with `sudo scripts/security-update.sh install`.
This enables `SECURITY_AUTO_UPDATE=on` in the Instance `.env`, installs a daily timer
at the hour/minute in `SECURITY_SCAN_CRON` and `TZ`, and runs recovery at boot.
Automatic mode requires a daily cron such as `0 6 * * *`. The host runs the whole
scan/update cycle; the scanner container's internal cron is idle in this mode.

Only verified security corrections within the same major version are eligible.
Prereleases, unclassified versions, candidates introducing/escalating HIGH/CRITICAL
CVEs, locally built images, apps without a working healthcheck, network namespace
owners with dependent containers, shared App data writers and configuration drift
remain manual. Candidates are installed by the exact registry digest Trivy scanned;
the downloaded image ID must match the report.

Each eligible app is stopped and its writable App data directories are archived
before Compose recreates it. Backup's run lock prevents simultaneous backup runs.
The new image must stay healthy for 30 seconds within a five-minute startup window;
WUD's API is also checked. Failure restores the previous image and App data.
An interrupted deployment leaves a recovery journal; recovery runs before another
update, and systemd retries failed runs. A failed rollback blocks further updates.
Failed App data and the original archives are retained under `security-monitor/transactions`.
This recovery covers App data, not changes to media files or external systems.

Installed image pins live in `APPDATA_ROOT/security-monitor/images.compose.json`,
appended to `.env`'s `COMPOSE_FILE`, so subsequent `docker compose up` keeps them.
Each pin the updater writes records why under `x-security-pin`: the version it replaced,
the target, the fixed CVEs and when. Compose ignores the field; the hub shows it.
Pins override bundled Template image versions: review them when upgrading the
Template or applying a major manually. Update, rollback and manual review outcomes go
to the updater's journal (`journalctl -u media-stack-security-updates`); a failed
deployment or a held release appears in the hub. A failed image is not retried
automatically for the same service/image ID; inspect `attempted-updates.json` before
clearing its record for a deliberate retry.

Run a cycle with `sudo scripts/security-update.sh run`; inspect it with
`systemctl status media-stack-security-updates.service` and
`systemctl list-timers media-stack-security-updates.timer`. To return to notifications
only, use `sudo scripts/security-update.sh disable`; the installed image pins remain.

## proxy

Nginx Proxy Manager is the Instance's HTTPS entry point from the internet. Publish
Jellyfin and Seerr: they are made for Viewers, have their own logins and are built to
face the internet. The Operator apps are safer on the LAN or behind the `remote` Profile;
if you publish Radarr, Sonarr, Bazarr or Homarr, follow the
[security checklist](security.en.md#publishing-operator-apps-radarr-sonarr-bazarr-homarr).

1. Forward ports 80 and 443 (never 81) from your router to the Instance, and point two
   DNS names at your public IP, e.g. `watch.example.com` and `request.example.com`.
2. Open the admin UI at `http://<host>:81` and change the default login.
3. Add two proxy hosts, each with a Let's Encrypt certificate and **Force SSL**:
   - `watch.example.com` → `http` `jellyfin` `8096`, with **Websockets support** on.
     In its **Advanced** tab, add `proxy_buffering off;` and `proxy_request_buffering off;`.
     Otherwise NPM writes each video response to disk first, and playback through the
     domain stalls well below the file's bitrate.
   - `request.example.com` → `http` `seerr` `5055`.
4. In Jellyfin, Dashboard > Networking: add the proxy as a known proxy (`npm`), so it
   sees Viewers' real IPs.

## remote

Tailscale lets you reach the Instance from your own devices without opening ports. With
`TAILSCALE_ROUTES` it is also a subnet router for the rest of your LAN.

1. Create an auth key at https://login.tailscale.com/admin/settings/keys and set
   `TAILSCALE_AUTHKEY`. Set `TAILSCALE_HOSTNAME` to the name you want in the tailnet.
2. Optional: set `TAILSCALE_ROUTES` to your LAN subnet (check it with `ip route`; e.g.
   `192.168.1.0/24`), turn on forwarding on the host
   (`echo 'net.ipv4.ip_forward = 1' | sudo tee /etc/sysctl.d/99-tailscale.conf && sudo sysctl --system`)
   and approve the route in the admin console.

The node's state (its identity and login) lives in `APPDATA_ROOT/tailscale`, so it
survives restarts and reinstalls, and a restored backup brings back the same node.

**Moving an existing node here** (keeps its name and tailnet IP):

```sh
docker stop <old-tailscale-container>      # the same node must never run twice
sudo mkdir -p "$APPDATA_ROOT/tailscale"
sudo cp -a <old-state-folder>/. "$APPDATA_ROOT/tailscale/"   # holds tailscaled.state
```

Keep the old `TAILSCALE_HOSTNAME`. With the state in place, `scripts/init.sh` does not
ask for an auth key. If `TAILSCALE_ROUTES` differs from what the old node advertised
(check that it is the subnet your LAN really uses), approve the new route in the admin
console and remove the old one.

## extras

Small services the author's Instance uses, turned on together.

- **issue-automator** (port 5056): when a Viewer reports an issue in Seerr, it
  blocklists the release in Radarr/Sonarr and searches for another (video and audio
  issues), asks Bazarr for subtitles (subtitle issues) and comments on the issue. It
  sends no messages of its own: it publishes the opening of the issue, and its
  resolution, to the hub's notification ingest, and the hub decides who is told and
  edits the message instead of duplicating it. Its Seerr comments are in Spanish.
  1. It uses `SEERR_API_KEY`, `RADARR_API_KEY`, `SONARR_API_KEY` and `BAZARR_API_KEY`,
     which `scripts/setup.sh` generates for a new Instance. On an Instance set up before
     the Wiring, copy them from each app's Settings > General. Optionally set
     `NOTIFY_INGEST_URL`, `NOTIFY_INGEST_SECRET` and `NOTIFY_INGEST_HOST_ID` (all three
     or none; the secret is the one the hub verifies). Without them the issue is still
     handled but the hub is not told.
  2. With the `vo` Profile, it also uses `RADARR_VO_API_KEY`/`SONARR_VO_API_KEY`; set
     `SEERR_RADARR_VO_SERVER_ID`/`SEERR_SONARR_VO_SERVER_ID` to the id Seerr gives the VO
     servers (the first server in Seerr > Settings > Services is 0, the next 1: with the
     Wiring, 1 for both).
  3. In Seerr > Settings > Notifications > Webhook: URL
     `http://issue-automator:5056/webhook`, notification types **Issue Reported** and
     **Issue Resolved** (the second one lets the hub close the incident), and the
     default JSON payload. Other types are ignored.

  It checks its settings when it starts and stops with a message naming what is missing.
  The backup's last-resort notice (docs/backup.md) and the hub's notices leave by their
  own paths.

  Every opening and closing is first saved in `<APPDATA_ROOT>/issue-automator` (mounted
  at `/outbox`, one small file per event) and delivered from there, so Seerr is answered
  at once and nothing depends on the hub being up. It retries with growing waits (15
  seconds, doubling, up to 15 minutes) until the hub confirms the event, and a hub outage
  or a restart does not lose it. It gives up on an event older than 14 days, or beyond
  the newest 200 pending. `curl http://localhost:5056/health` shows `pending`, the number
  of events still waiting. `scripts/init.sh` creates the folder with the `extras`
  Profile; if the service cannot write to it, it does not start and says which folder.
- **mousehole** (`http://<host>:5010`): keeps MyAnonamouse's record of your seedbox IP
  up to date. It runs behind the VPN, so the IP it reports is the VPN's. Set
  `MOUSEHOLE_AUTH_PASSWORD`, and `MOUSEHOLE_ALLOWED_HOSTS` to the address you open it at
  (e.g. `192.168.1.10:5010` or your Tailscale IP with the port).
- **tor**: a SOCKS5 proxy through Tor, for indexers only reachable that way. In
  Prowlarr > Settings > Indexers, add a **Socks5** proxy at host `tor`, port `9150`,
  with a tag, and put that tag on those indexers only.
- **File Browser** (`http://<host>:8085`): a web file manager for all of `DATA_ROOT`. On
  first start it prints the admin password in its log (`docker logs filebrowser`). Files
  it creates belong to `PUID:PGID`, like the rest of the library.
- **subtitle-prewarm**: turning on an embedded subtitle makes Jellyfin read the whole
  file once to extract every subtitle track, and playback stalls meanwhile (about 40 s
  for a 9 GB episode). Every night, within `SUBTITLE_PREWARM_WINDOW` (local time,
  `03:00-07:00` by default), it asks Jellyfin for one embedded text subtitle of each
  movie and episode, newest first, so that wait happens with nobody watching.
  1. Create an API key in Jellyfin > Dashboard > API Keys and set it as
     `JELLYFIN_API_KEY`. Without it the service stays idle.
  2. It never writes to the media: Jellyfin keeps the extracted files in its App data,
     so hardlinks and seeding are untouched, and the subtitle list does not change.
     Jellyfin checks that cache itself, so a replaced file is extracted again.
  3. It waits while anyone is playing something, and stops starting new files when the
     window closes; the next night carries on. The first night of a large library can
     take several nights, as each file is read in full once.
  4. `docker logs subtitle-prewarm` shows each file it extracted and any failure.
