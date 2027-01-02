#!/usr/bin/env bash
# Shared validation entry point for contributors, CI and release validation.
set -euo pipefail
REPO="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO"
MODE="${1:-fast}"
case "$MODE" in
  fast|ci|integration|release) ;;
  *) echo 'Usage: scripts/check.sh [fast|ci|integration|release] [host|setup|containers|images]' >&2; exit 1 ;;
esac
# `ci` can be split between four machines; without a part, one runs everything.
PART="${2:-all}"
case "$MODE:$PART" in
  *:all|ci:host|ci:setup|ci:containers|ci:images) ;;
  *) echo "Unknown part for $MODE: $PART" >&2; exit 1 ;;
esac
# Any test not listed here belongs to `host`. These run the scripts hundreds of times (CPU).
SETUP_TESTS=" setup init "
# These start many small containers and mostly wait for them.
CONTAINER_TESTS=" security-update merged-updates hooks tdarr-plugin transcode-policy syncplay "
# These download or build large images, which stalls every other container on the machine.
IMAGE_TESTS=" backup-image wire-fixture vpn-providers gluetun-control "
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
if [ "$PART" = containers ] || [ "$PART" = images ]; then DEFAULT_JOBS=$(($(nproc) * 3)); else DEFAULT_JOBS="$(nproc)"; fi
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
  if [[ "$CONTAINER_TESTS" == *" $name "* ]]; then part=containers
  elif [[ "$IMAGE_TESTS" == *" $name "* ]]; then part=images
  elif [[ "$SETUP_TESTS" == *" $name "* ]]; then part=setup
  else part=host; fi
  [ "$PART" = all ] || [ "$PART" = "$part" ] || continue
  task "$name" run_test "$test"
done
finish_all
# A second full stack: on its own, and only when everything else passed.
if [ "$MODE" = release ] && [ -e tests/wire-integration.test.sh ]; then
  bash tests/wire-integration.test.sh
fi
