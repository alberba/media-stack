#!/usr/bin/env bash
# Validates the host and .env, then prepares an Instance: app data folders,
# the /data layout and the shared Docker network. Safe to run again at any time.
#
# Usage: scripts/init.sh
set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
. "$REPO/scripts/env_contract.sh"
ENV_FILE="${ENV_FILE:-$REPO/.env}"
TUN_DEVICE="${TUN_DEVICE:-/dev/net/tun}"
MIN_COMPOSE="2.20.0"
ENV_VALUES_TEMP=""
trap 'rm -f "${ENV_VALUES_TEMP:-}"' EXIT

# shellcheck source=scripts/lib/profiles.sh
. "$REPO/scripts/lib/profiles.sh"

DEFAULT_NETWORK="media-network"

# Folders under APPDATA_ROOT owned by PUID:PGID.
APPDATA_DIRS=(gluetun qbittorrent prowlarr radarr sonarr bazarr jellyfin/config jellyfin/cache jellyfin/ui wire)
# Seerr runs as the image's fixed `node` user.
SEERR_OWNER="1000:1000"
TOPOLOGY="$REPO/stacks/wire/wire/topology.py"
DATA_LAYOUT=""

errors=()
declare -A EFFECTIVE_ENV=()
add_error() { errors+=("$1"); }

# Compose resolves .env quoting, interpolation and shell overrides for every setting.
load_env() { env_contract_load EFFECTIVE_ENV "$ENV_FILE"; }

env_get() { printf '%s' "${EFFECTIVE_ENV[$1]:-}"; }

# True when Profile $1 is listed in the .env's COMPOSE_PROFILES.
profile_enabled() { profile_on "$1" "$(env_get COMPOSE_PROFILES)"; }

# True when version $1 >= version $2 (both "X.Y.Z", optional leading "v").
version_ge() {
  local IFS=.
  local -a a b
  read -r -a a <<< "${1#v}"
  read -r -a b <<< "${2#v}"
  local i
  for i in 0 1 2; do
    local x="${a[i]:-0}" y="${b[i]:-0}"
    x="${x%%[!0-9]*}" y="${y%%[!0-9]*}"
    (( 10#${x:-0} > 10#${y:-0} )) && return 0
    (( 10#${x:-0} < 10#${y:-0} )) && return 1
  done
  return 0
}

check_compose() {
  local version
  if ! version="$(docker compose version --short 2>/dev/null)"; then
    add_error "Docker Compose v2 not found. Install Docker Engine with the compose plugin."
    return
  fi
  version_ge "$version" "$MIN_COMPOSE" \
    || add_error "Docker Compose $version is too old: $MIN_COMPOSE or newer is needed (for 'include')."
}

check_topology() {
  if ! command -v python3 >/dev/null; then
    add_error "Python 3 not found. Install python3 on the host for preparation and verification."
  elif ! DATA_LAYOUT="$(python3 -B "$TOPOLOGY" layout --profiles "$(env_get COMPOSE_PROFILES)" 2>&1)"; then
    add_error "$DATA_LAYOUT"
  fi
}

check_tun() {
  [ -e "$TUN_DEVICE" ] \
    || add_error "$TUN_DEVICE not found: the VPN gateway needs it. Load the module with 'modprobe tun'."
}

# One setting a Profile requires. Most only need a value; two have rules of their own.
check_profile_setting() {
  local profile="$1" setting="$2"
  case "$setting" in
    HOMARR_SECRET_KEY)
      [[ "$(env_get HOMARR_SECRET_KEY)" =~ ^[0-9a-fA-F]{64}$ ]] \
        || add_error "HOMARR_SECRET_KEY must be 64 hex characters (needed by the $profile Profile): generate it with 'openssl rand -hex 32'."
      ;;
    TAILSCALE_AUTHKEY)
      # A node that already has its state keeps its identity and needs no new login.
      [ -n "$(env_get TAILSCALE_AUTHKEY)" ] || [ -s "$(env_get APPDATA_ROOT)/tailscale/tailscaled.state" ] \
        || add_error "TAILSCALE_AUTHKEY is empty and $(env_get APPDATA_ROOT)/tailscale has no node state (needed by the $profile Profile)."
      ;;
    *)
      [ -n "$(env_get "$setting")" ] || add_error "$setting is empty (needed by the $profile Profile)."
      ;;
  esac
}

# Names one per line, as "a, b, c".
join_names() { paste -sd, | sed 's/,/, /g'; }

# The Profiles in COMPOSE_PROFILES must exist, and each one gets what it requires. A
# name that is not a Profile is reported along with the other errors, not instead of them.
check_profiles() {
  local unknown profile setting
  unknown="$(profiles_unknown "$(env_get COMPOSE_PROFILES)" | join_names)"
  if [ -n "$unknown" ]; then
    add_error "COMPOSE_PROFILES lists '$unknown', which is not a Profile. Valid ones: $(profiles_all | join_names)."
  fi
  for profile in $(profiles_all); do
    profile_enabled "$profile" || continue
    for setting in $(profile_requires "$profile"); do check_profile_setting "$profile" "$setting"; done
  done
  if profile_enabled backup; then
    local source; source="$(env_get BACKUP_SOURCE)"
    [ -z "$source" ] || [ -d "$source" ] || add_error "BACKUP_SOURCE $source does not exist: the backup would be empty."
  fi
  if profile_enabled remote; then
    local route
    for route in $(env_get TAILSCALE_ROUTES | tr ',' ' '); do
      [[ "$route" =~ ^[0-9a-fA-F:.]+/[0-9]{1,3}$ ]] \
        || add_error "TAILSCALE_ROUTES: '$route' is not a subnet like 192.168.1.0/24."
    done
  fi
}

run_as_root() {
  if [ "$(id -u)" = 0 ]; then "$@"; else sudo "$@"; fi
}

# Creates a folder a service writes to and gives it to its owner. Parent folders
# (APPDATA_ROOT, DATA_ROOT...) are created if missing but their owner is left alone.
make_owned_dir() {
  local dir="$1" owner="$2"
  run_as_root mkdir -p "$dir"
  run_as_root chown "$owner" "$dir"
}

prepare_folders() {
  local owner root dir kind manager category_dir app_root
  owner="$(env_get PUID):$(env_get PGID)"
  root="$(env_get APPDATA_ROOT)"
  app_root="$root"
  for dir in "${APPDATA_DIRS[@]}"; do make_owned_dir "$root/$dir" "$owner"; done
  make_owned_dir "$root/seerr" "$SEERR_OWNER"
  local profile
  for profile in $(profiles_all); do
    profile_enabled "$profile" || continue
    while read -r kind dir; do
      case "$kind" in
        app) make_owned_dir "$root/$dir" "$owner" ;;
        root) make_owned_dir "$root/$dir" "0:0" ;;
        private) make_owned_dir "$root/$dir" "0:0"; run_as_root chmod 700 "$root/$dir" ;;
      esac
    done < <(profile_dirs "$profile")
  done

  root="$(env_get DATA_ROOT)"
  while IFS=$'\t' read -r manager dir category_dir; do
    [ -n "$manager" ] || continue
    # An existing manager may use custom library roots and download categories;
    # leave its Template default folders absent instead of recreating them.
    [ ! -f "$app_root/$manager/config.xml" ] || continue
    make_owned_dir "$root/$dir" "$owner"
    make_owned_dir "$root/$category_dir" "$owner"
  done <<< "$DATA_LAYOUT"
  echo "App data ready in $(env_get APPDATA_ROOT), library layout ready in $root."
}

