#!/usr/bin/env bash
# netbird.sh: update/reinstall keep NetBird installed, errexit inside the
# menu/init/ansible wrappers, UFW status parsing, menu on EOF, key file, init.
# shellcheck disable=SC2034,SC2317
. "$(cd "$(dirname "$0")" && pwd)/lib/harness.sh"
SUITE_NAME="netbird"
NETBIRD_SCRIPT="${1:-$REPO_ROOT/netbird.sh}"

# Every top-level function of netbird.sh (they all close with "}" in column 0);
# the script body itself (set -e, traps, main) is not executed.
NB_FUNCS="$(awk '
    /^[a-z_]+\(\) \{$/ { inside = 1 }
    inside { print }
    inside && $0 == "}" { inside = 0 }
' "$NETBIRD_SCRIPT")"
eval "$NB_FUNCS"

# Globals the functions expect (mirrors the script header)
NETBIRD_INSTALL_URL="https://pkgs.netbird.io/install.sh"
NETBIRD_WG_PORT_DEFAULT=51820
GITHUB_LATEST_API="https://api.github.com/repos/netbirdio/netbird/releases/latest"
NETBIRD_CONFIG_DIRS=(/nonexistent/netbird)
APT_OPTS=(-o DPkg::Lock::Timeout=600)
PKG_LOCK_WAIT_TIMEOUT=600
ISOLATED_RC=0
RED='' GREEN='' YELLOW='' BLUE='' CYAN='' NC=''
SCRIPT_VERSION="test"

# --- sandbox with PATH stubs ------------------------------------------------

nb_setup() {
    SANDBOX="$(mktemp -d)"
    mkdir -p "$SANDBOX/bin"
    CALLS="$SANDBOX/calls.log"
    : > "$CALLS"
    export SANDBOX CALLS
    echo "0.30.0" > "$SANDBOX/version"

    # netbird binary template; "installing" copies it into bin/
    cat > "$SANDBOX/netbird.tmpl" <<'STUB'
#!/usr/bin/env bash
echo "netbird $*" >> "$CALLS"
case "$1" in
    version) cat "$SANDBOX/version" ;;
    status)
        [ -f "$SANDBOX/connected" ] || exit 1
        if [ "$2" = "--ipv4" ]; then echo "100.64.0.7"; else echo "Management: Connected"; fi
        ;;
    down) exit "${STUB_DOWN_EXIT:-0}" ;;
    up) touch "$SANDBOX/connected" ;;
esac
exit 0
STUB

    cat > "$SANDBOX/bin/apt-get" <<'STUB'
#!/usr/bin/env bash
echo "apt-get $*" >> "$CALLS"
case " $* " in
    *" remove "*)
        rm -f "$SANDBOX/bin/netbird" "$SANDBOX/pkg_installed"
        exit 0 ;;
    *" --only-upgrade "*)
        [ "${STUB_UPGRADE_EXIT:-0}" = 0 ] || exit "$STUB_UPGRADE_EXIT"
        echo "0.31.0" > "$SANDBOX/version"
        exit 0 ;;
    *" install "*) exit "${STUB_APT_INSTALL_EXIT:-0}" ;;
esac
exit 0
STUB

    cat > "$SANDBOX/bin/dpkg-query" <<'STUB'
#!/usr/bin/env bash
[ -f "$SANDBOX/pkg_installed" ] || exit 1
printf 'install ok installed'
STUB

    cat > "$SANDBOX/bin/dpkg" <<'STUB'
#!/usr/bin/env bash
exit 1
STUB

    # curl: GitHub API not used (get_latest_version is stubbed); the installer
    # download writes a fake install.sh unless STUB_CURL_FAIL is set
    cat > "$SANDBOX/bin/curl" <<'STUB'
