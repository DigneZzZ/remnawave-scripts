#!/usr/bin/env bash
# Safety nets in remnanode.sh and remnanode-xray-update.sh: IP lookup that can
# neither hang nor kill the script, verified Xray replacement with rollback,
# set -e-safe counters, pull retry status, running-only status and the
# per-command CLI options. Docker, curl and the network are stubbed.
# shellcheck disable=SC2034  # globals are read by the eval'd production code
. "$(cd "$(dirname "$0")" && pwd)/lib/harness.sh"
SUITE_NAME="remnanode-safety"
NODE_SCRIPT="${1:-$REPO_ROOT/remnanode.sh}"
XU_SCRIPT="${2:-$REPO_ROOT/remnanode-xray-update.sh}"

load_function_from() {
    local code
    code=$(awk -v name="$2" '
        $0 == name "() {" { inside = 1 }
        inside { print }
        inside && $0 == "}" { exit }
    ' "$1")
    [ -n "$code" ] || { echo "Missing function: $2 in $1" >&2; exit 1; }
    eval "$code"
}
load_node_function() { load_function_from "$NODE_SCRIPT" "$1"; }

SANDBOX=$(mktemp -d)
trap 'rm -rf "$SANDBOX"' EXIT
mkdir -p "$SANDBOX/bin" "$SANDBOX/tmp"
export TMPDIR="$SANDBOX/tmp"

# The scripts target GNU sed (sed -i without a suffix). On BSD hosts use gsed.
if ! sed --version >/dev/null 2>&1; then
    if command -v gsed >/dev/null 2>&1; then
        ln -s "$(command -v gsed)" "$SANDBOX/bin/sed"
    else
        GNU_SED_MISSING=true
    fi
fi
PATH="$SANDBOX/bin:$PATH"

load_node_function colorized_echo

echo "== $SUITE_NAME =="

# ---------------------------------------------------------------------------
# N1: public IP lookup
# ---------------------------------------------------------------------------
load_node_function resolve_node_ip

CURL_LOG="$SANDBOX/curl.log"
curl() {
    echo "$*" >> "$CURL_LOG"
    case " $* " in
        *" -4 "*) [ -n "$STUB_IP4" ] && { printf '%s\n' "$STUB_IP4"; return 0; }; return 7 ;;
        *" -6 "*) [ -n "$STUB_IP6" ] && { printf '%s\n' "$STUB_IP6"; return 0; }; return 7 ;;
    esac
    return 7
}

: > "$CURL_LOG"; NODE_IP=""; STUB_IP4=""; STUB_IP6=""
out=$( set -e; resolve_node_ip; echo "alive:$NODE_IP" ); rc=$?
it "a failed IP lookup does not kill the caller under set -e"
assert_success "$rc"
it "a failed IP lookup yields 'unknown'"
assert_eq "$out" 'alive:unknown'
it "every lookup is bounded by --max-time"
assert_eq "$(grep -c -- '--max-time' "$CURL_LOG")" "$(wc -l < "$CURL_LOG" | tr -d ' ')"

NODE_IP=""; STUB_IP4=""; STUB_IP6="2001:db8::1"
resolve_node_ip
it "IPv6 is tried when IPv4 fails"
assert_eq "$NODE_IP" '2001:db8::1'

NODE_IP=""; STUB_IP4="<html>blocked</html>"; STUB_IP6=""
resolve_node_ip
it "a non-address reply (captive portal, error page) is not shown as the IP"
assert_eq "$NODE_IP" 'unknown'

: > "$CURL_LOG"; NODE_IP="192.0.2.7"; STUB_IP4="198.51.100.1"
resolve_node_ip
it "an already resolved IP is reused without another lookup"
assert_eq "$NODE_IP:$(wc -l < "$CURL_LOG" | tr -d ' ')" '192.0.2.7:0'
unset -f curl

