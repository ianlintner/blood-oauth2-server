#!/usr/bin/env bash
# Verifies the acquired inputs, then runs the checks without external networking.
# Usage: TRIAL_INPUTS=/absolute/dir bash ci/check.sh [seed|domain|verify-tools|verify]
# "seed" runs every check except the runner controls.
# "domain" runs the isolation check and the native job, which holds all native tests.
# "verify-tools" and "verify" only verify inputs, as steps of acquisition.
# "bash ci/check.sh selftest" runs only the offline regressions.
set -euo pipefail
export LC_ALL=C
unset TAR_OPTIONS

# Changing package.blood, package.lock or the locked package requires a
# reviewed change of these digests.
readonly MANIFEST_SHA256=aeeab53789a8935dbbbc9a5e6b573a679e54e7c88e6ef72b5e0807c2c416beb6
readonly LOCK_SHA256=495d1d3a1ff5185a73e61e22c7834621eaacb6d7b037cd0d61bb3b30a264d61d
# Tree digest of package-store/, computed as digestMethod in inputs.json says.
readonly STORE_SHA256=d1a2cae2befd7cc6296ed7bc9cc81c1c93ee130ec17a5ea90502d3e0fad01d22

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

# The input directory holds exactly the listed entries. The header package may be
# absent only while acquisition has not added it yet; if present it must match.
# Every check here fails explicitly, so it also holds where errexit is off.
verify_inputs() { # input directory, header package digest, headers pending (0 or 1)
  local names='blood contract inputs.json node openssl-headers.deb package-store package-store.path pnpm '
  local header=$1/openssl-headers.deb
  if [[ $3 == 1 && ! -e $header && ! -L $header ]]; then
    names=${names/openssl-headers.deb /}
  fi
  expect 'input listing' \
    "$(find "$1" -mindepth 1 -maxdepth 1 -printf '%f\n' | sort | tr '\n' ' ')" "$names"
  [[ $names == *openssl-headers.deb* ]] || return 0
  [[ -f $header && ! -L $header ]] || die 'OpenSSL header package is not a file'
  expect 'OpenSSL header package' "$(file_digest "$header")" "$2"
}

# Offline regression for the header input gate, on synthetic entries.
selftest_inputs() (
  box=$(mktemp -d)
  trap 'rm -rf -- "$box"' EXIT
  mkdir "$box/blood" "$box/contract" "$box/node" "$box/package-store" "$box/pnpm"
  : >"$box/inputs.json"
  : >"$box/package-store.path"
  printf 'synthetic\n' >"$box/openssl-headers.deb"
  sum=$(file_digest "$box/openssl-headers.deb")

  refused() { # reason, headers pending
    local output
    output=$(verify_inputs "$box" "$sum" "$2" 2>&1) && die "self-test: accepted inputs: $1"
    [[ $output == "check: $1" ]] || die "self-test: expected '$1', got '$output'"
  }

  verify_inputs "$box" "$sum" 0
  verify_inputs "$box" "$sum" 1
  : >"$box/extra"
  refused 'input listing drift' 0
  refused 'input listing drift' 1
  rm -- "$box/extra"
  printf 'changed\n' >"$box/openssl-headers.deb"
  refused 'OpenSSL header package drift' 0
  refused 'OpenSSL header package drift' 1
  rm -- "$box/openssl-headers.deb"
  refused 'input listing drift' 0
  verify_inputs "$box" "$sum" 1
  ln -s inputs.json "$box/openssl-headers.deb"
  refused 'OpenSSL header package is not a file' 0
  refused 'OpenSSL header package is not a file' 1
  printf 'self-test: header input gate pass\n'
)