#!/usr/bin/env bash
echo "curl $*" >> "$CALLS"
[ "$1" = "--help" ] && { echo " --retry-all-errors  Retry all errors"; exit 0; }
[ -n "${STUB_CURL_FAIL:-}" ] && exit 6
out=""; prev=""
for a in "$@"; do [ "$prev" = "-o" ] && out="$a"; prev="$a"; done
cat > "$out" <<'INST'
echo "installer $*" >> "$CALLS"
[ "${STUB_INSTALLER_EXIT:-0}" = 0 ] || exit "$STUB_INSTALLER_EXIT"
if [ "$1" = "--update" ]; then
    echo "0.31.0" > "$SANDBOX/version"
else
    cp "$SANDBOX/netbird.tmpl" "$SANDBOX/bin/netbird"; chmod +x "$SANDBOX/bin/netbird"
fi
INST
exit 0
STUB

    cat > "$SANDBOX/bin/ufw" <<'STUB'
#!/usr/bin/env bash
echo "ufw $*" >> "$CALLS"
[ "$1" = "status" ] && printf '%s\n' "${STUB_UFW_STATUS:-Status: inactive}"
exit 0
STUB

    for s in systemctl fuser pgrep; do
        printf '#!/usr/bin/env bash\necho "%s $*" >> "$CALLS"\nexit 1\n' "$s" > "$SANDBOX/bin/$s"
    done
    chmod +x "$SANDBOX/bin/"*

    # Hermetic PATH: only the stubs plus the basic tools the code needs, so a
    # real netbird/apt-get/ufw on the test host can never be reached
    mkdir -p "$SANDBOX/sys"
    local tool src
    for tool in bash env sh cat cp rm mkdir mktemp chmod touch grep tr find head sed date seq uname sleep clear; do
        src=$(type -P "$tool") && ln -s "$src" "$SANDBOX/sys/$tool"
    done
    ORIG_PATH="$PATH"
    PATH="$SANDBOX/bin:$SANDBOX/sys"
    hash -r

    # Script state defaults
    RUN_MODE=cli COMMAND="" QUIET_MODE=false FORCE_MODE=false ENABLE_SSH=false
    SKIP_FIREWALL=false PURGE_CONFIG=false SETUP_KEY="" SETUP_KEY_FILE="" KEY_FROM_ARG=false
    MANAGEMENT_URL="" HOSTNAME_NAME="" WG_PORT=0 LOG_FILE="" PACKAGE_MGR=apt OS=ubuntu
    unset STUB_DOWN_EXIT STUB_UPGRADE_EXIT STUB_APT_INSTALL_EXIT STUB_CURL_FAIL STUB_INSTALLER_EXIT STUB_UFW_STATUS
}

nb_teardown() {
    PATH="$ORIG_PATH"
    hash -r
    rm -rf "$SANDBOX"
}

# NetBird installed as a .deb (or as a bare binary with $1 = bin)
nb_install_fake() {
    cp "$SANDBOX/netbird.tmpl" "$SANDBOX/bin/netbird"
    chmod +x "$SANDBOX/bin/netbird"
    [ "${1:-deb}" = deb ] && touch "$SANDBOX/pkg_installed"
    touch "$SANDBOX/connected"
}

# Environment-touching helpers are not under test
check_root() { :; }
detect_os() { :; }
acquire_lock() { :; }
check_tun_device() { :; }
get_latest_version() { echo "0.31.0"; }
sleep() { :; }

# Run a command the way the script runs it: set -Eeuo pipefail + ERR trap.
# Prints the combined output, then "RC=<code>".
in_script() {
    (
        set -Eeuo pipefail
        trap 'error_handler $? $LINENO "$BASH_COMMAND"' ERR
        "$@"
    ) 2>&1
    echo "RC=$?"
}

echo "== $SUITE_NAME =="

# --- G1: bash hash table ----------------------------------------------------

nb_setup; nb_install_fake
netbird version >/dev/null      # hashes the path, like `netbird down` does
rm -f "$SANDBOX/bin/netbird"
it "is_netbird_installed ignores a stale hashed path after the binary is removed"
if is_netbird_installed; then fail "reported installed after removal"; else pass; fi
nb_teardown

