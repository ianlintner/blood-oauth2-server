#!/usr/bin/env bash
# Verifies the acquired inputs, then runs every check without external networking.
# Usage: TRIAL_INPUTS=/absolute/dir bash ci/check.sh [verify-tools|verify]
set -euo pipefail
export LC_ALL=C
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE TAR_OPTIONS

# Changing package.lock requires a reviewed change of this digest.
readonly LOCK_SHA256=644e6e597701c663a344aedffa6b193726a74d4217bd1ebd767ee48e0d4c3fbb

repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
die() { printf 'check: %s\n' "$1" >&2; exit 1; }
pin() { jq -er "$1" "$repo/ci/inputs.json"; }
expect() { [[ -n $2 && $2 == "$3" ]] || die "$1 drift"; }
digest() { sha256sum | cut -d' ' -f1; }
file_digest() { digest <"$1"; }

tree_digest() { # parent directory, then tar arguments that name the tree
  local parent=$1
  shift
  tar -C "$parent" --sort=name --mtime=@0 --owner=0 --group=0 --numeric-owner \
    --mode=go=rX,u=rwX -cf - "$@" | digest
}

contract_git() {
  GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git --no-optional-locks \
    -c core.fsmonitor=false -c core.hooksPath=/dev/null -C "$root/contract" "$@"
}

verify_contract() {
  [[ -d $root/contract/.git && ! -L $root/contract ]] || die 'contract is not a git checkout'
  expect 'contract revision' "$(contract_git rev-parse HEAD)" "$(pin .contract.revision)"
  expect 'contract tree' "$(contract_git rev-parse 'HEAD^{tree}')" "$(pin .contract.tree)"
  contract_git diff-index --cached --quiet HEAD -- || die 'contract has staged changes'
  contract_git diff --quiet HEAD -- || die 'contract has modified files'
  expect 'contract file count' "$(contract_git ls-files | wc -l)" "$(pin .contract.trackedFiles)"
  expect 'contract bytes' \
    "$(cd "$root/contract" && contract_git ls-files -z | xargs -0 sha256sum | digest)" \
    "$(pin .contract.sha256Manifest)"

  local present tracked
  present=$(cd "$root/contract" \
    && find . \( -path ./.git -o -path ./runner/node_modules \) -prune \
      -o ! -type d -printf '%P\n' | sort)
  tracked=$(contract_git -c core.quotePath=false ls-files | sort)
  expect 'contract extra files' "$present" "$tracked"

  expect 'seed' "$(file_digest "$root/contract/examples/seed.yaml")" "$(pin .contract.seed)"
  expect 'runner lock' "$(file_digest "$root/contract/runner/pnpm-lock.yaml")" \
    "$(pin .contract.runnerLock)"
}

verify_image() {
  local image id have platform
  image=$(pin .common.image)
  id=$(pin .common.imageId)
  have=$(docker image inspect --format '{{.Id}}' "$image") || die 'pinned image is absent'
  # The classic image store reports the config digest, the containerd store the
  # reference digest. Both identify the pinned content.
  [[ $have == "$id" || $have == "${image##*@}" ]] || die 'image identity drift'
  platform=$(docker image inspect --format '{{.Os}}/{{.Architecture}}' "$image")
  expect 'image platform' "$platform" "$(pin .common.platform)"
}

verify_tools() {
  expect 'input listing' \
    "$(find "$root" -mindepth 1 -maxdepth 1 -printf '%f\n' | sort | tr '\n' ' ')" \
    'blood contract inputs.json node package-store pnpm '
  expect 'pin map' "$(file_digest "$root/inputs.json")" "$(file_digest "$repo/ci/inputs.json")"
  expect 'package.lock' "$(file_digest "$repo/package.lock")" "$LOCK_SHA256"
  [[ -d $root/package-store && -z $(ls -A -- "$root/package-store") ]] \
    || die 'package store drift'
  expect 'selection' "$(file_digest "$repo/docs/pkce-subset.json")" "$(pin .contract.selection)"
  verify_contract
  expect 'node' "$(tree_digest "$root" node)" "$(pin .common.node.extracted)"
  expect 'pnpm' "$(tree_digest "$root" pnpm)" "$(pin .common.pnpm.extracted)"
  expect 'Blood distribution' "$(tree_digest "$root" blood)" "$(pin .language.extracted)"
  expect 'standard store' "$(tree_digest "$root/blood" std-store)" "$(pin .language.std)"
  verify_image
}

verify_dependencies() {
  expect 'runner dependencies' \
    "$(tree_digest "$root/contract/runner" --anchored \
      --exclude=node_modules/.modules.yaml \
      --exclude=node_modules/.pnpm-workspace-state-v1.json node_modules)" \
    "$(pin .contract.runnerDependencies)"
}

mode=${1:-run}
(($# <= 1)) || die 'too many arguments'
case $mode in
  run | verify | verify-tools) ;;
  *) die 'unknown mode' ;;
esac