# The whole script: commands that do not show the IP never touch the network.
cat > "$SANDBOX/bin/curl" <<STUB
#!/usr/bin/env bash
echo "\$*" >> "$SANDBOX/script-curl.log"
exit 7
STUB
chmod +x "$SANDBOX/bin/curl"
: > "$SANDBOX/script-curl.log"
out=$(bash "$NODE_SCRIPT" version 2>&1); rc=$?
it "'version' succeeds with the IP lookup service unreachable"
assert_success "$rc"
it "'version' does not look up the public IP"
assert_eq "$(wc -l < "$SANDBOX/script-curl.log" | tr -d ' ')" 0

# ---------------------------------------------------------------------------
# N9: per-command help and options
# ---------------------------------------------------------------------------
out=$(bash "$NODE_SCRIPT" up --help 2>&1); rc=$?
it "'up --help' exits 0 instead of calling an undefined function"
assert_success "$rc"
it "'up --help' shows the up options"
assert_contains "$out" '--no-logs'
out=$(bash "$NODE_SCRIPT" logs -h 2>&1); rc=$?
it "'logs -h' shows the logs options"
assert_contains "$out" '--no-follow'
out=$(bash "$NODE_SCRIPT" status -n 2>&1); rc=$?
it "-n is rejected for commands that do not take it"
assert_rc "$rc" 1
it "the rejection names the commands that accept -n"
assert_contains "$out" "'up', 'restart' or 'logs'"
it "up/restart/logs receive their options from the dispatcher"
dispatch=$(grep -E '^    (up|restart|logs)\) ' "$NODE_SCRIPT")
assert_eq "$(printf '%s\n' "$dispatch" | grep -c 'COMMAND_ARGS\[@\]')" 3
rm -f "$SANDBOX/bin/curl"

# ---------------------------------------------------------------------------
# N2 / N5: verified Xray download, test-run, swap and rollback
# ---------------------------------------------------------------------------
for fn in file_sha256 restore_xray_backup stage_and_swap_xray install_xray_release; do
    load_node_function "$fn"
done

ARCH=64
DATA_DIR="$SANDBOX/data"
XRAY_FILE="$DATA_DIR/xray"
GEOIP_FILE="$DATA_DIR/geoip.dat"
GEOSITE_FILE="$DATA_DIR/geosite.dat"
RELEASES="$SANDBOX/releases"
mkdir -p "$DATA_DIR" "$RELEASES"

# curl serves release assets from $RELEASES/<tag>/<file>.
curl() {
    local out="" url="" prev=""
    for arg in "$@"; do
        [ "$prev" = "-o" ] && out="$arg"
        case "$arg" in https://*) url="$arg" ;; esac
        prev="$arg"
    done
    local tag file
    tag=$(printf '%s' "$url" | awk -F/ '{print $(NF-1)}')
    file=${url##*/}
    [ -f "$RELEASES/$tag/$file" ] || return 22
    cp "$RELEASES/$tag/$file" "$out"
}

# make_release <tag> <xray script body> [dgst: good|bad|none]
make_release() {
    local tag="$1" body="$2" dgst="${3:-good}" build="$SANDBOX/build-$1"
    mkdir -p "$build" "$RELEASES/$tag"
    printf '#!/usr/bin/env bash\n%s\n' "$body" > "$build/xray"
    chmod +x "$build/xray"
    echo "geoip-$tag" > "$build/geoip.dat"
    echo "geosite-$tag" > "$build/geosite.dat"
    rm -f "$RELEASES/$tag/Xray-linux-64.zip"
    (cd "$build" && zip -q "$RELEASES/$tag/Xray-linux-64.zip" xray geoip.dat geosite.dat)
    local sum
    sum=$(file_sha256 "$RELEASES/$tag/Xray-linux-64.zip")
    case "$dgst" in
        good) printf 'MD5= 0\nSHA1= 0\nSHA2-256= %s\nSHA2-512= 0\n' "$sum" > "$RELEASES/$tag/Xray-linux-64.zip.dgst" ;;
        bad)  printf 'SHA2-256= %064d\n' 0 > "$RELEASES/$tag/Xray-linux-64.zip.dgst" ;;
        none) rm -f "$RELEASES/$tag/Xray-linux-64.zip.dgst" ;;
    esac
}

