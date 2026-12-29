#!/usr/bin/env bash
# The only networked phase. Fetches the pinned public inputs into a new private
# directory. Usage: TRIAL_INPUTS=/absolute/new/dir bash ci/acquire.sh
# "bash ci/acquire.sh selftest" runs only the offline credential regression.
set -euo pipefail
export LC_ALL=C
umask 022
unset TAR_OPTIONS

repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
die() { printf 'acquire: %s\n' "$1" >&2; exit 1; }
pin() { jq -er "$1" "$repo/ci/inputs.json"; }

# Client state for an anonymous pull. The listed registry has no credential, and
# listing it stops the Docker CLI from choosing a native credential store.
pull_state() { # directory
  mkdir -p "$1/home" "$1/docker" "$1/bin"
  printf '{"auths":{"https://index.docker.io/v1/":{}}}\n' >"$1/docker/config.json"
}

# The CLI gets no host environment and an empty PATH, so it can run no helper.
anonymous_pull() { # state directory, daemon endpoint, image
  timeout --kill-after=10 900 env -i PATH="$1/bin" HOME="$1/home" DOCKER_CONFIG="$1/docker" \
    "$docker_bin" --host "$2" pull --quiet --platform linux/amd64 "$3" >/dev/null
}

probe_pull() { # PATH, client configuration, daemon endpoint, image
  timeout --kill-after=10 60 env -i PATH="$1" HOME="$2" DOCKER_CONFIG="$2" \
    "$docker_bin" --host "$3" pull --quiet --platform linux/amd64 "$4" 2>&1
}

# Offline regression for the pull. No daemon listens on this endpoint, and the
# Docker CLI looks up credentials before it contacts one. The sentinel helper
# only records that it ran. It holds and returns no credential.
credential_selftest() {
  local box=$work/selftest image nowhere output
  image=$(pin .common.image)
  nowhere=unix://$box/absent.sock
  mkdir -p "$box/sentinel" "$box/empty" "$box/caller"
  cat >"$box/sentinel/docker-credential-secretservice" <<'SH'
#!/bin/sh
: >"${0%/*}/called"
echo 'credentials not found in native keychain'
exit 1
SH
  chmod 700 "$box/sentinel/docker-credential-secretservice"
  printf '{"credsStore":"secretservice"}\n' >"$box/caller/config.json"
  pull_state "$box/private"

  # Control: with an empty configuration the CLI finds the helper by itself.
  output=$(probe_pull "$box/sentinel" "$box/empty" "$nowhere" "$image") || true
  [[ -e $box/sentinel/called ]] || die "self-test: credential sentinel is inactive: $output"
  rm -- "$box/sentinel/called"

  # The private configuration alone must not choose a helper.
  output=$(probe_pull "$box/sentinel" "$box/private/docker" "$nowhere" "$image") || true
  [[ $output == *"$box/absent.sock"* && ! -e $box/sentinel/called ]] \
    || die "self-test: private configuration: $output"

  # The acquisition pull must ignore the caller's configuration and PATH.
  output=$(DOCKER_CONFIG=$box/caller PATH=$box/sentinel:$PATH \
    anonymous_pull "$box/private" "$nowhere" "$image" 2>&1) \
    && die 'self-test: pull succeeded without a daemon'
  [[ $output == *"$box/absent.sock"* && ! -e $box/sentinel/called ]] \
    || die "self-test: anonymous pull: $output"
}

