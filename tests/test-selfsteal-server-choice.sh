#!/usr/bin/env bash
# Installer asks Caddy or Nginx when no --caddy/--nginx flag was given (#57).
# shellcheck disable=SC2034
. "$(cd "$(dirname "$0")" && pwd)/lib/harness.sh"
SUITE_NAME="selfsteal-server-choice"
SELFSTEAL_SCRIPT="${1:-$REPO_ROOT/selfsteal.sh}"

eval "$(awk '
    /^(init_web_server_config|detect_existing_installation|installed_web_server_exists|stdin_is_terminal|select_web_server_interactive)\(\) \{$/ { inside = 1 }
    inside { print }
    inside && $0 == "}" { inside = 0 }
' "$SELFSTEAL_SCRIPT")"

WHITE="" GRAY="" GREEN="" YELLOW="" RED="" CYAN="" BLUE="" NC=""
INSTALLED=""     # "", caddy or nginx
TTY=true

installed_web_server_exists() { [ -n "$INSTALLED" ]; }
detect_existing_installation() { WEB_SERVER="$INSTALLED"; init_web_server_config; }
stdin_is_terminal() { [ "$TTY" = true ]; }

reset_state() {
    WEB_SERVER="caddy"; WEB_SERVER_EXPLICIT=false; FORCE_MODE=false
    USE_SOCKET=true; INSTALLED=""; TTY=true
    init_web_server_config
}

# Runs the selector with $1 as typed input; prints "<server> <app_dir>" last.
choose() {
    select_web_server_interactive <<< "$1"
    echo "RESULT $WEB_SERVER $APP_DIR"
}

echo "== $SUITE_NAME =="

reset_state
it "Enter keeps Caddy as the default"
assert_contains "$(choose '')" "RESULT caddy /opt/caddy"

reset_state
it "option 1 selects Caddy"
assert_contains "$(choose 1)" "RESULT caddy /opt/caddy"

reset_state
it "option 2 selects Nginx and switches its paths"
assert_contains "$(choose 2)" "RESULT nginx /opt/nginx-selfsteal"

reset_state
it "invalid input asks again"
out=$(choose $'7\n2')
assert_contains "$out" "Enter 1 or 2"
it "the retried answer is used"
assert_contains "$out" "RESULT nginx"

reset_state
it "the prompt labels Nginx as Unix socket by default"
assert_contains "$(choose 2)" "Nginx (Unix socket"

reset_state; USE_SOCKET=false
it "the prompt labels Nginx as TCP with --tcp"
assert_contains "$(choose 2)" "Nginx (TCP"

reset_state; WEB_SERVER="nginx"; WEB_SERVER_EXPLICIT=true; init_web_server_config
it "an explicit --nginx flag skips the prompt"
out=$(choose 1)
assert_not_contains "$out" "Select web server"
it "and keeps Nginx"
assert_contains "$out" "RESULT nginx"

reset_state; WEB_SERVER_EXPLICIT=true
it "an explicit --caddy flag skips the prompt"
assert_not_contains "$(choose 2)" "Select web server"

reset_state; FORCE_MODE=true
it "--force without a server flag keeps Caddy and does not ask"
out=$(choose 2)
assert_not_contains "$out" "Select web server"
it "and stays on Caddy"
assert_contains "$out" "RESULT caddy"

reset_state; TTY=false
it "a non-interactive run keeps Caddy and does not ask"
out=$(choose 2)
assert_not_contains "$out" "Select web server"
it "and stays on Caddy"
assert_contains "$out" "RESULT caddy"

reset_state; INSTALLED="nginx"
it "an existing Nginx install is kept as the target instead of asking"
out=$(choose 1)
assert_not_contains "$out" "Select web server"
it "so a bare install never offers to replace Nginx with Caddy"
assert_contains "$out" "RESULT nginx /opt/nginx-selfsteal"

reset_state
select_web_server_interactive <<< 2 >/dev/null
it "the answer is not treated as a flag, so a cancelled install asks again"
assert_contains "$(choose 1)" "Select web server"

finish_suite