install_old() {
    printf '#!/usr/bin/env bash\necho "Xray 1.0.0 (old)"\n' > "$XRAY_FILE"
    chmod +x "$XRAY_FILE"
    echo geoip-old > "$GEOIP_FILE"
    echo geosite-old > "$GEOSITE_FILE"
    rm -f "$XRAY_FILE.bak"
}

make_release v26.1.1 'echo "Xray 26.1.1 (Xray, Penetrates Everything.)"'
make_release v26.6.6 'echo "segfault" >&2; exit 139'
make_release v26.7.7 'echo "Xray 26.7.7"' bad
make_release v26.8.8 'echo "Xray 26.8.8"' none
# Runs from the temp dir, fails once it is in $DATA_DIR: exercises rollback
# after the swap.
make_release v26.9.9 'case "$0" in */data/*) exit 1 ;; esac; echo "Xray 26.9.9"'

install_old
# A stale archive from an older run must never be what gets installed.
make_release stale 'echo "Xray 0.0.1 (stale)"'
cp "$RELEASES/stale/Xray-linux-64.zip" "$DATA_DIR/Xray-linux-64.zip"
out=$(install_xray_release v26.1.1 2>&1); rc=$?
it "a verified release installs"
assert_success "$rc"
it "the new binary is in place"
assert_contains "$("$XRAY_FILE" version)" '26.1.1'
it "the previous binary is kept as xray.bak"
assert_contains "$("$XRAY_FILE.bak")" '1.0.0'
it "geo files come from the new release"
assert_eq "$(cat "$GEOIP_FILE")" 'geoip-v26.1.1'
it "the checksum was verified"
assert_contains "$out" 'checksum verified'
it "a stale zip in the data dir is ignored"
assert_not_contains "$("$XRAY_FILE" version)" 'stale'
it "the temp dir is cleaned up"
assert_eq "$(find "$TMPDIR" -mindepth 1 | wc -l | tr -d ' ')" 0
rm -f "$DATA_DIR/Xray-linux-64.zip"

install_old
out=$(install_xray_release v26.6.6 2>&1); rc=$?
it "a binary that does not run is rejected"
assert_rc "$rc" 1
it "a rejected binary leaves the current one untouched"
assert_contains "$("$XRAY_FILE")" '1.0.0'
it "a rejected binary leaves the geo files untouched"
assert_eq "$(cat "$GEOIP_FILE")" 'geoip-old'
it "a rejected binary leaves no staging file behind"
assert_file_missing "$XRAY_FILE.new"

install_old
out=$(install_xray_release v26.7.7 2>&1); rc=$?
it "a checksum mismatch is rejected"
assert_rc "$rc" 1
it "a checksum mismatch is reported"
assert_contains "$out" 'SHA-256 mismatch'
it "a checksum mismatch leaves the current binary untouched"
assert_contains "$("$XRAY_FILE")" '1.0.0'

install_old
out=$(install_xray_release v26.8.8 2>&1); rc=$?
it "a release without .dgst still installs"
assert_success "$rc"
it "a release without .dgst warns that integrity was not verified"
assert_contains "$out" 'integrity not verified'

install_old
out=$(install_xray_release v26.9.9 2>&1); rc=$?
it "a binary that fails after the swap is reported"
assert_rc "$rc" 1
it "a binary that fails after the swap is rolled back"
assert_contains "$("$XRAY_FILE")" '1.0.0'

install_old
out=$(install_xray_release v404 2>&1); rc=$?
it "a failed download is reported"
assert_rc "$rc" 1
it "a failed download leaves the current binary untouched"
assert_contains "$("$XRAY_FILE")" '1.0.0'
it "a failed download leaves no temp files"
assert_eq "$(find "$TMPDIR" -mindepth 1 | wc -l | tr -d ' ')" 0

