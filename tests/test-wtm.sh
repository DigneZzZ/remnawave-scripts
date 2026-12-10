#!/usr/bin/env bash
# wtm.sh (WARP & Tor manager): temporary DNS is always restored, the wg-quick
# profile always carries Table = off, Tor's UDP DNSPort is checked as UDP,
# account type parsing, install-all independence, confirmed/conservative
# removal, license handling. System commands are stubbed via PATH; every file
# path points into a per-run sandbox.
# shellcheck disable=SC2034,SC2317
. "$(cd "$(dirname "$0")" && pwd)/lib/harness.sh"
SUITE_NAME="wtm"
WTM_SCRIPT="${1:-$REPO_ROOT/wtm.sh}"

WTM_FUNCS="error_exit error ok warn info step confirm_action
    port_listeners listeners_on_addrs port_conflicting_listeners check_port_available
    port_listener_is_tor check_tor_ports check_port_listening tor_conf_port tor_dns_port
    host_has_ipv4_route temporary_dns_servers backup_dns setup_temporary_dns restore_dns
    arm_dns_restore_trap disarm_dns_restore_trap
    install_warp warp_prepare_profile generate_warp_xray_outbound generate_warp_sockopt_outbound
    warp_set_license warp_apply_license warp_account_status
    check_warp_status uninstall_tor remove_tor install_all_services"

# Extract whole functions by name. Heredoc bodies are skipped over so a JSON
# "}" in column 0 does not end the function early.
eval "$(awk -v list=" $(echo $WTM_FUNCS) " '
    !inside && /^[a-z_0-9]+\(\) \{$/ {
        n = $0; sub(/\(\).*/, "", n)
        if (index(list, " " n " ")) inside = 1
    }
    !inside { next }
    hd { print; if ($0 == "EOF") hd = 0; next }
    /<<.?EOF.?$/ { hd = 1 }
    { print }
    $0 == "}" { inside = 0 }
' "$WTM_SCRIPT")"

for f in $WTM_FUNCS; do
    declare -F "$f" >/dev/null || { echo "FATAL: $f not found in $WTM_SCRIPT" >&2; exit 1; }
done

# --- sandbox + stubs ----------------------------------------------------------

new_sandbox() {
    [ -n "${SANDBOX:-}" ] && rm -rf "$SANDBOX"
    SANDBOX="$(mktemp -d)"
    mkdir -p "$SANDBOX/bin" "$SANDBOX/etc/wireguard" "$SANDBOX/etc/tor" \
             "$SANDBOX/var/lib/tor" "$SANDBOX/var/log/tor" "$SANDBOX/usr/bin"
    export SANDBOX
    export SYSTEMCTL_LOG="$SANDBOX/systemctl.log" APT_LOG="$SANDBOX/apt.log"
    : > "$SYSTEMCTL_LOG"; : > "$APT_LOG"

    RESOLV_CONF="$SANDBOX/etc/resolv.conf"
    RESOLV_CONF_BACKUP="$SANDBOX/etc/resolv.conf.wtm-backup"
    RESOLVED_DROPIN_DIR="$SANDBOX/etc/systemd/resolved.conf.d"
    RESOLVED_TEMP_DROPIN="$RESOLVED_DROPIN_DIR/wtm-temp-dns.conf"
    WTM_TEMP_DNS_MODE=""
    WARP_CONFIG_FILE="$SANDBOX/etc/wireguard/warp.conf"
    WARP_ACCOUNT_FILE="$SANDBOX/etc/wireguard/wgcf-account.toml"
    WARP_XRAY_FILE="$SANDBOX/etc/wireguard/warp-xray-outbound.json"
    WARP_SOCKOPT_FILE="$SANDBOX/etc/wireguard/warp-sockopt-outbound.json"
    WARP_SERVICE="wg-quick@warp"
    WGCF_BIN="$SANDBOX/usr/bin/wgcf"
    TOR_CONFIG_DIR="$SANDBOX/etc/tor"
    TOR_CONFIG_FILE="$TOR_CONFIG_DIR/torrc"
    TOR_DATA_DIR="$SANDBOX/var/lib/tor"
    TOR_LOG_DIR="$SANDBOX/var/log/tor"
    TOR_WATCHDOG_LOG="$SANDBOX/tor-watchdog.log"
    TOR_CIRCUIT_CACHE="$SANDBOX/tor-circuit.cache"
    OS="test" ARCH="amd64" FORCE_INSTALL="" WARP_LICENSE_KEY="" TOR_DNS_PORT=""
    ASSUME_YES=false PURGE_MODE=false

    export STUB_RESOLVED_ACTIVE=0 STUB_CURL_MODE=fail STUB_NO_IPV4=0 STUB_WARP_LINK=0
    export STUB_SS_TCP="" STUB_SS_UDP="" STUB_WGCF_STATUS=""

    cat > "$SANDBOX/bin/systemctl" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$SYSTEMCTL_LOG"
case "$*" in
    *"is-active"*systemd-resolved*) [ "$STUB_RESOLVED_ACTIVE" = 1 ]; exit ;;
    *"is-active"*) exit 3 ;;
