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
        junk) printf '<html>not a digest</html>\n' > "$RELEASES/$tag/Xray-linux-64.zip.dgst" ;;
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

make_release v26.10.10 'echo "Xray 26.10.10"' junk

install_old
out=$(install_xray_release v26.10.10 2>&1); rc=$?
it "a .dgst without a SHA2-256 line fails closed"
assert_rc "$rc" 1
it "and the current binary is untouched"
assert_contains "$("$XRAY_FILE" version)" '1.0.0'

install_old
install_xray_release v26.1.1 >/dev/null 2>&1
out=$(install_xray_release v26.1.1 2>&1)
it "reinstalling the same version keeps the older build in xray.bak"
assert_contains "$("$XRAY_FILE.bak")" '1.0.0'
it "and says so"
assert_contains "$out" 'keeping the existing'

install_old
trap 'echo caller-trap' INT
install_xray_release v26.1.1 >/dev/null 2>&1
it "the caller's INT trap is restored after the install"
assert_contains "$(trap -p INT)" 'caller-trap'
trap - INT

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
              get_service_property_indentation get_indentation_from_compose escape_for_sed \
              find_node_service_range node_compose_edit_volumes; do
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

    # Multi-service compose: only the remnawave/node service is edited.
    cat > "$COMPOSE_FILE" <<EOF
services:
  caddy:
    image: caddy:2
    restart: always
    volumes:
      - /srv/geoip.dat:/data/geoip.dat
  remnanode:
    container_name: remnanode
    image: remnawave/node:latest
    restart: always
    volumes:
      - $XRAY_FILE:/usr/local/bin/xray
      - $GEOIP_FILE:/usr/local/share/xray/geoip.dat
EOF
    out=$( set -e; restore_to_container_default <<< 'n' 2>&1; echo "finished" )
    it "multi-service compose: the other service's geoip mount is kept"
    assert_contains "$(cat "$COMPOSE_FILE")" "/srv/geoip.dat:/data/geoip.dat"
    it "multi-service compose: the other service's volumes key stays active"
    assert_eq "$(grep -c '^    volumes:' "$COMPOSE_FILE")" "1"
    it "multi-service compose: the node's now-empty volumes key is commented out"
    assert_contains "$(cat "$COMPOSE_FILE")" "    # volumes:"
    it "multi-service compose: the node's Xray mount is gone"
    assert_not_contains "$(cat "$COMPOSE_FILE")" "$XRAY_FILE"

    # Adding mounts goes to the node service only (core-update / setup-logs path)
    add=$(mktemp); drop=$(mktemp)
    echo "$XRAY_FILE:/usr/local/bin/xray" > "$add"
    printf '%s\n' "$XRAY_FILE" ":/usr/local/bin/xray" geoip.dat geosite.dat > "$drop"
    node_compose_edit_volumes "$COMPOSE_FILE" "$add" "$drop"
    node_compose_edit_volumes "$COMPOSE_FILE" "$add" "$drop"
    it "adding twice leaves exactly one Xray mount"
    assert_eq "$(grep -c ':/usr/local/bin/xray' "$COMPOSE_FILE")" "1"
    it "the Xray mount lands under the node service"
    assert_eq "$(awk '/^  remnanode:/{n=1} n && /usr\/local\/bin\/xray/{print "yes"; exit}' "$COMPOSE_FILE")" "yes"
    it "the other service still has its own mount"
    assert_contains "$(cat "$COMPOSE_FILE")" "/srv/geoip.dat:/data/geoip.dat"
    cat > "$SANDBOX/env.yml" <<EOF
services:  # main stack
  remnanode:  # the node
    image: "remnawave/node:latest"
    environment:
      - XRAY_PATH=$XRAY_FILE
      - GEO=/opt/geoip.dat
    volumes:
      # external core
      - $XRAY_FILE:/usr/local/bin/xray

      - $GEOIP_FILE:/usr/local/share/xray/geoip.dat
    restart: always
EOF
    node_compose_edit_volumes "$SANDBOX/env.yml" "" "$drop"
    it "dropping mounts never touches environment: items"
    assert_contains "$(cat "$SANDBOX/env.yml")" "XRAY_PATH=$XRAY_FILE"
    it "environment: items containing geoip.dat survive too"
    assert_contains "$(cat "$SANDBOX/env.yml")" "GEO=/opt/geoip.dat"
    it "comments on services:/service lines are tolerated and mounts are dropped"
    assert_not_contains "$(cat "$SANDBOX/env.yml")" ":/usr/local/bin/xray"
    it "properties after the volumes list are kept"
    assert_contains "$(cat "$SANDBOX/env.yml")" "    restart: always"
    cat > "$SANDBOX/env2.yml" <<EOF
services:
  remnanode:
    image: remnawave/node:latest
    volumes:
      - $XRAY_FILE:/usr/local/bin/xray
    environment:
      - XRAY_PATH=$XRAY_FILE
      - GEO=/opt/geoip.dat
