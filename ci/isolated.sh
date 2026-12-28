#!/usr/bin/env bash
# Runs only inside the hardened containers started by ci/check.sh.
# Uses bash, coreutils, Python 3 and the mounted toolchains.
set -euo pipefail

die() { printf 'isolated: %s\n' "$1" >&2; exit 1; }
[[ -d /src && -d /scratch ]] || die 'not inside a check container'
[[ $(id -u) != 0 ]] || die 'root user'

export HOME=/scratch/home XDG_CACHE_HOME=/scratch/cache TMPDIR=/scratch/tmp
mkdir -p "$HOME" "$XDG_CACHE_HOME" "$TMPDIR" /scratch/work
cp -R /src/. /scratch/work/
cd /scratch/work

check_isolation() {
  python3 -I - <<'PY'
import errno, os, socket, sys, time, urllib.request


def demand(ok, code):
    if not ok:
        sys.exit("isolation: failed (%s)" % code)


def rows(path):
    try:
        with open(path) as handle:
            return [line.split() for line in handle]
    except FileNotFoundError:
        return []


demand(os.getuid() != 0, "root user")
status = {row[0]: row[1] for row in rows("/proc/self/status") if len(row) > 1}
demand(all(int(status[key], 16) == 0 for key in ("CapPrm:", "CapEff:", "CapBnd:")),
       "capabilities")
demand(status.get("NoNewPrivs:") == "1", "new privileges")
demand(os.statvfs("/").f_flag & os.ST_RDONLY, "writable root")

interfaces = [row[0].split(":")[0] for row in rows("/proc/net/dev")[2:]]
demand(interfaces == ["lo"], "interfaces")
demand(not any(row[1] == "00000000" and row[7] == "00000000"
               for row in rows("/proc/net/route")[1:]), "IPv4 default route")
# The kernel lists null IPv6 default routes; they must be on lo and rejecting.
for row in rows("/proc/net/ipv6_route"):
    if row[0] == "0" * 32 and row[1] == "00":
        demand(row[9] == "lo" and int(row[8], 16) & 0x200, "IPv6 default route")

# Connecting a datagram socket only looks up a route. Nothing is sent.
with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as probe:
    try:
        probe.connect(("192.0.2.1", 9))
        result = 0
    except OSError as error:
        result = error.errno
demand(result == errno.ENETUNREACH, "external route")

opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
body = None
for _ in range(100):
    try:
        with opener.open("http://127.0.0.1:8080/health", timeout=1) as response:
            body = response.read()
        break
    except OSError:
        time.sleep(0.1)
demand(body == b"runner-control match", "cross-container sentinel")
print("isolation: loopback only, no default route, ENETUNREACH, sentinel ok")
PY
}

unchanged() {
  local file
  for file in package.blood package.lock main.blood main_tests.blood; do
    [[ $(sha256sum <"$file") == "$(sha256sum <"/src/$file")" ]] || die "$file changed"
  done
}

step() {
  "$@"
  unchanged
}

check_blood_version() { # expected version
  local reported status=0 words
  reported=$(blood --version 2>&1) || status=$?
  words=" ${reported//[[:space:]]/ } "
  if ((status != 0)) || [[ $words != *" $1 "* && $words != *" v$1 "* ]]; then
    printf 'isolated: blood --version exit %s, output: %s\n' "$status" "$reported" >&2
    die 'blood version'
  fi
}

check_native() { # clang, lld, glibc and Blood versions
  export PATH=/blood:$PATH BLOOD_TOOLCHAIN=local BLOOD_NO_VERDICT_CACHE=1
  [[ $(clang --version) == *"clang version $1"* ]] || die 'clang version'
  [[ $(ld.lld --version) == *"LLD $2"* ]] || die 'lld version'
  [[ $(python3 -I -c 'import os; print(os.confstr("CS_GNU_LIBC_VERSION"))') == "glibc $3" ]] \
    || die 'glibc version'
  check_blood_version "$4"
  unchanged

  step blood pkg fetch --offline
  step blood check
  step blood check --frozen
  step blood lint

  local log=$TMPDIR/native-test.log status=0 found=0 line
  local summary='^ok listed=[0-9]+ picked=([1-9][0-9]*) executed=([0-9]+) passed=([0-9]+) failed=0 skipped=0 refused=0$'
  blood test --engine native --frozen >"$log" 2>&1 || status=$?
  cat "$log"
  ((status == 0)) || die 'native tests failed'
  while IFS= read -r line; do
    if [[ $line =~ $summary && ${BASH_REMATCH[2]} == "${BASH_REMATCH[1]}" \
      && ${BASH_REMATCH[3]} == "${BASH_REMATCH[1]}" ]]; then
      found=$((found + 1))
    fi
  done <"$log"
  ((found == 1)) || die 'native tests did not all execute'
  unchanged

  step blood build --frozen -o /scratch/server
  local output
  output=$(/scratch/server) || die 'built program exited with a failure'
  [[ $output == 'bootstrap only: no service' ]] || die 'unexpected program output'
  unchanged
  printf 'native: pass\n'
}

check_node() { # Node.js and pnpm versions
  export PATH=/node/bin:$PATH
  export npm_config_manage_package_manager_versions=false npm_config_update_notifier=false
  [[ -f /contract/runner/package.json && ! -e /contract/.git ]] || die 'contract mount'
  local reported
  reported=$(node --version) || die 'node version'
  [[ $reported == "v$1" ]] || die 'node version'
  reported=$(pnpm --version) || die 'pnpm version'
  [[ $reported == "$2" ]] || die 'pnpm version'

  node test/schema.mjs

  local log=$TMPDIR/unit.tap status=0 output total line
  node --test --test-reporter=tap test/report.test.mjs >"$log" 2>&1 || status=$?
  output=$'\n'$(<"$log")$'\n'
  if ((status != 0)); then
    printf '%s' "$output"
    die 'unit tests failed'
  fi
  local count=$'\n# tests ([1-9][0-9]*)\n'
  [[ $output =~ $count ]] || die 'no unit tests executed'
  total=${BASH_REMATCH[1]}
  for line in "# pass $total" '# fail 0' '# cancelled 0' '# skipped 0' '# todo 0'; do
    [[ $output == *$'\n'"$line"$'\n'* ]] || die 'unit tests incomplete'
  done
  printf 'unit tests: pass %s of %s\n' "$total" "$total"
}

case ${1:-} in
  isolation) check_isolation ;;
  native) check_native "$2" "$3" "$4" "$5" ;;
  node) check_node "$2" "$3" ;;
  control)
    export PATH=/node/bin:$PATH
    node test/runner-control.mjs verify "$2" "/scratch/control-$2.json"
    ;;
  *) die 'unknown role' ;;
esac