it "no installer path downloads with wget or extracts over the live data dir"
assert_eq "$(grep -cE 'wget |unzip -o "\$\{xray_filename\}"' "$NODE_SCRIPT" "$XU_SCRIPT" | awk -F: '{s+=$2} END {print s}')" 0

# The standalone updater carries the same implementation.
it "the standalone updater uses the same verified install"
for fn in stage_and_swap_xray install_xray_release restore_xray_backup file_sha256; do
    a=$(awk -v n="$fn" '$0 == n "() {" {i=1} i {print} i && $0 == "}" {exit}' "$NODE_SCRIPT")
    b=$(awk -v n="$fn" '$0 == n "() {" {i=1} i {print} i && $0 == "}" {exit}' "$XU_SCRIPT")
    [ -n "$a" ] && [ "$a" = "$b" ] || { fail "$fn differs between the scripts"; continue 2; }
done
pass
unset -f curl

# ---------------------------------------------------------------------------
# N4: restore_to_container_default under set -e
# ---------------------------------------------------------------------------
if [ "${GNU_SED_MISSING:-}" = true ]; then
    echo "  (skipping restore_to_container_default: GNU sed not available)"
else
    for fn in restore_to_container_default create_backup restore_backup cleanup_old_backups \
              get_service_property_indentation get_indentation_from_compose escape_for_sed; do
        load_node_function "$fn"
    done
    check_running_as_root() { :; }
    validate_compose_file() { return 0; }
    restart_command() { echo "restarted $*" >> "$SANDBOX/restart.log"; }

    COMPOSE_FILE="$SANDBOX/docker-compose.yml"
    LOG_DIR="/var/log/remnanode"
    cat > "$COMPOSE_FILE" <<EOF
services:
  remnanode:
    container_name: remnanode
    image: remnawave/node:latest
    restart: always
    volumes:
      - $XRAY_FILE:/usr/local/bin/xray
      - $GEOIP_FILE:/usr/local/share/xray/geoip.dat
      - $LOG_DIR:$LOG_DIR
EOF
    out=$( set -e; restore_to_container_default <<< 'n' 2>&1; echo "finished" ); rc=$?
    it "restore_to_container_default survives counting the first remaining volume under set -e"
    assert_success "$rc"
    it "restore_to_container_default runs to completion"
    assert_contains "$out" 'finished'
    it "the external Xray mount is removed"
    assert_not_contains "$(cat "$COMPOSE_FILE")" "$XRAY_FILE"
    it "other volumes are kept and the section stays active"
    assert_contains "$(cat "$COMPOSE_FILE")" "    volumes:"
fi

# ---------------------------------------------------------------------------
# N12: docker_pull_with_retry status
# ---------------------------------------------------------------------------
load_node_function docker_pull_with_retry
sleep() { :; }
enable_ipv4_preference() { :; }
PULL_CALLS="$SANDBOX/pull.calls"
: > "$PULL_CALLS"
fake_compose() {
    echo x >> "$PULL_CALLS"
    if [ "$(wc -l < "$PULL_CALLS")" -ge 3 ]; then
        echo 'dial tcp [2001:db8::1]:443: connect: network is unreachable'
    else
        echo 'Error response from daemon: timeout'
    fi
    return 1
}
COMPOSE=fake_compose
APP_NAME=remnanode
out=$(docker_pull_with_retry 2>&1); rc=$?
it "a pull that fails on every attempt returns failure even when the last error is IPv6"
assert_rc "$rc" 1

: > "$PULL_CALLS"
fake_compose() { echo "pulled"; return 0; }
out=$(docker_pull_with_retry 2>&1); rc=$?
it "a successful pull still returns success"
assert_success "$rc"