EOF
    node_compose_edit_volumes "$SANDBOX/env2.yml" "" "$drop"
    it "environment: after volumes: keeps items that match the drop patterns"
    assert_contains "$(cat "$SANDBOX/env2.yml")" "XRAY_PATH=$XRAY_FILE"
    it "and the matching volume item itself is dropped"
    assert_not_contains "$(cat "$SANDBOX/env2.yml")" ":/usr/local/bin/xray"
    printf 'services:\n  web:\n    image: nginx\n' > "$SANDBOX/nonode.yml"
    it "no remnawave/node service: the helper refuses"
    if node_compose_edit_volumes "$SANDBOX/nonode.yml" "$add" ""; then fail "edited a file without a node service"; else pass; fi
    rm -f "$add" "$drop"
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
# The production function was loaded above; a later test installs its own stub.
# shellcheck disable=SC2218
is_remnanode_up; assert_rc "$?" 1
it "an exited container still counts for down/logs/uninstall"
remnanode_has_containers; assert_success "$?"
STUB_RUNNING=true
it "a running container is reported as up"
# shellcheck disable=SC2218
is_remnanode_up; assert_success "$?"
fake_compose() { :; }
it "no containers is not up"
# shellcheck disable=SC2218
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

# ---------------------------------------------------------------------------
# xray-log-out / xray-log-err: s6-overlay (node >= 2.8.0) vs supervisord
# ---------------------------------------------------------------------------
for f in detect_xray_log_layout xray_logs_preflight xray_log_out xray_log_err; do
    load_node_function "$f"
done
eval "$(grep -E '^XRAY_(S6_LOG|SUPERVISOR_OUT_LOG|SUPERVISOR_ERR_LOG|ERROR_PATTERN)=' "$NODE_SCRIPT")"
is_remnanode_installed() { return 0; }
is_remnanode_up() { return 0; }
detect_compose() { :; }
APP_NAME=remnanode
CROOT="$SANDBOX/container"     # stands in for the container filesystem
DLOG="$SANDBOX/docker-exec.log"
docker() {
    [ "$1" = exec ] || return 1
    shift
    while [ "${1#-}" != "$1" ]; do shift; done   # -it / -t
    shift                                        # container name
    echo "$*" >> "$DLOG"
    case "$1" in
        test) [ "$2" = -f ] && [ -f "$CROOT$3" ] && return 0
              [ "$2" = -d ] && [ -d "$CROOT$3" ] && return 0; return 1 ;;
        cat)  cat "$CROOT$2" ;;
        stat) wc -c < "$CROOT${*: -1}" | tr -d ' ' ;;
        tail) # "follow" = print what is there, then stop
              local f="${*: -1}"; [ "$2" = "-n" ] && [ "$3" = 0 ] && { printf 'NEW [Error] after follow\r\n'; return 0; }
              cat "$CROOT$f" ;;
    esac
}

rm -rf "$CROOT"; mkdir -p "$CROOT/var/log/xray"; : > "$DLOG"
cat > "$CROOT/var/log/xray/current" <<'LOG'
2026/12/10 10:00:00.000001 [Info] core: Xray 26.10.10 started
2026/12/10 10:00:01.000001 [Warning] core: something odd
2026/12/10 10:00:02.000001 from 1.2.3.4:5 accepted tcp:example.com:443 [vless-in >> direct]
2026/12/10 10:00:03.000001 [Error] app/proxyman/inbound: connection ends > EOF
panic: runtime error: invalid memory address
LOG
it "s6 node: layout points at /var/log/xray/current"
assert_eq "$(detect_xray_log_layout)" "s6 /var/log/xray/current"
out=$(xray_log_out 2>&1)
it "s6 node: xray-log-out follows the combined log"
assert_contains "$(cat "$DLOG")" "tail -n 100 -f /var/log/xray/current"
it "s6 node: xray-log-out never reads the old supervisor path"
assert_not_contains "$(cat "$DLOG")" "supervisor"
out=$(xray_log_err 2>&1)
it "s6 node: xray-log-err shows warnings"
assert_contains "$out" "[Warning] core: something odd"
it "s6 node: xray-log-err shows errors"
assert_contains "$out" "[Error] app/proxyman/inbound"
it "s6 node: xray-log-err shows Go panics"
assert_contains "$out" "panic: runtime error"
it "s6 node: xray-log-err hides info and access lines"
assert_not_contains "$out" "accepted tcp"
it "s6 node: xray-log-err keeps following new error lines (CR from the pty stripped)"
assert_contains "$out" "NEW [Error] after follow"
assert_not_contains "$out" $'\r'

printf '2026/12/10 [Info] all good\n' > "$CROOT/var/log/xray/current"
it "s6 node: no warnings/errors -> says so"
assert_contains "$(xray_log_err 2>&1)" "No warnings or errors"

rm -rf "$CROOT"; mkdir -p "$CROOT/var/log/xray"
it "s6 node before Xray's first line: friendly message, no failure"
assert_contains "$(xray_log_out 2>&1; echo "rc=$?")" "rc=0"

rm -rf "$CROOT"; mkdir -p "$CROOT/var/log/supervisor"; : > "$DLOG"
printf 'out line\n' > "$CROOT/var/log/supervisor/xray.out.log"
printf 'err line\n' > "$CROOT/var/log/supervisor/xray.err.log"
it "supervisord node (< 2.8.0): out log still used"
xray_log_out >/dev/null 2>&1
assert_contains "$(cat "$DLOG")" "tail -n 100 -f /var/log/supervisor/xray.out.log"
it "supervisord node: err log still used"
assert_contains "$(xray_log_err 2>&1)" "err line"

finish_suite