[[ $(id -u) != 0 ]] || die 'run as a non-root user'
[[ ${TRIAL_INPUTS:-} == /* ]] || die 'TRIAL_INPUTS must be an absolute path'
root=$(realpath -e -- "$TRIAL_INPUTS") || die 'TRIAL_INPUTS does not exist'
[[ $root =~ ^/[A-Za-z0-9._/-]+$ ]] || die 'TRIAL_INPUTS has unsupported characters'
[[ $root != "$repo" && $root != "$repo"/* ]] || die 'TRIAL_INPUTS is inside the checkout'

verify_tools
if [[ $mode == verify-tools ]]; then exit 0; fi
verify_dependencies
if [[ $mode == verify ]]; then exit 0; fi

stage=$(mktemp -d)
run=check-${stage##*.}
cleanup() {
  docker ps -aq --filter "label=bootstrap.run=$run" | xargs -r docker rm -f >/dev/null 2>&1 || true
  rm -rf -- "$stage" || true
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# An empty client configuration keeps host proxy settings out of containers.
mkdir "$stage/docker" "$stage/src" "$stage/src/ci" "$stage/src/docs" "$stage/src/test" \
  "$stage/fixture"
export DOCKER_CONFIG=$stage/docker

sources=(
  package.blood package.lock main.blood main_tests.blood
  ci/inputs.json ci/isolated.sh docs/pkce-subset.json
  test/schema.mjs test/report.mjs test/report.test.mjs test/runner-control.mjs
)
for file in "${sources[@]}"; do
  cp -- "$repo/$file" "$stage/src/$file"
done
cp -- "$repo/test/runner-control.mjs" "$stage/fixture/runner-control.mjs"
chmod -R a+rX,go-w "$stage/src" "$stage/fixture"

image=$(pin .common.image)
memory=$(pin .common.memory)
hardened=(
  --pull never --platform linux/amd64 --label "bootstrap.run=$run"
  --read-only --cap-drop ALL --security-opt no-new-privileges
  --cpus "$(pin .common.cpu)" --memory "$memory" --memory-swap "$memory"
  --pids-limit "$(pin .common.pids)"
  --tmpfs "/scratch:rw,exec,nosuid,nodev,mode=1777,size=$(pin .common.scratch)"
  --tmpfs "/tmp:rw,nosuid,nodev,mode=1777,size=$(pin .common.tmp)"
)
source_mount=(--mount "type=bind,src=$stage/src,dst=/src,readonly")
native_mounts=(
  "${source_mount[@]}"
  --mount "type=bind,src=$root/blood,dst=/blood,readonly"
)
evaluator_mounts=(
  "${source_mount[@]}"
  --mount "type=bind,src=$root/contract,dst=/contract,readonly"
  --mount "type=bind,src=$root/node,dst=/node,readonly"
  --mount "type=bind,src=$root/pnpm,dst=/pnpm,readonly"
)
fixture_mounts=(
  --mount "type=bind,src=$stage/fixture,dst=/fixture,readonly"
  --mount "type=bind,src=$root/node/bin/node,dst=/node/bin/node,readonly"
)

job() { # name uid seconds, then docker arguments, image and command
  local name=$1 uid=$2 seconds=$3
  shift 3
  timeout --kill-after=10 "$seconds" docker run --rm --name "$run-$name" \
    --network "container:$run-holder" --user "$uid:$uid" "${hardened[@]}" "$@"
}

evaluator() { # name seconds role [arguments]
  local name=$1 seconds=$2
  shift 2
  job "$name" 10004 "$seconds" "${evaluator_mounts[@]}" \
    --entrypoint bash "$image" /src/ci/isolated.sh "$@"
}

start_fixture() { # match or mismatch
  timeout --kill-after=10 60 docker run --detach --name "$run-fixture" \
    --network "container:$run-holder" --user 10003:10003 "${hardened[@]}" \
    "${fixture_mounts[@]}" --entrypoint /node/bin/node "$image" \
    /fixture/runner-control.mjs serve "$1" >/dev/null
}

stop_fixture() { timeout --kill-after=10 60 docker rm --force "$run-fixture" >/dev/null; }

timeout --kill-after=10 60 docker run --detach --name "$run-holder" --network none \
  --user 10001:10001 "${hardened[@]}" --entrypoint sleep "$image" 1800 >/dev/null

start_fixture match
evaluator isolation 60 isolation
stop_fixture

job native 10002 600 "${native_mounts[@]}" \
  --entrypoint bash "$image" /src/ci/isolated.sh native \
  "$(pin .common.clang)" "$(pin .common.lld)" "$(pin .common.glibc)" \
  "$(pin .language.version)"

evaluator node 300 node "$(pin .common.node.version)" "$(pin .common.pnpm.version)"

for control in match mismatch; do
  start_fixture "$control"
  evaluator "control-$control" 120 control "$control"
  stop_fixture
done

for file in "${sources[@]}"; do
  expect "checkout file $file" "$(file_digest "$repo/$file")" "$(file_digest "$stage/src/$file")"
done
expect 'package.lock' "$(file_digest "$repo/package.lock")" "$LOCK_SHA256"
printf 'check: pass\n'