esac
exit 0
STUB
    cat > "$SANDBOX/bin/curl" <<'STUB'
#!/usr/bin/env bash
[ "$STUB_CURL_MODE" = fail ] && exit 22
out=""; prev=""
for a in "$@"; do [ "$prev" = "-o" ] && out="$a"; prev="$a"; done
case "$*" in
    *api.github.com*) echo '"tag_name": "v2.2.22",' ;;
esac
[ -n "$out" ] && printf '#!/bin/sh\nexit 0\n' > "$out"
exit 0
STUB
    cat > "$SANDBOX/bin/wgcf" <<'STUB'
#!/usr/bin/env bash
case "$1" in
    register)
        printf "access_token = 'tok'\ndevice_id = 'dev'\nprivate_key = 'priv'\n" > wgcf-account.toml ;;
    generate)
        cat > wgcf-profile.conf <<'EOF'
[Interface]
PrivateKey = cHJpdmF0ZWtleQ==
Address = 172.16.0.2/32, 2606:4700:110:8a36::2/128
DNS = 1.1.1.1, 1.0.0.1
MTU = 1280
[Peer]
PublicKey = bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo=
AllowedIPs = 0.0.0.0/0, ::/0
Endpoint = engage.cloudflareclient.com:2408
EOF
        ;;
    status) printf '%b' "$STUB_WGCF_STATUS" >&2 ;;
esac
exit 0
STUB
    cat > "$SANDBOX/bin/timeout" <<'STUB'
#!/usr/bin/env bash
# never let a test touch a real socket through `timeout 1 bash -c /dev/tcp`
[ "$2" = "bash" ] && exit 1
shift; exec "$@"
STUB
    cat > "$SANDBOX/bin/ip" <<'STUB'
#!/usr/bin/env bash
case "$*" in
    "-4 route show default") [ "$STUB_NO_IPV4" = 1 ] || echo "default via 192.0.2.1 dev eth0" ;;
    "link show warp")
        [ "$STUB_WARP_LINK" = 1 ] || exit 1
        echo "4: warp: <POINTOPOINT,NOARP,UP,LOWER_UP> mtu 1280 qdisc noqueue state UNKNOWN" ;;
esac
exit 0
STUB
    cat > "$SANDBOX/bin/ss" <<'STUB'
#!/usr/bin/env bash
echo "State  Recv-Q Send-Q Local Address:Port Peer Address:Port Process"
case "$1" in
    -t*) printf '%b' "$STUB_SS_TCP" ;;
    -u*) printf '%b' "$STUB_SS_UDP" ;;
esac
STUB
    for c in apt rpm yum dnf; do
        printf '#!/usr/bin/env bash\necho "%s $*" >> "$APT_LOG"\n' "$c" > "$SANDBOX/bin/$c"
    done
    chmod +x "$SANDBOX/bin/"*
    PATH="$SANDBOX/bin:$ORIG_PATH"
}
ORIG_PATH="$PATH"
trap '[ -n "${SANDBOX:-}" ] && rm -rf "$SANDBOX"' EXIT