nb_setup; nb_install_fake
it "remove_netbird_package succeeds after a real removal in the same shell"
remove_netbird_package_after_down() { netbird down >/dev/null; remove_netbird_package; }
assert_contains "$(in_script remove_netbird_package_after_down)" "RC=0"
nb_teardown

nb_setup; nb_install_fake; FORCE_MODE=true
it "a forced reinstall removes and reinstalls instead of exiting 4"
out=$(in_script install_netbird)
assert_contains "$out" "RC=0"
it "and NetBird is present afterwards"
assert_file_exists "$SANDBOX/bin/netbird"
nb_teardown

nb_setup; nb_install_fake bin; FORCE_MODE=true
it "a forced reinstall of a binary (non-package) install removes the binary and reinstalls"
out=$(in_script install_netbird)
assert_contains "$out" "RC=0"
it "and uninstalls the old service first"
assert_contains "$(cat "$CALLS")" "netbird service uninstall"
it "and NetBird is present afterwards"
assert_file_exists "$SANDBOX/bin/netbird"
FORCE_MODE=false
nb_teardown

# --- G2: update never removes the package -----------------------------------

nb_setup; nb_install_fake deb
out=$(in_script cmd_update)
it "update of a .deb install upgrades in place"
assert_contains "$(cat "$CALLS")" "--only-upgrade netbird"
it "and never removes the package"
assert_not_contains "$(cat "$CALLS")" "apt-get -o DPkg::Lock::Timeout=600 remove"
it "and reports the new version"
assert_contains "$out" "0.31.0"
it "and exits 0"
assert_contains "$out" "RC=0"
nb_teardown

nb_setup; nb_install_fake deb; export STUB_UPGRADE_EXIT=100
out=$(in_script cmd_update)
it "a failed apt upgrade exits 4"
assert_contains "$out" "RC=4"
it "and leaves NetBird installed"
assert_file_exists "$SANDBOX/bin/netbird"
it "and does not fall back to removing the package"
assert_not_contains "$(cat "$CALLS")" " remove "
nb_teardown

nb_setup; nb_install_fake deb
it "apt upgrade does not name netbird-ui when it is not installed"
in_script cmd_update >/dev/null
assert_not_contains "$(cat "$CALLS")" "netbird-ui"
nb_teardown

nb_setup; nb_install_fake deb
get_latest_version() { echo ""; }     # API unavailable
cat > "$SANDBOX/bin/apt-get" <<'STUB'
#!/usr/bin/env bash
echo "apt-get $*" >> "$CALLS"
exit 0
STUB
chmod +x "$SANDBOX/bin/apt-get"
out=$(in_script cmd_update)
it "an upgrade that leaves the version unchanged says so instead of 'updated'"
assert_contains "$out" "Версия не изменилась"
it "and does not claim an update"
assert_not_contains "$out" "NetBird обновлен до версии"
get_latest_version() { echo "0.31.0"; }
nb_teardown

nb_setup; nb_install_fake bin; export STUB_CURL_FAIL=1
out=$(in_script cmd_update)
it "binary install: an installer download failure exits 4"
assert_contains "$out" "RC=4"
it "and leaves NetBird installed and untouched"
assert_file_exists "$SANDBOX/bin/netbird"
it "and does not stop the daemon"
assert_not_contains "$(cat "$CALLS")" "netbird service stop"
nb_teardown

nb_setup; nb_install_fake bin
out=$(in_script cmd_update)
it "binary install: update runs the official installer with --update"
assert_contains "$(cat "$CALLS")" "installer --update"
it "with curl retries"
assert_contains "$(cat "$CALLS")" "--retry 5 --retry-delay 3 --retry-all-errors"
it "and keeps NetBird installed"
assert_file_exists "$SANDBOX/bin/netbird"
nb_teardown

