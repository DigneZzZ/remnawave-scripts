#!/usr/bin/env bash
# `<command> --help` only prints help (it used to run the command: `down --help`
# stopped the panel), plus the UFW "inactive" check in the Caddy installer.
# shellcheck disable=SC2034
. "$(cd "$(dirname "$0")" && pwd)/lib/harness.sh"
SUITE_NAME="cli-help"

echo "== $SUITE_NAME =="

# --- end to end: run the real script with docker/curl stubbed ---------------
# Every docker call lands in $DOCKER_LOG, so a command that actually ran
# (compose down, compose up, pull, ...) is visible there.
run_cli() {
    : > "$DOCKER_LOG"
    # No stdin, a no-op editor and a 20s cap: a regression (a command that
    # really runs, e.g. a menu loop) must fail the test, not hang it.
    local pid watcher rc
    EDITOR=true VISUAL=true bash "$SCRIPT_UNDER_TEST" "$@" < /dev/null > "$SANDBOX/cli.out" 2>&1 &
    pid=$!
    ( sleep 20; kill -9 "$pid" ) > /dev/null 2>&1 &
    watcher=$!
    wait "$pid"; rc=$?
    kill "$watcher" 2>/dev/null
    cat "$SANDBOX/cli.out"
    return "$rc"
}

setup_sandbox
for args in "down --help" "down -h" "install --help" "install --name mypanel --help" \
            "uninstall --help" "update --help" "restart --help" "up --help" \
            "upgrade-postgres --help" "caddy install --help" "caddy reset-user -h" \
            "caddy edit --help" "caddy logs --help" "caddy --help" \
            "status --help" "edit-env --help" "logs --help"; do
    # shellcheck disable=SC2086
    out=$(run_cli $args); rc=$?
    it "'$args' exits 0"
    assert_rc "$rc" 0
    it "'$args' prints help"
    case "$out" in
        *Usage*|*"Caddy Management Commands"*) pass ;;
        *) fail "no help text" "$(printf '%s' "$out" | head -c 400)" ;;
    esac
    it "'$args' does not touch docker"
    assert_eq "$(cat "$DOCKER_LOG")" ""
done

it "'down --help' names the down command"
assert_contains "$(run_cli down --help)" "down"
it "'up --help' documents --no-logs"
assert_contains "$(run_cli up --help)" "--no-logs"
it "'caddy edit --help' shows the caddy help, not 'Unknown command'"
out=$(run_cli caddy edit --help)
if [[ "$out" == *"Caddy Management Commands"* ]] && [[ "$out" != *"Unknown command"* ]]; then pass; else fail "wrong help" "$(printf '%s' "$out" | head -c 400)"; fi
it "'help caddy' documents the caddy actions"
out=$(run_cli help caddy)
if [[ "$out" == *"caddy [action]"* ]] && [[ "$out" != *"Unknown command"* ]]; then pass; else fail "wrong help" "$(printf '%s' "$out" | head -c 400)"; fi

# --- --name validation ---------------------------------------------------------
for bad in 1234 007 Panel "a.b"; do
    it "'install --name $bad' is refused before anything runs"
    out=$(run_cli install --name "$bad"); rc=$?
    if [ "$rc" -eq 1 ] && [[ "$out" == *"--name must"* ]] && [ -z "$(cat "$DOCKER_LOG")" ]; then pass; else fail "rc=$rc" "$(printf '%s' "$out" | head -c 300)"; fi
done
it "a name with digits and a letter is accepted ('install --name panel2 --help')"
assert_rc "$(run_cli install --name panel2 --help >/dev/null; echo $?)" 0
it "an all-digit name is also refused by install-script"
run_cli install-script --name 1234 >/dev/null; assert_rc "$?" 1
teardown_sandbox

# --- routing rules -----------------------------------------------------------
load_blocks "cli-help-dispatch"
command_help() { echo "HELP:$1"; }
caddy_command() { echo "CADDY:$1"; }

it "a command without --help is dispatched normally"
cli_route_help down >/dev/null; assert_rc "$?" 1
it "-n is not mistaken for help (it is forwarded to up)"
cli_route_help up -n >/dev/null; assert_rc "$?" 1
it "--help anywhere after the command is honoured"
assert_eq "$(cli_route_help install --dev --help)" "HELP:install"
it "caddy subcommands route to the caddy help screen"
assert_eq "$(cli_route_help caddy install --help)" "CADDY:help"
it "'caddy edit --help' routes to the caddy help screen"
assert_eq "$(cli_route_help caddy edit --help)" "CADDY:help"
for own in backup restore schedule install-subpage install-subpage-standalone; do
    it "'$own --help' is left to the command's own help"
    cli_route_help "$own" --help >/dev/null; assert_rc "$?" 1
done

it "up and restart receive their arguments (-n / --no-logs)"
assert_eq "$(grep -cE '^ +(up|restart)_command "\$@"$' "$SCRIPT_UNDER_TEST")" "2"

# --- UFW: "Status: inactive" is not an active firewall ----------------------
eval "$(awk '
    /^check_firewall_ports\(\) \{$/ { inside = 1 }
    inside { print }
    inside && $0 == "}" { inside = 0 }
' "$SCRIPT_UNDER_TEST")"

setup_sandbox
cat > "$SANDBOX/bin/ufw" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$UFW_OUTPUT"
STUB
chmod +x "$SANDBOX/bin/ufw"
cat > "$SANDBOX/bin/firewall-cmd" <<'STUB'
#!/usr/bin/env bash
echo "not running"
STUB
chmod +x "$SANDBOX/bin/firewall-cmd"

it "an inactive UFW is not reported as blocking 80/443"
UFW_OUTPUT="Status: inactive" check_firewall_ports > "$SANDBOX/out" 2>&1
assert_rc "$?" 0
it "and no 'ufw allow' advice is printed"
assert_not_contains "$(cat "$SANDBOX/out")" "ufw allow"

it "an active UFW without 80/443 rules is still reported"
UFW_OUTPUT=$'Status: active\n\nTo                         Action      From\n22/tcp                     ALLOW       Anywhere'
UFW_OUTPUT="$UFW_OUTPUT" check_firewall_ports > "$SANDBOX/out" 2>&1
assert_rc "$?" 1

it "an active UFW with 80 and 443 open passes"
UFW_OUTPUT=$'Status: active\n\nTo                         Action      From\n80/tcp                     ALLOW       Anywhere\n443/tcp                    ALLOW       Anywhere'
UFW_OUTPUT="$UFW_OUTPUT" check_firewall_ports > "$SANDBOX/out" 2>&1
assert_rc "$?" 0
teardown_sandbox

finish_suite
