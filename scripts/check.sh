#!/usr/bin/env bash
# Shared validation entry point for contributors, CI and release validation.
set -euo pipefail
REPO="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO"
MODE="${1:-fast}"
case "$MODE" in
  fast|ci|integration|release) ;;
  *) echo 'Usage: scripts/check.sh [fast|ci|integration|release] [part]' >&2; exit 1 ;;
esac
# `ci` can be split between machines; without a part, one runs everything. Each part lists
# its tests, grouped so that they take about as long. Avoid adding parts: GitHub
# now and then takes 15 s to start a machine, and each one more makes that likelier. Any
# test not listed is in `host`.
declare -A PART_TESTS=(
  [host]=""
  [setup]="setup"
  [init]="init template"
  [deploy]="merged-updates hooks tdarr-plugin transcode-policy syncplay"
  [images]="backup-image gluetun-control vpn-providers wire-fixture security-update"
)
PART="${2:-all}"
if [ "$PART" != all ] && { [ "$MODE" != ci ] || [ -z "${PART_TESTS[$PART]+set}" ]; }; then
  echo "Unknown part for $MODE: $PART. Parts of ci: ${!PART_TESTS[*]}" >&2
  exit 1
fi
part_of() {
  local part
  for part in "${!PART_TESTS[@]}"; do
    if [[ " ${PART_TESTS[$part]} " == *" $1 "* ]]; then echo "$part"; return; fi
  done
  echo host
}
if [ "$MODE" != fast ] && [ "$(uname -s)" != Linux ]; then
  echo 'Full checks require Linux/GNU utilities. See docs/agents/testing.md.' >&2
  exit 1
fi
if [ "$MODE" = integration ]; then
  exec bash tests/wire-integration.test.sh
fi

lint() {
  local -a scripts=(scripts/*.sh scripts/lib/*.sh tests/*.sh stacks/*/*.sh .githooks/pre-commit)
  if command -v shellcheck >/dev/null 2>&1; then
    shellcheck "${scripts[@]}"
  else
    docker run --rm -v "$REPO:/repo:ro" -w /repo koalaman/shellcheck:v0.10.0 "${scripts[@]}"
  fi
}
if [ "$MODE" = fast ]; then
  lint
  python3 scripts/env_contract.py check
  exit 0
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
python3 scripts/env_contract.py fixture > "$WORK/instance.env"
python3 scripts/env_contract.py fixture --scope worker > "$WORK/worker.env"
python3 scripts/env_contract.py fixture --scope apps-server > "$WORK/apps-server.env"
# Use Template fixtures even when this checkout also hosts a running Instance.
while IFS= read -r key; do unset "$key"; done < <(python3 -c \
  'import json; print("\n".join(json.load(open("env/catalog.json"))))')
unset COMPOSE_FILE COMPOSE_PROFILES COMPOSE_PROJECT_NAME COMPOSE_ENV_FILES COMPOSE_DISABLE_ENV_FILE
compose() { docker compose --project-directory "$REPO" --env-file "$WORK/instance.env" -f compose.yaml "$@"; }

# Every task runs at the same time as the others, up to TASK_JOBS. Each one's output is
# printed whole when it ends; the first failure's exit status is the one reported.
# Container tests mostly wait, so those parts start everything at once.
case "$PART" in
  deploy|images) DEFAULT_JOBS=$(($(nproc) * 3)) ;;
  *) DEFAULT_JOBS="$(nproc)" ;;
esac
TASK_JOBS="${TASK_JOBS:-$DEFAULT_JOBS}"
STATUS=0
RUNNING=0
task() {
  local name="$1"; shift
  if [ "$RUNNING" -ge "$TASK_JOBS" ]; then finish_one; fi
  (
    started=$SECONDS
    # Not `"$@" || code=$?`: Bash would ignore `set -e` inside the task.
    set +e
    (set -e; "$@") > "$WORK/$name.log" 2>&1
    code=$?
    {
      flock 9
      echo "== $name: exit $code, $((SECONDS - started)) s"
      cat "$WORK/$name.log"
    } 9> "$WORK/output.lock"
    exit "$code"
  ) &
  RUNNING=$((RUNNING + 1))
}
finish_one() {
  local code=0
  wait -n || code=$?
  RUNNING=$((RUNNING - 1))
  [ "$STATUS" != 0 ] || STATUS=$code
}
finish_all() {
  while [ "$RUNNING" -gt 0 ]; do finish_one; done
  [ "$STATUS" = 0 ] || exit "$STATUS"
}

compose_variants() {
  local profile
  compose config --quiet
  while IFS= read -r profile; do
    [ -z "$profile" ] || compose --profile "$profile" config --quiet
  done < <(compose config --profiles)
  compose --profile '*' config --quiet
  compose -f compose.gpu.yaml --profile '*' config --quiet
  compose -f compose.gpu.yaml -f compose.syncplay.yaml config --quiet
  docker compose --project-directory "$REPO/worker" --env-file "$WORK/worker.env" config --quiet
  python3 scripts/env_contract.py validate --scope worker --file "$WORK/worker.env"
  docker compose --project-directory "$REPO/apps-server" --env-file "$WORK/apps-server.env" config --quiet
  python3 scripts/env_contract.py validate --scope apps-server --file "$WORK/apps-server.env"
  SEERR_REMOTE_URL=http://192.0.2.1:5055 compose -f compose.seerr-remote.yaml config --quiet
}
# Like `compose build`, but without compressing layers that never leave this machine.
build_images() {
  compose --profile '*' build --print > "$WORK/bake.json"
  docker buildx bake -f "$WORK/bake.json" --set '*.output=type=image,compression=uncompressed'
}
run_test() {
  if [ "$1" = tests/init.test.sh ] && [ "$EUID" != 0 ]; then
    sudo bash "$1"
  else
    bash "$1"
  fi
}

case "$PART" in all|images) task build build_images ;; esac
if [ "$PART" = all ] || [ "$PART" = host ]; then
  task lint lint
  task env-contract-files python3 scripts/env_contract.py check
  task compose-variants compose_variants
fi
for test in tests/*.test.sh; do
  name="$(basename "$test" .test.sh)"
  [ "$name" != wire-integration ] || continue
  [ "$PART" = all ] || [ "$PART" = "$(part_of "$name")" ] || continue
  task "$name" run_test "$test"
done
finish_all
# A second full stack: on its own, and only when everything else passed.
if [ "$MODE" = release ] && [ -e tests/wire-integration.test.sh ]; then
  bash tests/wire-integration.test.sh
fi
