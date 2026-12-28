#!/usr/bin/env bash
# The only networked phase. Fetches the pinned public inputs into a new private
# directory. Usage: TRIAL_INPUTS=/absolute/new/dir bash ci/acquire.sh
set -euo pipefail
export LC_ALL=C
umask 022
unset TAR_OPTIONS

repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
die() { printf 'acquire: %s\n' "$1" >&2; exit 1; }
pin() { jq -er "$1" "$repo/ci/inputs.json"; }

[[ $(id -u) != 0 ]] || die 'run as a non-root user'
[[ ${TRIAL_INPUTS:-} == /* ]] || die 'TRIAL_INPUTS must be an absolute path'
[[ ! -e $TRIAL_INPUTS && ! -L $TRIAL_INPUTS ]] || die 'TRIAL_INPUTS already exists'
root=$(realpath -m -- "$TRIAL_INPUTS")
[[ $root =~ ^/[A-Za-z0-9._/-]+$ ]] || die 'TRIAL_INPUTS has unsupported characters'
[[ $root != "$repo" && $root != "$repo"/* ]] || die 'TRIAL_INPUTS is inside the checkout'
mkdir -m 700 -- "$root" || die 'cannot create TRIAL_INPUTS (its parent must exist)'

work=$(mktemp -d)
run=acquire-${work##*.}
cleanup() {
  docker ps -aq --filter "label=bootstrap.run=$run" | xargs -r docker rm -f >/dev/null 2>&1 || true
  rm -rf -- "$work" || true
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
mkdir "$work/home" "$work/docker"
export DOCKER_CONFIG=$work/docker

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

contract_git() {
  anonymous git -C "$root/contract" -c credential.helper= -c core.hooksPath=/dev/null "$@"
}

url=$(pin .contract.repo)
revision=$(pin .contract.revision)
[[ $url == https://* ]] || die 'a source is not HTTPS'
mkdir "$root/contract" "$root/blood" "$root/node" "$root/pnpm" "$root/package-store"
contract_git init --quiet
contract_git fetch --quiet --depth=1 --no-tags "$url" "$revision"
contract_git checkout --quiet --detach "$revision"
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
chmod a+r "$root/inputs.json"

image=$(pin .common.image)
timeout --kill-after=10 900 docker pull --quiet --platform linux/amd64 "$image" >/dev/null

# Everything that the dependency installation executes is verified first.
TRIAL_INPUTS=$root bash "$repo/ci/check.sh" verify-tools

# The package store stays on scratch so that nothing but node_modules is added
# to the contract checkout.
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