# Writes only the OpenSSL headers of a Debian package whose digest the caller has
# verified. No maintainer script or other member is written or run.
extract_headers() { # package, existing empty destination
  python3 -I - "$1" "$2" <<'PY'
import io, os, sys, tarfile


def demand(ok, reason):
    if not ok:
        sys.exit("check: header package " + reason)


with open(sys.argv[1], "rb") as handle:
    data = handle.read()
demand(data[:8] == b"!<arch>\n", "is not an ar archive")
at, payloads = 8, []
while at < len(data):
    header = data[at:at + 60]
    demand(len(header) == 60 and header[58:] == b"`\n", "has a damaged member")
    name = header[:16].decode("ascii").strip().rstrip("/")
    size = int(header[48:58])
    body = data[at + 60:at + 60 + size]
    demand(len(body) == size, "is truncated")
    if name.startswith("data.tar"):
        payloads.append(body)
    at += 60 + size + (size & 1)
demand(len(payloads) == 1, "needs exactly one data archive")

prefixes = ("usr/include/openssl/", "usr/include/x86_64-linux-gnu/openssl/")
found = {prefix: 0 for prefix in prefixes}
with tarfile.open(fileobj=io.BytesIO(payloads[0]), mode="r:*") as archive:
    for member in archive:
        name = member.name[2:] if member.name.startswith("./") else member.name
        prefix = next((item for item in prefixes if name.startswith(item)), None)
        if prefix is None or member.isdir():
            continue
        leaf = name[len(prefix):]
        demand(member.isfile() and "/" not in leaf and leaf.endswith(".h"),
               "has an unexpected header entry")
        target = os.path.join(sys.argv[2], name[len("usr/include/"):])
        os.makedirs(os.path.dirname(target), exist_ok=True)
        with open(target, "xb") as out:
            out.write(archive.extractfile(member).read())
        os.chmod(target, 0o644)
        found[prefix] += 1
demand(all(found.values()), "lacks headers")
PY
}

# Verifies a checkout as plain data: no Git command reads its metadata or
# configuration. With a destination, it also writes exactly the verified bytes.
contract_verify() { # source destination revision tree file-count manifest
  python3 -I - "$@" <<'PY'
import hashlib, os, stat, struct, sys

source, target = os.fsencode(sys.argv[1]), os.fsencode(sys.argv[2])
revision, tree, count, manifest = sys.argv[3:7]
files = {}


def demand(ok, reason):
    if not ok:
        sys.exit("check: contract " + reason)


def is_kind(path, kind):
    try:
        return kind(os.lstat(path).st_mode)
    except OSError:
        return False


def read(path):
    with open(path, "rb") as handle:
        return handle.read()


def object_id(kind, body):
    return hashlib.sha1(b"%s %d\0" % (kind, len(body)) + body).digest()


def walk(directory, prefix):
    entries = []
    for name in os.listdir(directory):
        path, relative = os.path.join(directory, name), prefix + name
        if relative in (b".git", b"runner/node_modules"):
            continue
        info = os.lstat(path)
        if stat.S_ISDIR(info.st_mode):
            # Git orders a directory as if its name ended in a slash.
            entries.append((name + b"/", b"40000", name, walk(path, relative + b"/")))
        else:
            demand(stat.S_ISREG(info.st_mode), "has a special file")
            mode = b"100755" if info.st_mode & stat.S_IXUSR else b"100644"
            data = read(path)
            files[relative] = (mode, object_id(b"blob", data), data)
            entries.append((name, mode, name, files[relative][1]))
    demand(entries, "has an empty directory")
    return object_id(b"tree", b"".join(b"%s %s\0%s" % entry[1:] for entry in sorted(entries)))


def index_entries(data):
    demand(data[:8] == b"DIRC\0\0\0\2" and hashlib.sha1(data[:-20]).digest() == data[-20:],
           "index is unreadable")
    found, at = {}, 12
    for _ in range(struct.unpack(">I", data[8:12])[0]):
        mode = struct.unpack(">I", data[at + 24:at + 28])[0]
        flags = struct.unpack(">H", data[at + 60:at + 62])[0]
        name = data[at + 62:data.index(b"\0", at + 62)]
        # No merge stage, assume-unchanged or extended flag, and no repeated path.
        demand(not flags & 0xF000 and name not in found, "has staged changes")
        found[name] = (b"%o" % mode, data[at + 40:at + 60])
        at += (62 + len(name) + 8) & ~7
    return found


git = os.path.join(source, b".git")
head, index = os.path.join(git, b"HEAD"), os.path.join(git, b"index")
demand(is_kind(git, stat.S_ISDIR) and is_kind(head, stat.S_ISREG)
       and is_kind(index, stat.S_ISREG), "is not a git checkout")
demand(read(head) == revision.encode() + b"\n", "is at another revision")
demand(walk(source, b"").hex() == tree, "has modified or extra files")
demand(index_entries(read(index)) == {name: entry[:2] for name, entry in files.items()},
       "has staged changes")
demand(len(files) == int(count), "file count drift")
lines = b"".join(b"%s  %s\n" % (hashlib.sha256(files[name][2]).hexdigest().encode(), name)
                 for name in sorted(files))
demand(hashlib.sha256(lines).hexdigest() == manifest, "bytes drift")

if target:
    for name, (mode, _, data) in files.items():
        path = os.path.join(target, name)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "xb") as handle:
            handle.write(data)
        os.chmod(path, 0o755 if mode == b"100755" else 0o644)