# Helpers install_warp reaches that are out of scope here.
compute_warp_reserved() { echo "0, 0, 0"; }
check_ipv6_support() { [ "${STUB_IPV6:-1}" = 1 ]; }
install_warp_watchdog() { :; }
verify_warp_connection() { [ "${STUB_WARP_TRACE_OK:-1}" = 1 ]; }
warp_validate_license() { return 0; }
sleep() { :; }

echo "== $SUITE_NAME =="

# --- W1: DNS is restored when the install dies early -------------------------

new_sandbox
echo "nameserver 10.9.8.7" > "$RESOLV_CONF"
cp "$RESOLV_CONF" "$SANDBOX/orig-resolv"
( install_warp ) >"$SANDBOX/out" 2>&1; rc=$?
it "GitHub API failure aborts the install"
assert_rc "$rc" 1
it "…and puts the original resolv.conf back"
assert_files_identical "$RESOLV_CONF" "$SANDBOX/orig-resolv"
it "…and leaves no wtm DNS backup behind"
assert_file_missing "$RESOLV_CONF_BACKUP"

new_sandbox
STUB_RESOLVED_ACTIVE=1
echo "nameserver 127.0.0.53" > "$RESOLV_CONF"
( install_warp ) >/dev/null 2>&1
it "with systemd-resolved the temporary drop-in is removed on failure"
assert_file_missing "$RESOLVED_TEMP_DROPIN"
it "…and resolved is restarted again to drop it"
assert_eq "$(grep -c 'restart systemd-resolved' "$SYSTEMCTL_LOG")" "2"

new_sandbox
echo "nameserver 10.9.8.7" > "$RESOLV_CONF"
cp "$RESOLV_CONF" "$SANDBOX/orig-resolv"
it "an interrupted run (TERM) restores DNS through the trap"
( arm_dns_restore_trap; setup_temporary_dns >/dev/null; kill -TERM $BASHPID ) >/dev/null 2>&1
assert_files_identical "$RESOLV_CONF" "$SANDBOX/orig-resolv"

new_sandbox
STUB_NO_IPV4=1
echo "nameserver 2001:db8::53" > "$RESOLV_CONF"
setup_temporary_dns >/dev/null
it "an IPv6-only host gets IPv6 resolvers first"
assert_eq "$(head -1 "$RESOLV_CONF")" "nameserver 2606:4700:4700::1111"
it "…and at most three nameserver lines (glibc reads only three)"
assert_eq "$(grep -c '^nameserver' "$RESOLV_CONF")" "3"
restore_dns >/dev/null
it "…and the original resolver comes back afterwards"
assert_eq "$(cat "$RESOLV_CONF")" "nameserver 2001:db8::53"

new_sandbox
setup_temporary_dns >/dev/null
it "a dual-stack host keeps IPv4 resolvers first"
assert_eq "$(head -1 "$RESOLV_CONF")" "nameserver 1.1.1.1"
restore_dns >/dev/null

# --- full happy path: DNS restored, Table = off, restart (W1/W3/W4/W5) --------

new_sandbox
STUB_CURL_MODE=ok
echo "nameserver 10.9.8.7" > "$RESOLV_CONF"
cp "$RESOLV_CONF" "$SANDBOX/orig-resolv"
out=$( install_warp 2>&1; echo "TRAP[$(trap -p EXIT)]" )
it "a successful install restores DNS"
assert_files_identical "$RESOLV_CONF" "$SANDBOX/orig-resolv"
it "…and disarms the DNS trap afterwards"
assert_contains "$out" "TRAP[]"
it "the installed profile has Table = off"
assert_contains "$(cat "$WARP_CONFIG_FILE" 2>/dev/null)" "Table = off"
it "…placed under [Interface]"
assert_eq "$(awk '/^\[/{s=$0} /^Table = off$/{print s}' "$WARP_CONFIG_FILE")" "[Interface]"
it "…with a loose rp_filter PostUp that cannot fail wg-quick"
assert_contains "$(cat "$WARP_CONFIG_FILE")" "PostUp = sysctl -q -w net.ipv4.conf.%i.rp_filter=2 || true"
it "…and without the DNS line"
assert_not_contains "$(cat "$WARP_CONFIG_FILE")" "DNS ="
it "the service is restarted, not just enable --now (reinstall picks up the new key)"
assert_contains "$(cat "$SYSTEMCTL_LOG")" "restart wg-quick@warp"
it "the account record is 0600"
assert_eq "$(ls -l "$WARP_ACCOUNT_FILE" | cut -c1-10)" "-rw-------"
it "the native Xray snippet (private key) is 0600"
assert_eq "$(ls -l "$WARP_XRAY_FILE" | cut -c1-10)" "-rw-------"