prepare_network() {
  local network
  network="$(env_get MEDIA_NETWORK)"
  network="${network:-$DEFAULT_NETWORK}"
  if docker network inspect "$network" >/dev/null 2>&1; then
    echo "Network $network already exists."
  else
    docker network create "$network" >/dev/null
    echo "Network $network created."
  fi
}

# Persist only this generated secret; leave existing Instance settings untouched.
prepare_control_key() {
  local key
  [ -z "$(env_get GLUETUN_CONTROL_API_KEY)" ] || return 0
  if [ "${GLUETUN_CONTROL_API_KEY+x}" = x ]; then
    echo "error: GLUETUN_CONTROL_API_KEY has an empty shell override: unset it and run scripts/init.sh again." >&2
    return 1
  fi
  if ! key="$(openssl rand -hex 32 2>/dev/null)" || ! [[ "$key" =~ ^[0-9a-f]{64}$ ]]; then
    echo "error: cannot generate GLUETUN_CONTROL_API_KEY. Install openssl or set it in $ENV_FILE with 'openssl rand -hex 32'." >&2
    return 1
  fi
  chmod 600 "$ENV_FILE"
  if ! printf '%s' "$key" | python3 "$REPO/scripts/env_contract.py" set --file "$ENV_FILE" --name GLUETUN_CONTROL_API_KEY; then
    echo "error: cannot save GLUETUN_CONTROL_API_KEY in $ENV_FILE." >&2
    return 1
  fi
  # Reload to respect Compose interpolation and shell overrides after writing.
  load_env || return 1
  if [ -z "$(env_get GLUETUN_CONTROL_API_KEY)" ]; then
    echo "error: GLUETUN_CONTROL_API_KEY is still empty: remove the empty shell override and run scripts/init.sh again." >&2
    return 1
  fi
  echo "Generated GLUETUN_CONTROL_API_KEY in $ENV_FILE."
}

main() {
  if [ ! -f "$ENV_FILE" ]; then
    echo "No $ENV_FILE found. Copy .env.example to .env and fill it in first." >&2
    exit 1
  fi
  load_env || exit 1
  check_compose
  check_tun
  check_profiles
  if ! python3 "$REPO/scripts/env_contract.py" validate --file "$ENV_FILE"; then
    add_error "Invalid Instance settings."
  fi
  check_topology
  if [ "${#errors[@]}" -gt 0 ]; then
    printf 'error: %s\n' "${errors[@]}" >&2
    exit 1
  fi
  prepare_control_key
  prepare_folders
  prepare_network
  echo "Done. Start the Instance with: docker compose up -d"
  if [ "$ENV_FILE" != "$REPO/.env" ]; then
    echo "For this .env: docker compose --env-file '$ENV_FILE' up -d"
  fi
}

main "$@"