nb_setup; nb_install_fake bin; export STUB_INSTALLER_EXIT=1
out=$(in_script cmd_update)
it "binary install: a failing installer exits 4 without removing NetBird"
assert_contains "$out" "RC=4"
assert_file_exists "$SANDBOX/bin/netbird"
nb_teardown

nb_setup; nb_install_fake deb; FORCE_MODE=true; export STUB_CURL_FAIL=1
out=$(in_script install_netbird)
it "forced reinstall: a download failure aborts before removing the package"
assert_contains "$out" "RC=4"
assert_file_exists "$SANDBOX/bin/netbird"
nb_teardown

nb_setup
parse_args init --key ABCDEFGH-ABCD-ABCD-ABCD-ABCDEFGHIJKL
it "init no longer implies --force"
assert_eq "$FORCE_MODE" "false"
parse_args_reset() { COMMAND=""; FORCE_MODE=false; }
parse_args_reset; parse_args init --force --key ABCDEFGH-ABCD-ABCD-ABCD-ABCDEFGHIJKL
it "init --force still forces a reinstall"
assert_eq "$FORCE_MODE" "true"
nb_teardown

nb_setup; nb_install_fake deb; QUIET_MODE=true; RUN_MODE=init; COMMAND=install
SETUP_KEY="ABCDEFGH-ABCD-ABCD-ABCD-ABCDEFGHIJKL"
out=$(in_script run_init_mode)
it "re-running init on a connected node succeeds"
assert_contains "$out" "OK: NetBird installed and connected"
it "without removing or reinstalling NetBird"
calls=$(cat "$CALLS")
assert_not_contains "$calls" "remove"
assert_not_contains "$calls" "installer"
nb_teardown

# --- G5: errexit inside the menu/init/ansible wrappers ----------------------

nb_setup
half_failing() { false; echo "after-false"; }
out=$( (
    set -Eeuo pipefail
    trap 'error_handler $? $LINENO "$BASH_COMMAND"' ERR
    run_isolated half_failing
    echo "ISOLATED_RC=$ISOLATED_RC"
    echo "caller-continues"
) 2>&1 )
it "run_isolated stops the command at the first failure (set -e is live)"
assert_not_contains "$out" "after-false"
it "reports a non-zero code"
assert_contains "$out" "ISOLATED_RC=1"
it "and the caller keeps running"
assert_contains "$out" "caller-continues"
nb_teardown

nb_setup; nb_install_fake deb; RUN_MODE=ansible; QUIET_MODE=true; COMMAND=disconnect
export STUB_DOWN_EXIT=1
out=$(in_script run_ansible_mode)
it "ansible disconnect reports FAILED when netbird down fails"
assert_contains "$out" "FAILED: Disconnect failed"
it "with a non-zero exit code"
assert_not_contains "$out" "RC=0"
it "and does not print OK"
assert_not_contains "$out" "OK: NetBird disconnected"
nb_teardown

nb_setup; RUN_MODE=init; QUIET_MODE=true; COMMAND=install
SETUP_KEY="ABCDEFGH-ABCD-ABCD-ABCD-ABCDEFGHIJKL"
rm -f "$SANDBOX/bin/curl"; hash -r   # forces the dependency install
export STUB_APT_INSTALL_EXIT=100
out=$(in_script run_init_mode)
it "init reports FAILED when installing dependencies fails"
assert_contains "$out" "FAILED: NetBird installation failed"
it "and does not go on to run the NetBird installer"
assert_not_contains "$(cat "$CALLS")" "installer"
nb_teardown

# --- G10: UFW status ---------------------------------------------------------

nb_setup; export STUB_UFW_STATUS="Status: inactive"
out=$(in_script check_firewall)
it "'Status: inactive' is not treated as an active UFW"
assert_contains "$out" "UFW не активен"
it "and no port is opened"
assert_not_contains "$(cat "$CALLS")" "ufw allow"
nb_teardown