# --- W2: DNS backup is wtm-owned, fresh and removed --------------------------

new_sandbox
echo "nameserver 10.1.1.1" > "$RESOLV_CONF"
echo "FOREIGN" > "$SANDBOX/etc/resolv.conf.backup"
echo "nameserver 9.9.9.9 # stale" > "$RESOLV_CONF_BACKUP"
setup_temporary_dns >/dev/null
it "a stale wtm backup is overwritten with the current resolv.conf"
assert_eq "$(cat "$RESOLV_CONF_BACKUP")" "nameserver 10.1.1.1"
restore_dns >/dev/null
it "restore uses the fresh backup, not the stale one"
assert_eq "$(cat "$RESOLV_CONF")" "nameserver 10.1.1.1"
it "the backup is deleted after restoring"
assert_file_missing "$RESOLV_CONF_BACKUP"
it "a foreign /etc/resolv.conf.backup is never touched"
assert_eq "$(cat "$SANDBOX/etc/resolv.conf.backup")" "FOREIGN"

new_sandbox
STUB_RESOLVED_ACTIVE=1
echo "stale" > "$RESOLV_CONF_BACKUP"
setup_temporary_dns >/dev/null; restore_dns >/dev/null
it "with systemd-resolved a leftover wtm backup is deleted too"
assert_file_missing "$RESOLV_CONF_BACKUP"
it "restore_dns is a no-op when no temporary DNS is active"
: > "$SYSTEMCTL_LOG"; restore_dns >/dev/null
assert_eq "$(cat "$SYSTEMCTL_LOG")" ""

# --- W4: Table = off is enforced and verified ---------------------------------

new_sandbox
p="$SANDBOX/p.conf"
printf '[Interface]\nPrivateKey = x\nAddress = 172.16.0.2/32\n[Peer]\nEndpoint = e:2408\n' > "$p"
warp_prepare_profile "$p"; rc=$?
it "a profile without MTU still gets Table = off"
assert_rc "$rc" 0
it "…exactly once"
assert_eq "$(grep -c '^Table = off$' "$p")" "1"
it "…and keepalive after Endpoint"
assert_contains "$(cat "$p")" "PersistentKeepalive = 25"

printf '[Interface]\nTable = auto\nMTU = 1280\n[Peer]\nEndpoint = e:2408\n' > "$p"
warp_prepare_profile "$p"
it "an existing Table = auto is replaced, not left to win"
assert_not_contains "$(cat "$p")" "Table = auto"

printf 'garbage\n' > "$p"
warp_prepare_profile "$p"; rc=$?
it "a profile without [Interface] is rejected"
assert_rc "$rc" 1

# --- W7: Tor DNSPort is UDP, addresses match whole ----------------------------

new_sandbox
STUB_SS_UDP='UNCONN 0 0 127.0.0.53%lo:53 0.0.0.0:* users:(("systemd-resolve",pid=1,fd=13))\n'
it "systemd-resolved on 127.0.0.53:53 does not block a Tor DNSPort on 127.0.0.1:53"
TOR_DNS_PORT=53 check_tor_ports >/dev/null 2>&1; assert_rc "$?" 0

STUB_SS_UDP='UNCONN 0 0 0.0.0.0:53 0.0.0.0:* users:(("dnsmasq",pid=9,fd=4))\n'
it "a wildcard UDP listener on 53 does block it"
TOR_DNS_PORT=53 check_tor_ports >/dev/null 2>&1; assert_rc "$?" 1