PY
}

# Offline regression for the verifier, on a synthetic checkout made here. Its
# repository filter is an inert sentinel that only records that it ran.
selftest_contract() (
  box=$(mktemp -d)
  trap 'rm -rf -- "$box"' EXIT
  base=$box/base

  fixture_git() { # directory, then git arguments
    local directory=$1
    shift
    env -i PATH="$PATH" HOME="$box" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null \
      git -C "$directory" -c core.hooksPath=/dev/null -c user.name=fixture \
      -c user.email=fixture@invalid "$@"
  }
  variant() { cp -a -- "$base" "$box/$1"; }
  refused() { # reason, directory
    local output
    output=$(contract_verify "$2" '' "$revision" "$tree" 3 "$manifest" 2>&1) \
      && die "self-test: accepted a contract that $1"
    [[ $output == "check: contract $1" ]] || die "self-test: expected '$1', got '$output'"
  }

  mkdir -p "$base/dir"
  printf 'synthetic\n' >"$base/dir/file"
  printf 'synthetic\n' >"$base/dir.txt"
  printf 'synthetic\n' >"$base/tool"
  chmod 755 "$base/tool"
  fixture_git "$base" init --quiet
  fixture_git "$base" add --all
  fixture_git "$base" commit --quiet --message fixture
  fixture_git "$base" checkout --quiet --detach
  revision=$(fixture_git "$base" rev-parse HEAD)
  tree=$(fixture_git "$base" rev-parse 'HEAD^{tree}')
  manifest=$(cd "$base" && sha256sum dir.txt dir/file tool | digest)

  variant modified
  printf 'changed\n' >"$box/modified/dir/file"
  refused 'has modified or extra files' "$box/modified"
  variant extra
  : >"$box/extra/untracked"
  refused 'has modified or extra files' "$box/extra"
  variant staged
  printf 'changed\n' >"$box/staged/dir/file"
  fixture_git "$box/staged" add dir/file
  printf 'synthetic\n' >"$box/staged/dir/file"
  refused 'has staged changes' "$box/staged"
  variant revision
  printf '%040d\n' 0 >"$box/revision/.git/HEAD"
  refused 'is at another revision' "$box/revision"
  variant link
  ln -s dir.txt "$box/link/alias"
  refused 'has a special file' "$box/link"
  variant hollow
  mkdir "$box/hollow/empty"
  refused 'has an empty directory' "$box/hollow"

  printf '#!/bin/sh\n: >"%s/called"\nexec cat\n' "$box" >"$box/sentinel"
  chmod 700 "$box/sentinel"
  fixture_git "$base" config filter.sentinel.clean "$box/sentinel"
  mkdir -p "$base/.git/info"
  printf '* filter=sentinel\n' >"$base/.git/info/attributes"
  touch -d @0 -- "$base/dir/file"

  contract_verify "$base" "$box/copy" "$revision" "$tree" 3 "$manifest"
  [[ ! -e $box/called ]] || die 'self-test: verification ran a repository filter'
  [[ -x $box/copy/tool && -f $box/copy/dir/file && ! -e $box/copy/.git ]] \
    || die 'self-test: verified copy'
  # Control: Git does run that filter here, so the sentinel is live.
  fixture_git "$base" status --porcelain >/dev/null
  [[ -e $box/called ]] || die 'self-test: filter sentinel is inactive'
  printf 'self-test: contract verification pass\n'
)