nb_setup; export STUB_UFW_STATUS="Status: active"; QUIET_MODE=true
out=$(in_script check_firewall)
it "'Status: active' opens the WireGuard port"
assert_contains "$(cat "$CALLS")" "ufw allow 51820/udp"
nb_teardown

# --- G11: menu on EOF / without TERM ---------------------------------------

nb_setup
it "prompt_read returns non-zero on EOF and sets the default"
v=""; if prompt_read v "" "dflt" </dev/null; then r=0; else r=1; fi
assert_eq "$r:$v" "1:dflt"
it "prompt_read accepts a last line without a trailing newline"
v=""; if prompt_read v "" "" < <(printf 2); then r=0; else r=1; fi
assert_eq "$r:$v" "0:2"

# Watchdog: an endless menu loop would hang the suite
( unset TERM; in_script run_interactive_menu </dev/null > "$SANDBOX/menu.out" ) &
menu_pid=$!
for _ in $(seq 1 50); do kill -0 "$menu_pid" 2>/dev/null || break; command sleep 0.1; done
if kill -0 "$menu_pid" 2>/dev/null; then
    kill "$menu_pid" 2>/dev/null
    menu_hung=1
else
    menu_hung=0
fi
wait "$menu_pid" 2>/dev/null
it "menu </dev/null with TERM unset exits instead of looping forever"
assert_eq "$menu_hung" "0"
it "and exits cleanly"
assert_contains "$(cat "$SANDBOX/menu.out")" "RC=0"
nb_teardown

# --- G12: --setup-key-file ---------------------------------------------------

nb_setup
printf '\n  ABCDEFGH-ABCD-ABCD-ABCD-ABCDEFGHIJKL  \n' > "$SANDBOX/key"; chmod 600 "$SANDBOX/key"
COMMAND=""; parse_args install --setup-key-file "$SANDBOX/key"
COMMAND=""
it "--setup-key-file reads the key (first non-empty line, trimmed)"
assert_eq "$SETUP_KEY" "ABCDEFGH-ABCD-ABCD-ABCD-ABCDEFGHIJKL"
: > "$SANDBOX/empty"
out=$(in_script parse_args install --setup-key-file "$SANDBOX/empty")
it "an empty key file is rejected with exit 2"
assert_contains "$out" "RC=2"
assert_contains "$out" "пуст"
out=$(in_script parse_args install --setup-key-file "$SANDBOX/nope")
it "a missing key file is rejected with exit 2"
assert_contains "$out" "RC=2"
assert_contains "$out" "не найден"
it "--key together with --setup-key-file is rejected"
assert_contains "$(in_script parse_args install --key X --setup-key-file "$SANDBOX/key")" "RC=2"
chmod 644 "$SANDBOX/key"; COMMAND=""
it "a world-readable key file draws a warning"
assert_contains "$(in_script parse_args install --setup-key-file "$SANDBOX/key")" "chmod 600"
nb_teardown

# --- G13: quiet-mode logging, init subcommands -------------------------------

nb_setup; QUIET_MODE=true; LOG_FILE="$SANDBOX/nb.log"
print_info "info-line"; print_success "ok-line"; print_warning "warn-line"
it "--log records info/success/warnings in quiet mode"
log=$(cat "$LOG_FILE")
assert_contains "$log" "INFO: info-line"
assert_contains "$log" "OK: ok-line"
assert_contains "$log" "WARN: warn-line"
nb_teardown

nb_setup; nb_install_fake deb; RUN_MODE=init; QUIET_MODE=true; COMMAND=update
SETUP_KEY="ABCDEFGH-ABCD-ABCD-ABCD-ABCDEFGHIJKL"
out=$(in_script run_init_mode)
it "'init update' is rejected with exit 2 instead of running install"
assert_contains "$out" "RC=2"
assert_not_contains "$(cat "$CALLS")" "installer"
nb_teardown

finish_suite