STUB_SS_UDP=""
STUB_SS_TCP='LISTEN 0 4096 0.0.0.0:5353 0.0.0.0:* users:(("other",pid=9,fd=4))\n'
it "a TCP listener does not count against the UDP DNSPort"
TOR_DNS_PORT=5353 check_tor_ports >/dev/null 2>&1; assert_rc "$?" 0
it "…and a TCP listener does not make the DNSPort look up"
check_port_listening 5353 127.0.0.1 udp; assert_rc "$?" 1

STUB_SS_TCP=""
STUB_SS_UDP='UNCONN 0 0 127.0.0.1:5353 0.0.0.0:* users:(("tor",pid=7,fd=9))\n'
it "a Tor DNSPort listening on UDP is reported as up"
check_port_listening 5353 127.0.0.1 udp; assert_rc "$?" 0
it "a reinstall reuses the port Tor itself holds"
out=$(TOR_DNS_PORT=5353 check_tor_ports 2>&1); rc=$?
assert_rc "$rc" 0
it "…saying so"
assert_contains "$out" "held by the running Tor"

STUB_SS_UDP=""
STUB_SS_TCP='LISTEN 0 4096 127.0.0.1:19050 0.0.0.0:* users:(("x",pid=1,fd=1))\n'
it "port 9050 is not confused with 19050"
check_port_available 9050; assert_rc "$?" 0

# --- W8: account type ---------------------------------------------------------

new_sandbox
echo "x" > "$WARP_ACCOUNT_FILE"
acct() { STUB_WGCF_STATUS="$1" warp_account_status "$WARP_ACCOUNT_FILE"; }
it "'limited' (WARP+ with a quota) is WARP+, not Free"
assert_eq "$(acct '| Account type | limited |\n')" "WARP+"
it "'unlimited' is WARP+"
assert_eq "$(acct '| Account type | unlimited |\n')" "WARP+"
it "'free' is Free"
assert_eq "$(acct '| Account type | free |\n| Premium data | 0 B |\n')" "Free"
it "a colon-separated line on stderr is parsed too"
assert_eq "$(acct 'Account type: team\n')" "WARP+"
it "no Account type line is unknown"
assert_eq "$(acct 'something went wrong\n')" "unknown"

# --- W9: sockopt snippet domainStrategy ---------------------------------------

new_sandbox
STUB_IPV6=0 generate_warp_sockopt_outbound
it "IPv6 unavailable → UseIPv4"
assert_contains "$(cat "$WARP_SOCKOPT_FILE")" '"domainStrategy": "UseIPv4"'
STUB_IPV6=1 generate_warp_sockopt_outbound
it "IPv6 available → UseIP"
assert_contains "$(cat "$WARP_SOCKOPT_FILE")" '"domainStrategy": "UseIP"'

# --- W10: install-all installs Tor even when WARP is already there ------------

new_sandbox
install_warp_client() { echo "warp force=${FORCE_INSTALL:-}" >> "$SANDBOX/calls"; return 1; }
install_tor_complete() { echo "tor force=${FORCE_INSTALL:-}" >> "$SANDBOX/calls"; return 0; }
install_all_services; rc=$?
it "Tor is installed although WARP returned 'already installed'"
assert_contains "$(cat "$SANDBOX/calls")" "tor force="
it "…and the overall status still reports the WARP failure"
assert_rc "$rc" 1
: > "$SANDBOX/calls"
FORCE_INSTALL=true install_all_services
it "install-all-force passes --force to both"
assert_eq "$(cat "$SANDBOX/calls")" "warp force=true
tor force=true"

# --- W6: removals are confirmed and keep Tor's data ---------------------------