verify_contract() { # optional destination for the verified copy
  [[ -d $root/contract && ! -L $root/contract ]] || die 'contract is not a directory'
  contract_verify "$root/contract" "${1:-}" \
    "$(pin .contract.revision)" "$(pin .contract.tree)" \
    "$(pin .contract.trackedFiles)" "$(pin .contract.sha256Manifest)"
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

# Everything except the fetched dependencies, which verify_store and
# verify_dependencies cover.
verify_tools() {
  verify_inputs "$root" "$(pin .language.headersDigest)" "$headers_pending"
  expect 'pin map' "$(file_digest "$root/inputs.json")" "$(file_digest "$repo/ci/inputs.json")"
  expect 'package.blood' "$(file_digest "$repo/package.blood")" "$MANIFEST_SHA256"
  expect 'package.lock' "$(file_digest "$repo/package.lock")" "$LOCK_SHA256"
  expect 'selection' "$(file_digest "$repo/docs/pkce-subset.json")" "$(pin .contract.selection)"
  verify_contract
  expect 'node' "$(tree_digest "$root" node)" "$(pin .common.node.extracted)"
  expect 'pnpm' "$(tree_digest "$root" pnpm)" "$(pin .common.pnpm.extracted)"
  expect 'Blood distribution' "$(tree_digest "$root" blood)" "$(pin .language.extracted)"
  expect 'standard store' "$(tree_digest "$root/blood" std-store)" "$(pin .language.std)"
  verify_image
}

verify_store() { # parent directory of package-store
  [[ -d $1/package-store && ! -L $1/package-store ]] || die 'package store is not a directory'
  expect 'package store' "$(tree_digest "$1" package-store)" "$STORE_SHA256"
}

# Where Blood looks for the store, relative to HOME. It only selects a location
# inside a container; the content is verified by digest.
read_store_path() {
  local file=$root/package-store.path
  [[ -f $file && ! -L $file ]] || die 'package store path'
  store_path=$(<"$file")
  [[ $store_path =~ ^[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*$ \
    && /$store_path/ != */./* && /$store_path/ != */../* ]] || die 'package store path'
}

verify_dependencies() { # contract directory
  expect 'runner dependencies' \
    "$(tree_digest "$1/runner" --anchored \
      --exclude=node_modules/.modules.yaml \
      --exclude=node_modules/.pnpm-workspace-state-v1.json node_modules)" \
    "$(pin .contract.runnerDependencies)"
}

mode=${1:-run}
(($# <= 1)) || die 'too many arguments'
case $mode in
  run | seed | domain | verify | verify-tools | selftest) ;;
  *) die 'unknown mode' ;;
esac

# Only the two verification modes that acquisition uses may run before the header
# package is added, and only when "make acquire" says so.
headers_pending=0
if [[ ($mode == verify || $mode == verify-tools) && ${TRIAL_HEADERS_PENDING:-} == 1 ]]; then
  headers_pending=1
fi

[[ $(id -u) != 0 ]] || die 'run as a non-root user'

# One local daemon serves verification, the pull and every container run.
[[ ${DOCKER_CONTEXT:-default} == default ]] || die 'named Docker contexts are not supported'
export DOCKER_HOST=${DOCKER_HOST:-unix:///var/run/docker.sock}
[[ $DOCKER_HOST == unix:///* ]] || die 'DOCKER_HOST must name a local Unix socket'
unset DOCKER_CONTEXT DOCKER_TLS DOCKER_TLS_VERIFY DOCKER_CERT_PATH

if [[ $mode == run || $mode == seed || $mode == domain || $mode == selftest ]]; then
  selftest_contract
  selftest_inputs
  bash "$repo/ci/acquire.sh" selftest
fi
if [[ $mode == selftest ]]; then
  printf 'check: self-test pass\n'
  exit 0
fi

[[ ${TRIAL_INPUTS:-} == /* ]] || die 'TRIAL_INPUTS must be an absolute path'
root=$(realpath -e -- "$TRIAL_INPUTS") || die 'TRIAL_INPUTS does not exist'
[[ $root =~ ^/[A-Za-z0-9._/-]+$ ]] || die 'TRIAL_INPUTS has unsupported characters'
[[ $root != "$repo" && $root != "$repo"/* ]] || die 'TRIAL_INPUTS is inside the checkout'

verify_tools
if [[ $mode == verify-tools ]]; then exit 0; fi
verify_store "$root"
read_store_path
verify_dependencies "$root/contract"
if [[ $mode == verify ]]; then exit 0; fi

# Every Blood and C file at the root must be listed below, so none is silently left out.
expect 'Blood source set' \
  "$(find "$repo" -maxdepth 1 -name '*.blood' -printf '%f\n' | sort | tr '\n' ' ')" \
  'clock.blood clock_tests.blood config.blood config_tests.blood grant.blood grant_tests.blood main.blood main_tests.blood package.blood provider.blood provider_tests.blood seed.blood seed_tests.blood store.blood store_tests.blood '
expect 'C source set' \
  "$(find "$repo" -maxdepth 1 -name '*.[ch]' -printf '%f\n' | sort | tr '\n' ' ')" \
  'provider.c '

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
  "$stage/fixture" "$stage/contract" "$stage/headers"
export DOCKER_CONFIG=$stage/docker

sources=(
  package.blood package.lock
  main.blood config.blood seed.blood clock.blood grant.blood store.blood provider.blood
  main_tests.blood config_tests.blood seed_tests.blood clock_tests.blood grant_tests.blood
  store_tests.blood provider_tests.blood
  provider.c
  ci/inputs.json ci/isolated.sh docs/pkce-subset.json
  test/schema.mjs test/report.mjs test/report.test.mjs test/runner-control.mjs
  test/startup.mjs
)
for file in "${sources[@]}"; do
  cp -- "$repo/$file" "$stage/src/$file"
done
cp -- "$repo/test/runner-control.mjs" "$stage/fixture/runner-control.mjs"
cp -a -- "$root/package-store" "$stage/package-store"

# Headers come from a private copy of the package, verified before extraction.
cp -- "$root/openssl-headers.deb" "$stage/openssl-headers.deb"
expect 'OpenSSL header package' "$(file_digest "$stage/openssl-headers.deb")" \
  "$(pin .language.headersDigest)"
extract_headers "$stage/openssl-headers.deb" "$stage/headers"

# The evaluator gets a copy that holds only verified data and no Git metadata.
verify_contract "$stage/contract"
cp -a -- "$root/contract/runner/node_modules" "$stage/contract/runner/node_modules"
verify_dependencies "$stage/contract"
# These two installer records are outside the dependency digest.
rm -f -- "$stage/contract/runner/node_modules/.modules.yaml" \
  "$stage/contract/runner/node_modules/.pnpm-workspace-state-v1.json"
chmod -R a+rX,go-w "$stage/src" "$stage/fixture" "$stage/contract" "$stage/package-store" \
  "$stage/headers"
headers_sha256=$(tree_digest "$stage" headers)

# Everything that a package build reads from the stage.
verify_build_inputs() {
  local file
  verify_store "$stage"
  expect 'staged headers' "$(tree_digest "$stage" headers)" "$headers_sha256"
  for file in "${sources[@]}"; do
    expect "staged source $file" "$(file_digest "$stage/src/$file")" "$(file_digest "$repo/$file")"
  done
}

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
  --mount "type=bind,src=$stage/package-store,dst=/package-store,readonly"
  --mount "type=bind,src=$stage/headers,dst=/headers,readonly"
)
# Startup tests add only the Node.js executable: no contract checkout, no runner.
startup_mounts=(
  "${native_mounts[@]}"
  --mount "type=bind,src=$root/node/bin/node,dst=/node/bin/node,readonly"
)
evaluator_mounts=(
  "${source_mount[@]}"
  --mount "type=bind,src=$stage/contract,dst=/contract,readonly"
  --mount "type=bind,src=$root/node,dst=/node,readonly"
  --mount "type=bind,src=$root/pnpm,dst=/pnpm,readonly"
)
fixture_mounts=(
  --mount "type=bind,src=$stage/fixture,dst=/fixture,readonly"
  --mount "type=bind,src=$root/node/bin/node,dst=/node/bin/node,readonly"
)
toolchain=(
  "$(pin .common.clang)" "$(pin .common.lld)" "$(pin .common.glibc)"
  "$(pin .language.version)" "$store_path"
  "$(pin .common.libcrypto)" "$(pin .common.openssl)"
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
  --user 10001:10001 "${hardened[@]}" --entrypoint sleep "$image" 3600 >/dev/null

start_fixture match
evaluator isolation 60 isolation
stop_fixture

# The strict schema gate on the complete canonical seed runs before the loader.
if [[ $mode != domain ]]; then
  evaluator node 300 node "$(pin .common.node.version)" "$(pin .common.pnpm.version)"
fi

verify_build_inputs
job native 10002 600 "${native_mounts[@]}" \
  --entrypoint bash "$image" /src/ci/isolated.sh native "${toolchain[@]}"

if [[ $mode != domain ]]; then
  # Canonical phase: the verified original seed, read-only, at the only valid path.
  verify_build_inputs
  expect 'seed' "$(file_digest "$stage/contract/examples/seed.yaml")" "$(pin .contract.seed)"
  job startup-canonical 10002 600 "${startup_mounts[@]}" \
    --mount "type=bind,src=$stage/contract/examples/seed.yaml,dst=/fixtures/seed.yaml,readonly" \
    --entrypoint bash "$image" /src/ci/isolated.sh startup canonical "${toolchain[@]}"

  # Synthetic phase: an empty disposable directory and no contract data at all.
  verify_build_inputs
  job startup-synthetic 10002 600 "${startup_mounts[@]}" \
    --tmpfs "/fixtures:rw,noexec,nosuid,nodev,mode=1777,size=16m" \
    --entrypoint bash "$image" /src/ci/isolated.sh startup synthetic "${toolchain[@]}"
fi

if [[ $mode == run ]]; then
  for control in match mismatch; do
    start_fixture "$control"
    evaluator "control-$control" 120 control "$control"
    stop_fixture
  done
fi

verify_build_inputs
expect 'package.blood' "$(file_digest "$repo/package.blood")" "$MANIFEST_SHA256"
expect 'package.lock' "$(file_digest "$repo/package.lock")" "$LOCK_SHA256"
case $mode in
  seed) printf 'check: seed checks pass\n' ;;
  domain) printf 'check: domain checks pass\n' ;;
  *) printf 'check: pass\n' ;;
esac