mode=${1:-acquire}
(($# <= 1)) || die 'too many arguments'
[[ $mode == acquire || $mode == selftest ]] || die 'unknown mode'
[[ $(id -u) != 0 ]] || die 'run as a non-root user'

# One local daemon serves verification, the pull and every container run.
[[ ${DOCKER_CONTEXT:-default} == default ]] || die 'named Docker contexts are not supported'
export DOCKER_HOST=${DOCKER_HOST:-unix:///var/run/docker.sock}
[[ $DOCKER_HOST == unix:///* ]] || die 'DOCKER_HOST must name a local Unix socket'
unset DOCKER_CONTEXT DOCKER_TLS DOCKER_TLS_VERIFY DOCKER_CERT_PATH
docker_bin=$(command -v docker) || die 'docker is not installed'

if [[ $mode == acquire ]]; then
  [[ ${TRIAL_INPUTS:-} == /* ]] || die 'TRIAL_INPUTS must be an absolute path'
  [[ ! -e $TRIAL_INPUTS && ! -L $TRIAL_INPUTS ]] || die 'TRIAL_INPUTS already exists'
  root=$(realpath -m -- "$TRIAL_INPUTS")
  [[ $root =~ ^/[A-Za-z0-9._/-]+$ ]] || die 'TRIAL_INPUTS has unsupported characters'
  [[ $root != "$repo" && $root != "$repo"/* ]] || die 'TRIAL_INPUTS is inside the checkout'
  mkdir -m 700 -- "$root" || die 'cannot create TRIAL_INPUTS (its parent must exist)'
fi

work=$(mktemp -d)
run=acquire-${work##*.}
cleanup() {
  docker ps -aq --filter "label=bootstrap.run=$run" 2>/dev/null \
    | xargs -r docker rm -f >/dev/null 2>&1 || true
  rm -rf -- "$work" || true
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
mkdir "$work/home"
pull_state "$work/client"
export DOCKER_CONFIG=$work/client/docker

credential_selftest
if [[ $mode == selftest ]]; then
  printf 'acquire: self-test pass\n'
  exit 0
fi

# Public downloads only: no host configuration, proxies or credentials.
anonymous() {
  env -i PATH="$PATH" HOME="$work/home" LC_ALL=C \
    GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_TERMINAL_PROMPT=0 \
    timeout --kill-after=10 600 "$@"
}

fetch() { # url sha256 destination
  [[ $1 == https://* ]] || die 'a source is not HTTPS'
  anonymous curl -q --fail --silent --show-error --location \
    --proto '=https' --proto-redir '=https' --retry 3 --output "$3" "$1" \
    || die 'download failed'
  printf '%s  %s\n' "$2" "$3" | sha256sum --check --status - || die 'download digest mismatch'
}

# Only for the repository that this script creates.
contract_git() {
  anonymous git -C "$root/contract" -c credential.helper= -c core.hooksPath=/dev/null "$@"
}

# Fetches the locked Blood package with the pinned Blood release, from private
# copies of the manifest and lock and with a new HOME. The caller must have
# verified the release, manifest and lock first. Only the package content and
# its three receipts are kept, not the Git cache. check.sh verifies them.
prepare_package_store() {
  local home=$work/pkg/home package=$work/pkg/package file hash found store relative
  local -a receipts
  mkdir -p "$home/.cache" "$package"
  cp -- "$repo/package.blood" "$repo/package.lock" "$package/"

  (
    cd -- "$package"
    anonymous env PATH="$root/blood:$PATH" HOME="$home" XDG_CACHE_HOME="$home/.cache" \
      BLOOD_TOOLCHAIN=local BLOOD_NO_VERDICT_CACHE=1 \
      GIT_CONFIG_COUNT=2 \
      GIT_CONFIG_KEY_0=core.hooksPath GIT_CONFIG_VALUE_0=/dev/null \
      GIT_CONFIG_KEY_1=credential.helper GIT_CONFIG_VALUE_1= \
      "$root/blood/blood" pkg fetch
  ) || die 'package fetch failed'
  for file in package.blood package.lock; do
    cmp -s -- "$repo/$file" "$package/$file" || die "package fetch changed $file"
  done

  # The content directory is named after the locked hash.
  hash=$(sed -n 's/^ *hash: "blake3:\([0-9a-f]*\)"$/\1/p' "$repo/package.lock")
  [[ $hash =~ ^[0-9a-f]{64}$ ]] || die 'expected exactly one locked package'
  found=$(find "$home" -type d -name "$hash")
  [[ -n $found && $found != *$'\n'* ]] || die 'package store location'
  store=${found%/*}
  relative=${store#"$home"/}
  [[ $relative != "$store" ]] || die 'package store location'

  receipts=("$store"/.git-* "$store"/.tag-* "$store"/.ws-*)
  ((${#receipts[@]} == 3)) || die 'package receipts'
  for file in "${receipts[@]}"; do
    [[ -f $file && ! -L $file ]] || die 'package receipts'
  done

  cp -a -- "$found" "${receipts[@]}" "$root/package-store/"
  chmod -R u+w,a+rX,go-w "$root/package-store"
  printf '%s\n' "$relative" >"$root/package-store.path"
}

url=$(pin .contract.repo)
revision=$(pin .contract.revision)
[[ $url == https://* ]] || die 'a source is not HTTPS'
mkdir "$root/contract" "$root/blood" "$root/node" "$root/pnpm" "$root/package-store"
: >"$root/package-store.path"
contract_git init --quiet
contract_git fetch --quiet --depth=1 --no-tags "$url" "$revision"
contract_git checkout --quiet --detach "$revision"
# This binds the pinned revision to the pinned tree; later checks use the tree.
[[ $(contract_git rev-parse 'HEAD^{tree}') == "$(pin .contract.tree)" ]] \
  || die 'contract tree drift'
cp -- "$repo/ci/inputs.json" "$root/inputs.json"

# The distribution digest covers the directory name, so it must be "blood".
fetch "$(pin .language.url)" "$(pin .language.sha256)" "$work/blood.tgz"
tar -xzf "$work/blood.tgz" --no-same-owner -C "$root/blood"

fetch "$(pin .common.node.url)" "$(pin .common.node.sha256)" "$work/node.tgz"
tar -xzf "$work/node.tgz" --no-same-owner -C "$root/node" --strip-components=1 package/bin/node
ln -s /pnpm/bin/pnpm.cjs "$root/node/bin/pnpm"

fetch "$(pin .common.pnpm.url)" "$(pin .common.pnpm.sha256)" "$work/pnpm.tgz"
tar -xzf "$work/pnpm.tgz" --no-same-owner -C "$root/pnpm" --strip-components=1

# Containers run under other user IDs and need read access to the mounted trees.
chmod -R a+rX,go-w "$root/contract" "$root/blood" "$root/node" "$root/pnpm" \
  "$root/package-store"
chmod a+r "$root/inputs.json" "$root/package-store.path"

image=$(pin .common.image)
anonymous_pull "$work/client" "$DOCKER_HOST" "$image"

# Everything that the dependency steps execute or read is verified first.
TRIAL_INPUTS=$root bash "$repo/ci/check.sh" verify-tools

prepare_package_store

# The pnpm store stays on scratch so that nothing but node_modules is added to
# the contract checkout.
memory=$(pin .common.memory)
timeout --kill-after=10 600 docker run --rm --name "$run-install" \
  --label "bootstrap.run=$run" --pull never --platform linux/amd64 \
  --user "$(id -u):$(id -g)" --read-only --cap-drop ALL --security-opt no-new-privileges \
  --cpus "$(pin .common.cpu)" --memory "$memory" --memory-swap "$memory" \
  --pids-limit "$(pin .common.pids)" \
  --tmpfs "/scratch:rw,exec,nosuid,nodev,mode=1777,size=$(pin .common.scratch)" \
  --tmpfs "/tmp:rw,nosuid,nodev,mode=1777,size=$(pin .common.tmp)" \
  --mount "type=bind,src=$root/contract/runner,dst=/runner" \
  --mount "type=bind,src=$root/node,dst=/node,readonly" \
  --mount "type=bind,src=$root/pnpm,dst=/pnpm,readonly" \
  --workdir /runner --env HOME=/scratch --env CI=true \
  --env npm_config_manage_package_manager_versions=false \
  --env npm_config_update_notifier=false \
  --entrypoint bash "$image" \
  -c "export PATH=/node/bin:\$PATH && pnpm install --frozen-lockfile --ignore-scripts --store-dir=/scratch/pnpm-store"
chmod -R a+rX,go-w "$root/contract/runner/node_modules"

TRIAL_INPUTS=$root bash "$repo/ci/check.sh" verify
printf 'acquire: pass\n'