new_sandbox
print_banner() { :; }
remove_tor_watchdog() { :; }
remove_tor_dropin() { :; }
tor_all_units() { echo tor.service; }
tor_override_path() { :; }
tor_unit_reset() { :; }
detect_os() { :; }
OS=debian
uninstall_tor() { echo called > "$SANDBOX/uninstalled"; }
remove_tor </dev/null >/dev/null 2>&1; rc=$?
it "remove-tor without a terminal and without --yes refuses"
assert_rc "$rc" 1
it "…and does not uninstall"
assert_file_missing "$SANDBOX/uninstalled"
remove_tor <<< "n" >/dev/null 2>&1
it "piped input is not taken as consent"
assert_file_missing "$SANDBOX/uninstalled"
ASSUME_YES=true remove_tor </dev/null >/dev/null 2>&1
it "--yes skips the question"
assert_file_exists "$SANDBOX/uninstalled"

# reload the real uninstall_tor
eval "$(awk '/^uninstall_tor\(\) \{$/ {i=1} i {print} i && $0 == "}" {i=0}' "$WTM_SCRIPT")"
new_sandbox
OS=debian
echo "SocksPort 9050" > "$TOR_CONFIG_FILE"
echo "old" > "$TOR_CONFIG_FILE.backup.20250101-000000"
echo "secret" > "$TOR_DATA_DIR/hs_ed25519_secret_key"
uninstall_tor >/dev/null 2>&1
it "a plain uninstall keeps /var/lib/tor (onion keys)"
assert_file_exists "$TOR_DATA_DIR/hs_ed25519_secret_key"
it "…keeps the torrc backups"
assert_file_exists "$TOR_CONFIG_FILE.backup.20250101-000000"
it "…moves the live torrc aside so status reads not installed"
assert_file_missing "$TOR_CONFIG_FILE"
it "…and does not apt --purge"
assert_not_contains "$(cat "$APT_LOG")" "--purge"

new_sandbox
OS=debian PURGE_MODE=true
echo "secret" > "$TOR_DATA_DIR/hs_ed25519_secret_key"
uninstall_tor >/dev/null 2>&1
it "--purge deletes the data directory"
assert_file_missing "$TOR_DATA_DIR"
it "…and purges the package"
assert_contains "$(cat "$APT_LOG")" "--purge"

# --- W13: degraded WARP -------------------------------------------------------

new_sandbox
echo "[Interface]" > "$WARP_CONFIG_FILE"
STUB_WARP_LINK=1
it "interface up but trace failing is 'degraded', not 'installed'"
assert_eq "$(STUB_WARP_TRACE_OK=0 check_warp_status)" "degraded"
it "interface up and trace ok is 'running'"
assert_eq "$(STUB_WARP_TRACE_OK=1 check_warp_status)" "running"
STUB_WARP_LINK=0
it "interface down and unit inactive is 'installed'"
assert_eq "$(check_warp_status)" "installed"

# --- W14: license key handling ------------------------------------------------

new_sandbox
acc="$SANDBOX/acc.toml"
printf "private_key = 'p'\nlicense_key = 'OLD'\n" > "$acc"
cp "$acc" "$SANDBOX/acc.orig"
warp_set_license "$acc" 'a|b&c\d' >/dev/null 2>&1; rc=$?
it "a key with sed/TOML metacharacters is refused"
assert_rc "$rc" 1
it "…and the account file is untouched"
assert_files_identical "$acc" "$SANDBOX/acc.orig"
warp_set_license "$acc" "AAAA1111-BBBB2222-CCCC3333"
it "a valid key replaces the existing license_key line"
assert_eq "$(grep -c license_key "$acc")" "1"
it "…with the new value"
assert_contains "$(cat "$acc")" "license_key = 'AAAA1111-BBBB2222-CCCC3333'"
cp "$SANDBOX/acc.orig" "$acc"
warp_wgcf_update() { return 1; }
warp_apply_license "$acc" "AAAA1111-BBBB2222-CCCC3333" >/dev/null 2>&1; rc=$?
it "a key Cloudflare rejects fails the apply"
assert_rc "$rc" 1
it "…and rolls the account record back"
assert_files_identical "$acc" "$SANDBOX/acc.orig"
warp_wgcf_update() { return 0; }
warp_apply_license "$acc" "AAAA1111-BBBB2222-CCCC3333" >/dev/null 2>&1
it "an accepted key stays written"
assert_contains "$(cat "$acc")" "AAAA1111-BBBB2222-CCCC3333"

finish_suite