# ---------------------------------------------------------------------------
# N8: running-only status
# ---------------------------------------------------------------------------
load_node_function is_remnanode_up
load_node_function remnanode_has_containers
is_remnanode_installed() { return 0; }
detect_compose() { :; }
fake_compose() { echo "abc123"; }
docker() {
    [ "$1" = inspect ] && { echo "$STUB_RUNNING"; return 0; }
    return 1
}
STUB_RUNNING=false
it "an exited container is not reported as up"
is_remnanode_up; assert_rc "$?" 1
it "an exited container still counts for down/logs/uninstall"
remnanode_has_containers; assert_success "$?"
STUB_RUNNING=true
it "a running container is reported as up"
is_remnanode_up; assert_success "$?"
fake_compose() { :; }
it "no containers is not up"
is_remnanode_up; assert_rc "$?" 1
unset -f docker

# ---------------------------------------------------------------------------
# N6: secrets file permissions
# ---------------------------------------------------------------------------
load_node_function prepare_secret_file
load_node_function secure_env_files
ENV_FILE="$SANDBOX/app/.env"
mkdir -p "$SANDBOX/app"
perm() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }
( umask 022; prepare_secret_file "$ENV_FILE"; echo "SECRET_KEY=x" > "$ENV_FILE" )
it "a new .env is owner-only even under umask 022"
assert_eq "$(perm "$ENV_FILE")" 600
( umask 022; echo "SECRET_KEY=x" > "$ENV_FILE.backup.1"; chmod 644 "$ENV_FILE" )
secure_env_files
it "an existing .env is tightened to 600"
assert_eq "$(perm "$ENV_FILE")" 600
it "existing .env backups are tightened to 600"
assert_eq "$(perm "$ENV_FILE.backup.1")" 600

# ---------------------------------------------------------------------------
# N10
# ---------------------------------------------------------------------------
it "the update summary uses the real script version"
assert_eq "$(grep -c 'current_script_version' "$NODE_SCRIPT")" 0

# ---------------------------------------------------------------------------
# N7: standalone updater only touches the node service
# ---------------------------------------------------------------------------
for fn in is_node_compose_file find_node_service_range update_docker_compose create_backup restore_backup; do
    load_function_from "$XU_SCRIPT" "$fn"
done
REMNANODE_DIR="$SANDBOX/xu"
mkdir -p "$REMNANODE_DIR"
cat > "$REMNANODE_DIR/docker-compose.yml" <<'EOF'
services:
  remnawave:
    image: remnawave/backend:latest
    restart: always
    volumes:
      - ./data:/data

  remnanode:
    container_name: remnanode
    image: ghcr.io/remnawave/node:latest
    restart: always
    volumes:
      - /var/log/remnanode:/var/log/remnanode
EOF
out=$(update_docker_compose 2>&1); rc=$?
compose=$(cat "$REMNANODE_DIR/docker-compose.yml")
it "the updater edits a compose file with several services"
assert_success "$rc"
it "the xray mount is added exactly once"
assert_eq "$(grep -c '/usr/local/bin/xray' "$REMNANODE_DIR/docker-compose.yml")" 1
it "the xray mount goes into the node service"
assert_eq "$(awk '/^  remnanode:/{n=1} n && /usr\/local\/bin\/xray/{print "node"}' "$REMNANODE_DIR/docker-compose.yml")" node
it "the other service's volumes are untouched"
assert_contains "$compose" $'    volumes:\n      - ./data:/data\n\n  remnanode:'

cat > "$REMNANODE_DIR/docker-compose.yml" <<'EOF'
services:
  remnanode:
    image: remnawave/node:latest
    restart: unless-stopped
EOF
update_docker_compose >/dev/null 2>&1
it "a service without volumes gets a volumes section even without 'restart: always'"
assert_contains "$(cat "$REMNANODE_DIR/docker-compose.yml")" $'    restart: unless-stopped\n    volumes:\n      - '"$XRAY_FILE"':/usr/local/bin/xray'

printf 'services:\n  backend:\n    image: remnawave/backend:latest\n' > "$SANDBOX/panel.yml"
it "a panel compose file is not accepted as a node install"
is_node_compose_file "$SANDBOX/panel.yml"; assert_rc "$?" 1
it "a node compose file is accepted"
is_node_compose_file "$REMNANODE_DIR/docker-compose.yml"; assert_success "$?"

finish_suite
