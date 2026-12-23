#!/usr/bin/env bash
# selfsteal Nginx certificates (#59): HTTP-01 first, TLS-ALPN-01 as fallback,
# a safe temporary 443 redirect, the cron wrapper, renewal migration and the
# error report. acme.sh, iptables, ss, dig, ip, docker, curl, crontab and
# flock are stubs driven by STUB_* variables; nothing on the host is touched.
# shellcheck disable=SC2034,SC2016
. "$(cd "$(dirname "$0")" && pwd)/lib/harness.sh"
SUITE_NAME="selfsteal-acme"
SELFSTEAL_SCRIPT="${1:-$REPO_ROOT/selfsteal.sh}"
# ACME_SH_REAL=/path/to/acme.sh runs every --install-cert through the real
# acme.sh (offline, HOME and --home inside the sandbox) instead of the stub.
export ACME_SH_REAL="${ACME_SH_REAL:-}"

# Every top-level function plus the ACME_* settings. Heredoc bodies are
# skipped while looking for the closing brace (the cron wrapper template has
# its own functions).
eval "$(awk '
    function heredoc_start(line,   t) {
        if (match(line, /(^|[^<])<<-?[ \t]*["\047]?[A-Za-z_][A-Za-z0-9_]*["\047]?/)) {
            t = substr(line, RSTART, RLENGTH)
            sub(/^[^<]*<<-?[ \t]*/, "", t)
            gsub(/["\047]/, "", t)
            return t
        }
        return ""
    }
    hd != "" { if (inside) print; if ($0 == hd) hd = ""; next }
    !inside && /^ACME_[A-Z_]*=/ { print; next }
    !inside && /^SCRIPT_VERSION=/ { print; next }
    !inside && /^[A-Za-z_][A-Za-z0-9_]*\(\) \{$/ { inside = 1 }
    { hd = heredoc_start($0) }
    inside { print; if ($0 == "}") inside = 0 }
' "$SELFSTEAL_SCRIPT")"

WHITE="" GRAY="" GREEN="" YELLOW="" RED="" CYAN="" BLUE="" NC=""
LOG_FILE=/dev/null
DEBUG_MODE=false
APP_NAME="selfsteal"
WEB_SERVER="nginx"
CONTAINER_NAME="nginx-selfsteal"
: "${ACME_REDIRECT_TAG:=selfsteal-acme}"
ensure_valid_acme_account() { return 0; }
install_acme() { return 0; }
id() { echo 0; }
sleep() { :; }
cleanup_on_error() { :; }   # the script's EXIT trap; restored after TLS-ALPN

STUB_BIN_TEMPLATE="$(mktemp -d)"
trap 'rm -rf "$STUB_BIN_TEMPLATE" "$STUB_BIN_TEMPLATE.fixtures"; teardown_sandbox' EXIT

# Key/certificate pairs for example.com in $FIXTURES: le (current), le-old
# (issued earlier), le-expired, self (self-signed)
export FIXTURES="$STUB_BIN_TEMPLATE.fixtures"
make_fixtures() (
    set -e
    mkdir -p "$FIXTURES/ca/new"
    cd "$FIXTURES/ca"
    : > index.txt
    echo 1000 > serial
    cat > ca.cnf <<'EOF'
[ca]
default_ca = d
[d]
dir = .
database = ./index.txt
new_certs_dir = ./new
serial = ./serial
default_md = sha256
policy = p
unique_subject = no
x509_extensions = leaf
[p]
commonName = supplied
[req]
distinguished_name = dn
[dn]
[leaf]
subjectAltName = DNS:example.com
[v3ca]
basicConstraints = critical,CA:TRUE
EOF
    openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj "/O=Test CA/CN=Test CA" \
        -config ca.cnf -extensions v3ca -keyout ca.key -out ca.crt
    now=$(date +%s)
    stamp() { date -u -d "@$1" +%Y%m%d%H%M%SZ 2>/dev/null || date -u -r "$1" +%Y%m%d%H%M%SZ; }
    issue() {   # name start-offset-days end-offset-days
        openssl req -newkey rsa:2048 -nodes -subj "/CN=example.com" -config ca.cnf -keyout "../$1.key" -out "$1.csr"
        openssl ca -batch -notext -config ca.cnf -cert ca.crt -keyfile ca.key -in "$1.csr" -out "../$1.crt" \
            -startdate "$(stamp $((now + $2 * 86400)))" -enddate "$(stamp $((now + $3 * 86400)))"
    }
    issue le -1 89
    issue le-old -40 50
    issue le-expired -100 -10
    openssl req -x509 -newkey rsa:2048 -nodes -days 365 -subj "/CN=example.com" \
        -config ca.cnf -extensions leaf -keyout ../self.key -out ../self.crt
) > /dev/null 2>&1

write_stubs() {
    local bin="$1"
    cat > "$bin/iptables" <<'STUB'
#!/usr/bin/env bash
tool=$(basename "$0")
state="$SANDBOX/nat.$tool"
echo "$tool $*" >> "$SANDBOX/ipt.log"
[ "${1:-}" = "-w" ] && shift
table=filter
if [ "${1:-}" = "-t" ]; then table=$2; shift 2; fi
op=$1; chain=${2:-}
shift 2 2>/dev/null || shift $#
set -- "${@/#--to-port/--to-ports}"
set -- "${@/#--to-portss/--to-ports}"
if [ "$table" = nat ]; then
    if [ -n "${STUB_NAT_UNAVAILABLE:-}" ]; then
        echo "$tool v1.8.9 (nf_tables): table 'nat' does not exist" >&2
        exit 3
    fi
    touch "$state"
    case "$op" in
        -I)
            [ "${1:-}" = "1" ] && shift
            if [ "${STUB_IPT_ADD_FAIL:-}" = 1 ]; then
                echo "$tool: Couldn't load match \`comment':No such file or directory" >&2
                exit 2
            fi
            { echo "-A $chain $*"; cat "$state"; } > "$state.new" && mv "$state.new" "$state"
            [ -z "${STUB_SIGNAL_ON_ADD:-}" ] || kill -TERM "$STUB_SIGNAL_ON_ADD"
            ;;
        -C) grep -qxF -- "-A $chain $*" "$state" ;;
        -D)
            line="-A $chain $*"
            grep -qxF -- "$line" "$state" || exit 1
            [ "${STUB_IPT_DEL_FAIL:-}" = 1 ] && exit 1
            awk -v l="$line" '!d && $0 == l { d = 1; next } { print }' "$state" > "$state.new" && mv "$state.new" "$state"
            ;;
        -S)
            echo "-P $chain ACCEPT"
            if [ -n "${STUB_IPT_QUOTE:-}" ]; then
                sed 's/--comment \([^ ]*\)/--comment "\1"/' "$state"
            else
                cat "$state"
            fi
            ;;
    esac
    exit $?
fi
# filter table: INPUT for the firewall check
policy=ACCEPT
case "${STUB_INPUT_RULES:-}" in *"-P INPUT DROP"*) policy=DROP ;; esac
case "$op" in
    -S) printf '%s\n' "${STUB_INPUT_RULES:--P INPUT ACCEPT}" ;;
    -L)
        echo "Chain INPUT (policy $policy)"
        echo "target     prot opt source               destination"
        for p in ${STUB_INPUT_ACCEPT_PORTS:-}; do
            echo "ACCEPT     tcp  --  0.0.0.0/0            0.0.0.0/0            tcp dpt:$p"
        done
        case "${STUB_INPUT_RULES:-}" in *"-j REJECT"*)
            echo "REJECT     all  --  0.0.0.0/0            0.0.0.0/0            reject-with icmp-port-unreachable" ;;
        esac
        ;;
    -C)
        port=""; prev=""
        for a in "$@"; do [ "$prev" = "--dport" ] && port=$a; prev=$a; done
        case " ${STUB_INPUT_ACCEPT_PORTS:-} " in *" $port "*) exit 0 ;; esac
        exit 1
        ;;
esac
exit 0
STUB
    cp "$bin/iptables" "$bin/ip6tables"

    cat > "$bin/ss" <<'STUB'
#!/usr/bin/env bash
echo "State  Recv-Q Send-Q Local Address:Port  Peer Address:Port Process"
for e in ${STUB_LISTEN:-}; do
    p=${e%%:*}; n=${e#*:}
    echo "LISTEN 0      511          0.0.0.0:$p        0.0.0.0:*    users:((\"$n\",pid=1$p,fd=6))"
done
STUB

    cat > "$bin/dig" <<'STUB'
#!/usr/bin/env bash
case " $* " in
    *" AAAA "*) for a in ${STUB_AAAA:-}; do echo "$a"; done ;;
    *" A "*) echo "203.0.113.10" ;;
esac
STUB

    cat > "$bin/ip" <<'STUB'
#!/usr/bin/env bash
for a in ${STUB_LOCAL_V6:-}; do
    echo "2: eth0    inet6 $a/64 scope global \\       valid_lft forever preferred_lft forever"
done
STUB

    cat > "$bin/docker" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$SANDBOX/docker.log"
case "$1" in
    ps) [ "${STUB_NGINX_RUNNING:-0}" = 1 ] && echo "nginx-selfsteal"; exit 0 ;;
    exec) exit "${STUB_RELOAD_RC:-0}" ;;
esac
exit 0
STUB

    cat > "$bin/curl" <<'STUB'
#!/usr/bin/env bash
url=""
for a in "$@"; do case "$a" in http://*) url=$a ;; esac; done
if [ "${STUB_WEBROOT_OK:-0}" = 1 ] && [ -n "$url" ]; then
    f="$STUB_HTML_DIR/${url#http://127.0.0.1/}"
    [ -f "$f" ] && { cat "$f"; exit 0; }
fi
exit 7
STUB

    cat > "$bin/crontab" <<'STUB'
#!/usr/bin/env bash
case "${1:-}" in
    -l) [ -f "$SANDBOX/crontab" ] || { echo "no crontab for root" >&2; exit 1; }; cat "$SANDBOX/crontab" ;;
    -) cat > "$SANDBOX/crontab" ;;
    -r) rm -f "$SANDBOX/crontab" ;;
esac
STUB

    printf '#!/usr/bin/env bash\nexit "${STUB_FLOCK_RC:-0}"\n' > "$bin/flock"
    printf '#!/usr/bin/env bash\nexit 0\n' > "$bin/socat"
    printf '#!/usr/bin/env bash\necho "Status: inactive"\n' > "$bin/ufw"
    printf '#!/usr/bin/env bash\nexit 3\n' > "$bin/systemctl"

    # acme.sh: logs each call with the nat rules in place at that moment
    cat > "$bin/acme.sh" <<'STUB'
#!/usr/bin/env bash
nat4=$(tr '\n' '|' < "$SANDBOX/nat.iptables" 2>/dev/null)
nat6=$(tr '\n' '|' < "$SANDBOX/nat.ip6tables" 2>/dev/null)
echo "ARGS: $* || NAT4: $nat4 || NAT6: $nat6" >> "$SANDBOX/acme.log"
key=""; full=""; prev=""; mode=other; tlsport=""; domain=""
for a in "$@"; do
    case "$prev" in
        --key-file) key=$a ;;
        --fullchain-file) full=$a ;;
        --tlsport) tlsport=$a ;;
        -d) domain=$a ;;
    esac
    case "$a" in
        --issue) mode=issue ;;
        --renew) mode=renew ;;
        --cron) mode=cron ;;
        --install-cert) mode=install ;;
    esac
    prev=$a
done
write_files() {
    [ -n "$key" ] && cat "$FIXTURES/le.key" > "$key"
    [ -n "$full" ] && cat "$FIXTURES/le.crt" > "$full"
    return 0
}
case "$mode" in
    issue)
        if [ -n "${STUB_SIGNAL_PID:-}" ]; then
            kill -TERM "$STUB_SIGNAL_PID"
            exit 1
        fi
        case " $* " in
            *" --alpn "*)
                case " ${STUB_ALPN_BUSY_PORTS:-} " in
                    *" $tlsport "*)
                        echo "[Mon Jan  1 00:00:00 UTC 2026] tcp port $tlsport is already used by (pid 99)"
                        echo "[Mon Jan  1 00:00:00 UTC 2026] Please stop it first"
                        exit 1 ;;
                esac
                rc=${STUB_ALPN_RC:-0}; out=${STUB_ALPN_OUT:-} ;;
            *) rc=${STUB_HTTP_RC:-0}; out=${STUB_HTTP_OUT:-} ;;
        esac
        [ -n "$out" ] && printf '%s\n' "$out"
        [ "$rc" = 0 ] && write_files
        exit "$rc"
        ;;
    install)
        # _installcert of acme.sh: RSA directory first unless --ecc, settings
        # saved up front, then plain `cat src > dst`, then the reload command
        if [ -n "$ACME_SH_REAL" ]; then
            mkdir -p "$SANDBOX/home"
            HOME="$SANDBOX/home" exec sh "$ACME_SH_REAL" "$@" --home "$SANDBOX/acme"
        fi
        dir="$SANDBOX/acme/$domain"; reload=""; prev=""
        [ -d "$dir" ] || dir="${dir}_ecc"
        for a in "$@"; do
            [ "$a" = "--ecc" ] && dir="$SANDBOX/acme/${domain}_ecc"
            [ "$prev" = "--reloadcmd" ] && reload=$a
            prev=$a
        done
        conf="$dir/$domain.conf"
        grep -vE '^(Le_RealKeyPath|Le_ReloadCmd)=' "$conf" > "$conf.new"
        printf "Le_RealKeyPath='%s'\nLe_ReloadCmd='%s'\n" "$key" "$reload" >> "$conf.new"
        mv "$conf.new" "$conf"
        cat "$dir/$domain.key" > "$key" || exit 1
        cat "$dir/fullchain.cer" > "$full" || exit 1
        [ -z "$reload" ] || eval "$reload" || { echo "Reload error for: $domain"; exit 1; }
        exit 0
        ;;
    renew)
        echo "Renew: $domain"
        rcvar="STUB_RENEW_RC_${domain//[.-]/_}"
        exit "${!rcvar:-${STUB_RENEW_RC:-0}}"
        ;;
    cron) exit "${STUB_CRON_RC:-0}" ;;
esac
exit 0
STUB
    chmod +x "$bin"/*
}
write_stubs "$STUB_BIN_TEMPLATE"
make_fixtures || { echo "FATAL: could not create test certificates" >&2; exit 1; }

setup() {
    teardown_sandbox
    SANDBOX="$(mktemp -d)"
    mkdir -p "$SANDBOX/bin" "$SANDBOX/acme" "$SANDBOX/app/ssl" "$SANDBOX/app/html"
    cp "$STUB_BIN_TEMPLATE"/* "$SANDBOX/bin/"
    mv "$SANDBOX/bin/acme.sh" "$SANDBOX/acme/acme.sh"
    : > "$SANDBOX/acme.log"; : > "$SANDBOX/ipt.log"; : > "$SANDBOX/docker.log"
    export SANDBOX
    PATH="$SANDBOX/bin:$ORIG_PATH"
    ACME_HOME="$SANDBOX/acme"
    ACME_LOG_FILE="$SANDBOX/log/selfsteal-acme.log"
    ACME_LOCK_FILE="$SANDBOX/run/selfsteal-acme.lock"
    ACME_WRAPPER_PATH="$SANDBOX/bin:$(dirname "$(command -v bash)"):/usr/bin:/bin:/usr/sbin:/sbin"
    APP_DIR="$SANDBOX/app"
    HTML_DIR="$SANDBOX/app/html"
    export STUB_HTML_DIR="$HTML_DIR"
    ACME_PORT=""
    ACME_LOCK_FD=""
    ACME_ACTIVE_REDIRECT_PORT=""
    ACME_TRAPS_ON=false
    ACME_PAIR_BACKUP=""
    unset STUB_LISTEN STUB_AAAA STUB_LOCAL_V6 STUB_NGINX_RUNNING STUB_WEBROOT_OK \
        STUB_HTTP_RC STUB_HTTP_OUT STUB_ALPN_RC STUB_ALPN_OUT STUB_ALPN_BUSY_PORTS \
        STUB_IPT_ADD_FAIL STUB_IPT_DEL_FAIL STUB_IPT_QUOTE STUB_NAT_UNAVAILABLE \
        STUB_INPUT_RULES STUB_INPUT_ACCEPT_PORTS STUB_RENEW_RC STUB_CRON_RC \
        STUB_FLOCK_RC STUB_SIGNAL_PID STUB_SIGNAL_ON_ADD STUB_RELOAD_RC
    export STUB_LISTEN STUB_AAAA STUB_LOCAL_V6 STUB_NGINX_RUNNING STUB_WEBROOT_OK \
        STUB_HTTP_RC STUB_HTTP_OUT STUB_ALPN_RC STUB_ALPN_OUT STUB_ALPN_BUSY_PORTS \
        STUB_IPT_ADD_FAIL STUB_IPT_DEL_FAIL STUB_IPT_QUOTE STUB_NAT_UNAVAILABLE \
        STUB_INPUT_RULES STUB_INPUT_ACCEPT_PORTS STUB_RENEW_RC STUB_CRON_RC \
        STUB_FLOCK_RC STUB_SIGNAL_PID STUB_SIGNAL_ON_ADD STUB_RELOAD_RC
}
ORIG_PATH="$PATH"

issue_calls() { grep -c -- '--issue' "$SANDBOX/acme.log" || true; }
nat_rules() { cat "$SANDBOX/nat.iptables" "$SANDBOX/nat.ip6tables" 2>/dev/null; }
run_issue() {   # [force]
    ISSUE_OUT=$(issue_ssl_certificate example.com "$APP_DIR/ssl" true "${1:-false}" 2>&1)
    ISSUE_RC=$?
}

# acme.sh domain conf: name dir webroot [tlsport] [next renew epoch]
make_conf() {
    local d="$1" dir="$2" webroot="$3" port="${4:-}" next="${5:-}"
    mkdir -p "$ACME_HOME/$dir"
    {
        echo "Le_Domain='$d'"
        echo "Le_Alt='no'"
        echo "Le_Webroot='$webroot'"
        [ -n "$port" ] && echo "Le_TLSPort='$port'"
        echo "Le_RealKeyPath='$APP_DIR/ssl/private.key'"
        echo "Le_CertCreateTime='1700000000'"
        [ -n "$next" ] && echo "Le_NextRenewTime='$next'"
        echo "Le_API='https://acme-v02.api.letsencrypt.org/directory'"
    } > "$ACME_HOME/$dir/$d.conf"
}

# Certificate files next to a conf: acme-dir fixture
put_cert() {
    cp "$FIXTURES/$2.key" "$ACME_HOME/$1/example.com.key"
    cp "$FIXTURES/$2.crt" "$ACME_HOME/$1/example.com.cer"
    cp "$FIXTURES/$2.crt" "$ACME_HOME/$1/fullchain.cer"
    cp "$FIXTURES/ca/ca.crt" "$ACME_HOME/$1/ca.cer"
}
install_pair() {   # fixture -> ssl/
    cp "$FIXTURES/$1.key" "$APP_DIR/ssl/private.key"
    cp "$FIXTURES/$1.crt" "$APP_DIR/ssl/fullchain.crt"
}
installed_is() {   # fixture
    cmp -s "$FIXTURES/$1.key" "$APP_DIR/ssl/private.key" && cmp -s "$FIXTURES/$1.crt" "$APP_DIR/ssl/fullchain.crt"
}
assert_installed() {
    if installed_is "$1"; then pass; else fail "ssl/ does not hold the '$1' pair" "$(ls -l "$APP_DIR/ssl")"; fi
}
# A conf without the lines only a successful issue writes
make_failed_conf() {   # dir
    make_conf example.com "$1" "no,alpn" 8443
    grep -vE '^(Le_RealKeyPath|Le_CertCreateTime)=' "$ACME_HOME/$1/example.com.conf" > "$SANDBOX/c"
    mv "$SANDBOX/c" "$ACME_HOME/$1/example.com.conf"
    cp "$FIXTURES/le-old.key" "$ACME_HOME/$1/example.com.key"
}
nginx_install() {   # an existing, running Nginx install
    export STUB_LISTEN="80:nginx" STUB_NGINX_RUNNING=1 STUB_WEBROOT_OK=1
    printf 'SELF_STEAL_DOMAIN=example.com\n# SSL: ACME\n' > "$APP_DIR/.env"
    echo "services: {}" > "$APP_DIR/docker-compose.yml"
}

echo "== $SUITE_NAME =="

# --- method selection ------------------------------------------------------

setup
STUB_LISTEN="" run_issue
it "port 80 free: HTTP-01 standalone is used"
assert_contains "$(cat "$SANDBOX/acme.log")" "--standalone"
it "standalone issue does not ask for TLS-ALPN"
assert_not_contains "$(cat "$SANDBOX/acme.log")" "--alpn"
it "standalone issue succeeds"
assert_rc "$ISSUE_RC" 0
it "no 443 redirect is ever created for HTTP-01"
assert_not_contains "$(cat "$SANDBOX/ipt.log")" "-I PREROUTING"
it "an install attempt never passes --force"
assert_not_contains "$(cat "$SANDBOX/acme.log")" "--force"

setup
export STUB_LISTEN="80:nginx" STUB_NGINX_RUNNING=1 STUB_WEBROOT_OK=1
run_issue
it "Nginx serving :80: the webroot is used"
assert_contains "$(cat "$SANDBOX/acme.log")" "--webroot $HTML_DIR"
it "webroot issue uses neither --standalone nor --alpn"
out=$(cat "$SANDBOX/acme.log")
case "$out" in *--standalone*|*--alpn*) fail "unexpected method in: $out" ;; *) pass ;; esac
it "webroot issue leaves 443 alone"
assert_not_contains "$(cat "$SANDBOX/ipt.log")" "-I PREROUTING"
it "webroot issue succeeds"
assert_rc "$ISSUE_RC" 0
it "the probe file is removed again"
assert_eq "$(find "$HTML_DIR/.well-known/acme-challenge" -type f | wc -l | tr -d ' ')" "0"

setup
export STUB_LISTEN="80:apache2"
run_issue
it "port 80 held by another service: TLS-ALPN on 8443"
assert_contains "$(cat "$SANDBOX/acme.log")" "--alpn --tlsport 8443"
it "TLS-ALPN never comes with --standalone (#59)"
assert_not_contains "$(cat "$SANDBOX/acme.log")" "--standalone"
it "the redirect exists while acme.sh runs (PREROUTING, tagged, to 8443)"
assert_contains "$(cat "$SANDBOX/acme.log")" "NAT4: -A PREROUTING -p tcp --dport 443 -m comment --comment selfsteal-acme -j REDIRECT --to-ports 8443|"
it "no OUTPUT/lo redirect is created"
assert_not_contains "$(cat "$SANDBOX/ipt.log")" "OUTPUT"
it "the redirect is gone after a successful issue"
assert_eq "$(nat_rules)" ""
it "the holder of port 80 is named"
assert_contains "$ISSUE_OUT" "apache2"

setup
export STUB_LISTEN="" STUB_HTTP_RC=1 STUB_HTTP_OUT="Verify error:203.0.113.10: Fetching http://example.com/.well-known/acme-challenge/x: Timeout during connect (likely firewall problem)"
run_issue
it "HTTP-01 unreachable: falls back to TLS-ALPN"
assert_eq "$(issue_calls)" "2"
it "the fallback is TLS-ALPN"
assert_contains "$(sed -n 2p "$SANDBOX/acme.log")" "--alpn --tlsport 8443"
it "no issue call carries both --standalone and --alpn"
assert_eq "$(grep -- '--standalone' "$SANDBOX/acme.log" | grep -c -- '--alpn')" "0"
it "the fallback succeeds"
assert_rc "$ISSUE_RC" 0

# --- no pointless retries ------------------------------------------------------

for case_ in "ratelimit|urn:ietf:params:acme:error:rateLimited: too many certificates already issued" \
             "account|urn:ietf:params:acme:error:invalidContact: contact email has invalid domain" \
             "dns|Verify error:DNS problem: NXDOMAIN looking up A for example.com"; do
    name=${case_%%|*}; msg=${case_#*|}
    setup
    export STUB_LISTEN="80:apache2" STUB_ALPN_RC=1 STUB_ALPN_OUT="$msg"
    run_issue
    it "$name error on TLS-ALPN: exactly one attempt, no port walk"
    assert_eq "$(issue_calls)" "1"
    it "$name error: the failure is reported"
    assert_rc "$ISSUE_RC" 1

    setup
    export STUB_LISTEN="" STUB_HTTP_RC=1 STUB_HTTP_OUT="$msg"
    run_issue
    it "$name error on HTTP-01: no TLS-ALPN attempt"
    assert_eq "$(issue_calls)" "1"
done

setup
export STUB_LISTEN="80:apache2" STUB_ALPN_BUSY_PORTS="8443"
run_issue
it "a bind error on 8443 moves to exactly one fallback port"
assert_eq "$(issue_calls)" "2"
it "the fallback port is 10443"
assert_contains "$(sed -n 2p "$SANDBOX/acme.log")" "--tlsport 10443"

setup
export STUB_LISTEN="80:apache2" STUB_ALPN_BUSY_PORTS="8443 10443"
run_issue
it "never more than one fallback port"
assert_eq "$(issue_calls)" "2"

setup
export STUB_LISTEN="80:apache2 8443:xray"
run_issue
it "a busy 8443 is skipped without an attempt"
assert_eq "$(issue_calls)" "1"
it "and 10443 is used instead"
assert_contains "$(cat "$SANDBOX/acme.log")" "--tlsport 10443"

setup
export STUB_LISTEN="80:apache2"
ACME_PORT=9999
run_issue
it "--acme-port is used for TLS-ALPN"
assert_contains "$(cat "$SANDBOX/acme.log")" "--tlsport 9999"

# --- the redirect -----------------------------------------------------------

setup
export STUB_LISTEN="80:apache2" STUB_IPT_ADD_FAIL=1
run_issue
it "redirect creation failure aborts TLS-ALPN before acme.sh runs"
assert_eq "$(issue_calls)" "0"
it "and returns an error"
assert_rc "$ISSUE_RC" 1
it "and explains it (nat / comment match)"
assert_contains "$ISSUE_OUT" "nat table or the 'comment' match"
it "the iptables error itself is shown"
assert_contains "$ISSUE_OUT" "Couldn't load match"

setup
export STUB_LISTEN="80:apache2" STUB_NAT_UNAVAILABLE=1
run_issue
it "no nat table: TLS-ALPN is refused"
assert_eq "$(issue_calls)" "0"

setup
export STUB_LISTEN="80:apache2" STUB_ALPN_RC=1 STUB_ALPN_OUT="urn:ietf:params:acme:error:connection: Timeout during connect"
run_issue
it "the redirect is removed after a failed TLS-ALPN attempt"
assert_eq "$(nat_rules)" ""
it "the failed attempt returns an error"
assert_rc "$ISSUE_RC" 1

setup
export STUB_LISTEN="80:apache2"
(
    export STUB_SIGNAL_PID=$BASHPID
    issue_ssl_certificate example.com "$APP_DIR/ssl" true > /dev/null 2>&1
)
sig_rc=$?
it "SIGTERM during TLS-ALPN ends the run with 143"
assert_rc "$sig_rc" 143
it "the redirect was in place when the signal came"
assert_contains "$(cat "$SANDBOX/acme.log")" "--to-ports 8443|"
it "SIGTERM removes the redirect"
assert_eq "$(nat_rules)" ""

setup
export STUB_LISTEN="" STUB_IPT_QUOTE=1
printf '%s\n' "-A PREROUTING -p tcp --dport 443 -m comment --comment selfsteal-acme -j REDIRECT --to-ports 9443" \
              "-A PREROUTING -p tcp --dport 8080 -j REDIRECT --to-ports 80" > "$SANDBOX/nat.iptables"
run_issue
it "leftover tagged redirects are swept before issuing"
assert_not_contains "$(nat_rules)" "selfsteal-acme"
it "untagged rules of the admin are kept"
assert_contains "$(nat_rules)" "--dport 8080 -j REDIRECT --to-ports 80"

# --- IPv6 ----------------------------------------------------------------------

setup
export STUB_LISTEN="" STUB_AAAA="2001:db8::dead" STUB_LOCAL_V6="2001:db8::1"
run_issue
it "an AAAA that is not on this host stops before any Let's Encrypt attempt"
assert_eq "$(issue_calls)" "0"
it "and says which record is wrong"
assert_contains "$ISSUE_OUT" "2001:db8::dead"

setup
export STUB_LISTEN="80:apache2" STUB_AAAA="2001:DB8::1" STUB_LOCAL_V6="2001:db8::1"
run_issue
it "a local AAAA with TLS-ALPN also redirects IPv6"
assert_contains "$(cat "$SANDBOX/acme.log")" "NAT6: -A PREROUTING -p tcp --dport 443 -m comment --comment selfsteal-acme"
it "both redirects are removed afterwards"
assert_eq "$(nat_rules)" ""

# --- result handling -----------------------------------------------------------

setup
export STUB_LISTEN="" STUB_HTTP_RC=2
make_conf example.com example.com_ecc "no"
put_cert example.com_ecc le
run_issue
it "a valid, not yet due certificate (acme.sh rc 2) is installed instead of failing"
assert_rc "$ISSUE_RC" 0
it "via --install-cert"
assert_contains "$(cat "$SANDBOX/acme.log")" "--install-cert -d example.com"

setup
export STUB_LISTEN=""
run_issue true
it "an explicit renew/reissue passes --force"
assert_contains "$(cat "$SANDBOX/acme.log")" "--force"

setup
noise=$(for i in $(seq 1 40); do echo "#define WITH_FEATURE_$i 1"; done)
export STUB_LISTEN="80:apache2" STUB_ALPN_RC=1 STUB_ALPN_OUT="[x] Verify error:203.0.113.10: Timeout during connect (likely firewall problem)
$noise"
run_issue
it "the classified reason is printed"
assert_contains "$ISSUE_OUT" "could not reach this server"
it "the real acme.sh line is shown"
assert_contains "$ISSUE_OUT" "Timeout during connect"
it "socat build noise is not shown"
assert_not_contains "$ISSUE_OUT" "#define"
it "the log path is shown"
assert_contains "$ISSUE_OUT" "$ACME_LOG_FILE"
it "the full output is kept in the log"
assert_contains "$(cat "$ACME_LOG_FILE")" "#define WITH_FEATURE_40"
it "the log is readable by root only"
assert_eq "$(ls -l "$ACME_LOG_FILE" | cut -c1-10)" "-rw-------"
it "acme.sh runs without --debug unless selfsteal --debug"
assert_not_contains "$(cat "$SANDBOX/acme.log")" "--debug"

setup
export STUB_LISTEN="80:apache2" STUB_ALPN_RC=1 STUB_ALPN_OUT="urn:ietf:params:acme:error:rateLimited: too many failed authorizations recently"
run_issue
it "rate limit is named as such"
assert_contains "$ISSUE_OUT" "rate limit"

it "classifier: account"
assert_eq "$(acme_classify_error "Register account Error: invalidContact")" "account"
it "classifier: CAA"
assert_eq "$(acme_classify_error "urn:ietf:params:acme:error:caa: CAA record for example.com prevents issuance")" "caa"
it "classifier: unauthorized challenge is a reachability problem"
assert_eq "$(acme_classify_error "urn:ietf:params:acme:error:unauthorized: Invalid response from http://x: 404")" "reachability"

setup
export STUB_LISTEN="80:apache2" STUB_ALPN_RC=1 STUB_ALPN_OUT="Timeout during connect"
opts_after=$(set -e -o pipefail; issue_ssl_certificate example.com "$APP_DIR/ssl" true > /dev/null 2>&1 || true; echo "$- $(shopt -qo pipefail && echo pipefail)")
it "a failed issue gives the caller its errexit back"
assert_contains "${opts_after%% *}" "e"
it "and its pipefail"
assert_contains "$opts_after" "pipefail"

# --- firewall hint ---------------------------------------------------------------

setup
export STUB_INPUT_RULES=$'-P INPUT DROP\n-A INPUT -p tcp -m tcp --dport 80 -j ACCEPT' STUB_INPUT_ACCEPT_PORTS="80"
fw_out=$(check_firewall_port 80 2>&1); fw_rc=$?
it "firewall check recognises an existing iptables ACCEPT rule"
assert_rc "$fw_rc" 0
fw_out=$(check_firewall_port 8443 2>&1); fw_rc=$?
it "firewall check flags a port without ACCEPT under a DROP policy"
assert_rc "$fw_rc" 1
it "and prints the command to open it"
assert_contains "$fw_out" "iptables -I INPUT -p tcp --dport 8443 -j ACCEPT"

setup
export STUB_INPUT_RULES="-P INPUT ACCEPT"
check_firewall_port 8443 > /dev/null 2>&1; fw_rc=$?
it "policy ACCEPT without DROP/REJECT rules is not flagged"
assert_rc "$fw_rc" 0

it "port_holder names the process"
export STUB_LISTEN="80:apache2"
assert_contains "$(port_holder 80)" "apache2"

# --- cron wrapper -------------------------------------------------------------------

now=$(date +%s)

setup
make_conf alpn.example alpn.example alpn 8443 $((now - 100))
export STUB_RENEW_RC=1
write_acme_renew_wrapper "$SANDBOX/acme-renew.sh"
bash "$SANDBOX/acme-renew.sh"; w_rc=$?
it "wrapper: a failing acme.sh is reported in the exit code"
assert_rc "$w_rc" 1
it "wrapper: the redirect was in place for the ALPN renewal"
assert_contains "$(grep -- '--renew' "$SANDBOX/acme.log")" "--to-ports 8443|"
it "wrapper: the redirect is removed although acme.sh failed"
assert_eq "$(nat_rules)" ""
it "wrapper: the failed ALPN certificate is not retried without a redirect"
assert_eq "$(grep -c -- '--cron\|--renew' "$SANDBOX/acme.log")" "1"

setup
make_conf a.example a.example alpn 8443 $((now - 100))
make_conf b.example b.example_ecc alpn 9443 $((now - 100))
make_conf web.example web.example "$HTML_DIR" "" $((now - 100))
make_conf later.example later.example alpn 7443 $((now + 86400))
write_acme_renew_wrapper "$SANDBOX/acme-renew.sh"
bash "$SANDBOX/acme-renew.sh"; w_rc=$?
renew_a=$(grep -- '--renew -d a.example' "$SANDBOX/acme.log")
renew_b=$(grep -- '--renew -d b.example' "$SANDBOX/acme.log")
it "wrapper: two ALPN domains are renewed one at a time - a with only its port"
case "$renew_a" in *"--to-ports 8443|"*) case "$renew_a" in *"9443"*) fail "both redirects at once: $renew_a" ;; *) pass ;; esac ;; *) fail "no 8443 redirect: $renew_a" ;; esac
it "wrapper: b with only its port"
case "$renew_b" in *"--to-ports 9443|"*) case "$renew_b" in *"8443"*) fail "both redirects at once: $renew_b" ;; *) pass ;; esac ;; *) fail "no 9443 redirect: $renew_b" ;; esac
it "wrapper: the ECC certificate is renewed with --ecc"
assert_contains "$renew_b" "--ecc"
it "wrapper: the webroot domain is still renewed, without any redirect"
assert_contains "$(grep -- '--renew -d web.example' "$SANDBOX/acme.log")" "NAT4:  ||"
it "wrapper: an ALPN domain that is not due is not touched"
assert_not_contains "$(cat "$SANDBOX/acme.log")" "later.example"
it "wrapper: success overall"
assert_rc "$w_rc" 0
it "wrapper: no rule left behind"
assert_eq "$(nat_rules)" ""

setup
make_conf alpn.example alpn.example alpn 8443 $((now - 100))
export STUB_RENEW_RC=2 STUB_CRON_RC=0
write_acme_renew_wrapper "$SANDBOX/acme-renew.sh"
bash "$SANDBOX/acme-renew.sh"; w_rc=$?
it "wrapper: acme.sh rc 2 (RENEW_SKIP, not due) counts as success"
assert_rc "$w_rc" 0

setup
make_conf web.example web.example "$HTML_DIR"
write_acme_renew_wrapper "$SANDBOX/acme-renew.sh"
bash "$SANDBOX/acme-renew.sh"
it "wrapper: without ALPN certificates a plain --cron does everything"
assert_contains "$(cat "$SANDBOX/acme.log")" "ARGS: --cron --home $ACME_HOME"

setup
make_conf a.example a.example "alpn" 8443
write_acme_renew_wrapper "$SANDBOX/acme-renew.sh"
bash "$SANDBOX/acme-renew.sh" > /dev/null 2>&1
it "wrapper: no acme.sh upgrade unless AUTO_UPGRADE is on"
assert_not_contains "$(cat "$SANDBOX/acme.log")" "--upgrade"
echo "AUTO_UPGRADE='1'" >> "$ACME_HOME/account.conf"
bash "$SANDBOX/acme-renew.sh" > /dev/null 2>&1
it "wrapper: AUTO_UPGRADE also works next to an ALPN certificate"
assert_contains "$(cat "$SANDBOX/acme.log")" "ARGS: --upgrade --home $ACME_HOME"

setup
make_conf example.com example.com alpn 8443
make_failed_conf example.com
sed "s/^Le_Webroot=.*/Le_Webroot='alpn'/" "$ACME_HOME/example.com/example.com.conf" > "$SANDBOX/c"
mv "$SANDBOX/c" "$ACME_HOME/example.com/example.com.conf"
write_acme_renew_wrapper "$SANDBOX/acme-renew.sh"
bash "$SANDBOX/acme-renew.sh"
it "wrapper: a certificate that was never issued is not 'renewed'"
assert_not_contains "$(cat "$SANDBOX/acme.log")" "--renew"

setup
make_conf alpn.example alpn.example alpn 8443 $((now - 100))
export STUB_IPT_ADD_FAIL=1
write_acme_renew_wrapper "$SANDBOX/acme-renew.sh"
bash "$SANDBOX/acme-renew.sh"; w_rc=$?
it "wrapper: no redirect -> no ALPN renewal attempt"
assert_not_contains "$(cat "$SANDBOX/acme.log")" "--renew"
it "wrapper: and a non-zero exit"
assert_rc "$w_rc" 1

setup
printf '%s\n' "-A PREROUTING -p tcp --dport 443 -m comment --comment selfsteal-acme -j REDIRECT --to-ports 8443" > "$SANDBOX/nat.iptables"
write_acme_renew_wrapper "$SANDBOX/acme-renew.sh"
bash "$SANDBOX/acme-renew.sh"
it "wrapper: sweeps leftovers of a killed run first"
assert_eq "$(nat_rules)" ""

setup
export STUB_FLOCK_RC=1
write_acme_renew_wrapper "$SANDBOX/acme-renew.sh"
bash "$SANDBOX/acme-renew.sh"; w_rc=$?
it "wrapper: a second concurrent run backs off (flock)"
assert_rc "$w_rc" 75
it "wrapper: and does not run acme.sh"
assert_eq "$(wc -l < "$SANDBOX/acme.log" | tr -d ' ')" "0"

setup
write_acme_renew_wrapper "$SANDBOX/acme-renew.sh"
it "wrapper: fixed PATH and HOME for cron"
assert_contains "$(cat "$SANDBOX/acme-renew.sh")" "export PATH HOME"
it "wrapper: no set -e that could skip the cleanup"
assert_not_contains "$(cat "$SANDBOX/acme-renew.sh")" "set -e"
chmod 700 "$HTML_DIR"
mkdir -p "$HTML_DIR/.well-known/acme-challenge"
chmod 700 "$HTML_DIR/.well-known" "$HTML_DIR/.well-known/acme-challenge"
bash "$SANDBOX/acme-renew.sh"
it "wrapper: the challenge directory is readable by Nginx"
assert_eq "$(ls -ld "$HTML_DIR/.well-known/acme-challenge" | cut -c1-10)" "drwxr-xr-x"
it "wrapper: acme.sh runs with umask 022 (its challenge dirs stay readable)"
assert_contains "$(cat "$SANDBOX/acme-renew.sh")" "umask 022"

setup
make_conf alpn.example alpn.example alpn 8443 $((now - 100))
export STUB_RENEW_RC=1
renew_out=$(renew_ssl_certificates 2>&1); r_rc=$?
it "renew_ssl_certificates uses the same per-domain logic"
assert_contains "$(grep -- '--renew' "$SANDBOX/acme.log")" "--to-ports 8443|"
it "renew_ssl_certificates reports the failure"
assert_rc "$r_rc" 1
it "renew_ssl_certificates leaves no redirect"
assert_eq "$(nat_rules)" ""

# --- crontab ------------------------------------------------------------------------

setup
cat > "$SANDBOX/crontab" <<EOF
5 4 * * * /usr/local/bin/backup-acme-certs.sh
@reboot echo "acme" > /tmp/hello
21 0 * * * "$ACME_HOME"/acme.sh --cron --home "$ACME_HOME" > /dev/null
0 0 * * * $APP_DIR/acme-renew.sh
0 0 * * * $APP_DIR/acme-renew.sh
EOF
setup_ssl_auto_renewal > /dev/null 2>&1
cron_now=$(cat "$SANDBOX/crontab")
it "crontab: unrelated lines mentioning acme are kept"
assert_contains "$cron_now" "/usr/local/bin/backup-acme-certs.sh"
it "crontab: other user lines are kept"
assert_contains "$cron_now" '@reboot echo "acme" > /tmp/hello'
it "crontab: the wrapper runs exactly once"
assert_eq "$(grep -cF "$APP_DIR/acme-renew.sh" "$SANDBOX/crontab")" "1"
it "crontab: acme.sh's own unlocked --cron job is replaced by the wrapper"
assert_not_contains "$cron_now" "acme.sh --cron"
cp "$SANDBOX/crontab" "$SANDBOX/crontab.before"
setup_ssl_auto_renewal true > /dev/null 2>&1
it "crontab: a second run changes nothing"
assert_files_identical "$SANDBOX/crontab" "$SANDBOX/crontab.before"
remove_acme_renew_cron "$APP_DIR/acme-renew.sh"
it "crontab: uninstall removes only the wrapper line"
assert_eq "$(cat "$SANDBOX/crontab")" "$(grep -vF "$APP_DIR/acme-renew.sh" "$SANDBOX/crontab.before")"

# --- migration to webroot ----------------------------------------------------------

setup
make_conf example.com example.com_ecc "no,alpn" 8443
put_cert example.com_ecc le
install_pair le
conf="$ACME_HOME/example.com_ecc/example.com.conf"
export STUB_LISTEN="80:nginx" STUB_NGINX_RUNNING=1 STUB_WEBROOT_OK=1
printf 'SELF_STEAL_DOMAIN=example.com\n# SSL: ACME (Let'"'"'s Encrypt)\n' > "$APP_DIR/.env"
echo "services: {}" > "$APP_DIR/docker-compose.yml"
mig_out=$(acme_migrate_nginx_install true 2>&1)
it "migration: Le_Webroot 'no,alpn' becomes the Nginx webroot"
assert_contains "$(cat "$conf")" "Le_Webroot='$HTML_DIR'"
it "migration: Le_TLSPort is dropped"
assert_not_contains "$(cat "$conf")" "Le_TLSPort"
it "migration: other settings are kept"
assert_contains "$(cat "$conf")" "Le_API='https://acme-v02.api.letsencrypt.org/directory'"
it "migration: the Nginx reload hook is registered"
assert_contains "$(cat "$SANDBOX/acme.log")" "--install-cert -d example.com --ecc --key-file $APP_DIR/ssl/private.key --fullchain-file $APP_DIR/ssl/fullchain.crt --reloadcmd docker exec nginx-selfsteal nginx -s reload"
it "migration: the wrapper and its cron line are installed"
assert_contains "$(cat "$SANDBOX/crontab")" "$APP_DIR/acme-renew.sh"
: > "$SANDBOX/acme.log"
mig_out=$(acme_migrate_nginx_install true 2>&1)
it "migration: a second run is quiet"
assert_eq "$mig_out" ""
it "migration: a second run calls nothing"
assert_eq "$(wc -l < "$SANDBOX/acme.log" | tr -d ' ')" "0"

setup
make_conf example.com example.com "no,alpn" 8443
put_cert example.com le
install_pair le
conf="$ACME_HOME/example.com/example.com.conf"
export STUB_LISTEN="80:nginx" STUB_NGINX_RUNNING=1 STUB_WEBROOT_OK=0
fin_out=$(acme_finalize_nginx example.com false 2>&1)
it "migration: without a working probe the method is kept"
assert_contains "$(cat "$conf")" "Le_Webroot='no,alpn'"
it "migration: and says so"
assert_contains "$fin_out" "keep using standalone"

setup
make_conf example.com example.com "no,alpn" 8443
put_cert example.com le
install_pair le
conf="$ACME_HOME/example.com/example.com.conf"
export STUB_LISTEN="80:nginx" STUB_NGINX_RUNNING=1 STUB_WEBROOT_OK=1
printf 'SELF_STEAL_DOMAIN=example.com\n# SSL: Manual (wildcard certificate)\n' > "$APP_DIR/.env"
echo "services: {}" > "$APP_DIR/docker-compose.yml"
acme_migrate_nginx_install true > /dev/null 2>&1
it "migration: manual-SSL installs are not touched"
assert_contains "$(cat "$conf")" "Le_Webroot='no,alpn'"

setup
make_conf example.com example.com "no,alpn" 8443
put_cert example.com le
install_pair le
conf="$ACME_HOME/example.com/example.com.conf"
WEB_SERVER=caddy
export STUB_NGINX_RUNNING=1 STUB_WEBROOT_OK=1
printf 'SELF_STEAL_DOMAIN=example.com\n' > "$APP_DIR/.env"
echo "services: {}" > "$APP_DIR/docker-compose.yml"
acme_migrate_nginx_install true > /dev/null 2>&1
it "migration: Caddy installs are not touched"
assert_contains "$(cat "$conf")" "Le_Webroot='no,alpn'"
WEB_SERVER=nginx

# --- never break the installed pair ------------------------------------------------

setup
nginx_install
make_failed_conf example.com
install_pair self
acme_migrate_nginx_install true > /dev/null 2>&1
it "failed issuance + self-signed: ssl/ is byte-identical after the migration"
assert_installed self
it "failed issuance + self-signed: acme.sh is not called at all"
assert_eq "$(cat "$SANDBOX/acme.log")" ""

setup
nginx_install
make_failed_conf example.com
make_conf example.com example.com_ecc "no,alpn" 8443
put_cert example.com_ecc le
install_pair le
acme_migrate_nginx_install true > /dev/null 2>&1
it "stale RSA directory beside a valid ECC one: the ECC pair stays installed"
assert_installed le
it "stale RSA directory: --ecc is passed"
assert_contains "$(cat "$SANDBOX/acme.log")" "--install-cert -d example.com --ecc"
it "stale RSA directory: the ECC conf is the one migrated"
assert_contains "$(cat "$ACME_HOME/example.com_ecc/example.com.conf")" "Le_Webroot='$HTML_DIR'"
it "stale RSA directory: a second run is a no-op"
: > "$SANDBOX/acme.log"
out=$(acme_migrate_nginx_install true 2>&1)
assert_eq "$out$(cat "$SANDBOX/acme.log")" ""

setup
nginx_install
make_conf example.com example.com "no" "" ; put_cert example.com le
install_pair self
acme_migrate_nginx_install true > /dev/null 2>&1
it "valid acme.sh certificate + self-signed: no silent swap on menu start"
assert_installed self
acme_finalize_nginx example.com true 1 true > /dev/null 2>&1
it "valid acme.sh certificate + self-signed: installed on explicit renew-ssl"
assert_installed le

setup
nginx_install
make_conf example.com example.com "no" "" ; put_cert example.com le-old
install_pair le
acme_finalize_nginx example.com true 1 true > /dev/null 2>&1
it "an installed certificate newer than acme.sh's is never replaced"
assert_installed le

setup
nginx_install
make_conf example.com example.com "no,alpn" 8443 ; put_cert example.com le-expired
install_pair le-expired
acme_migrate_nginx_install true > /dev/null 2>&1
it "expired certificate: its renewals are repaired (webroot)"
assert_contains "$(cat "$ACME_HOME/example.com/example.com.conf")" "Le_Webroot='$HTML_DIR'"
it "expired certificate: nothing is installed from it"
assert_not_contains "$(cat "$SANDBOX/acme.log")" "--install-cert"

setup
nginx_install
make_conf example.com example.com "$HTML_DIR" ; put_cert example.com le
install_pair le-old
export STUB_RELOAD_RC=1
fin_out=$(acme_finalize_nginx example.com false 2>&1); f_rc=$?
it "--install-cert failing after writing files: the old pair is back"
assert_installed le-old
it "--install-cert failing is reported"
assert_rc "$f_rc" 1
it "no backup directory is left in ssl/"
assert_eq "$(ls -A "$APP_DIR/ssl" | tr '\n' ' ')" "fullchain.crt private.key "

setup
install_pair le-old
mkdir -p "$ACME_HOME/example.com"
make_failed_conf example.com
acme_run_guarded install "$APP_DIR/ssl" --install-cert -d example.com \
    --key-file "$APP_DIR/ssl/private.key" --fullchain-file "$APP_DIR/ssl/fullchain.crt" > /dev/null 2>&1; g_rc=$?
it "acme.sh dying between key and fullchain: the pair is restored"
assert_installed le-old
it "and the call fails"
[ "$g_rc" -ne 0 ] && pass || fail "expected a failure"

setup
make_failed_conf example.com
make_conf example.com example.com_ecc "no" ; put_cert example.com_ecc le
export STUB_LISTEN="" STUB_HTTP_RC=2
run_issue
it "rc 2 with a stale RSA directory installs the ECC certificate"
assert_installed le

setup
make_failed_conf example.com
install_pair self
export STUB_LISTEN="" STUB_HTTP_RC=2
run_issue
it "rc 2 without usable certificate files keeps the installed pair"
assert_installed self
it "rc 2 without usable certificate files is a failure"
assert_rc "$ISSUE_RC" 1

# --- commented crontab lines ----------------------------------------------------------

setup
printf '%s\n' "# 0 0 * * * $APP_DIR/acme-renew.sh" \
    "15 3 * * * $APP_DIR/acme-renew.sh" \
    "  # 1 1 * * * \"$ACME_HOME\"/acme.sh --cron --home \"$ACME_HOME\"" \
    "21 0 * * * \"$ACME_HOME\"/acme.sh --cron --home \"$ACME_HOME\" > /dev/null" > "$SANDBOX/crontab"
setup_ssl_auto_renewal true > /dev/null 2>&1
it "crontab: a commented wrapper line does not replace the active one"
assert_eq "$(grep -v '^ *#' "$SANDBOX/crontab")" "15 3 * * * $APP_DIR/acme-renew.sh"
it "crontab: comments are kept as they are"
assert_eq "$(grep -c '^ *#' "$SANDBOX/crontab")" "2"

# --- redirects left by selfsteal <= 2.12.0 -----------------------------------------------

old_redirect() {   # the exact commands of 2.12.0
    iptables -t nat -I PREROUTING 1 -p tcp --dport 443 -j REDIRECT --to-port "$1"
    iptables -t nat -I OUTPUT 1 -p tcp --dport 443 -o lo -j REDIRECT --to-port "$1"
}
setup
nginx_install
make_conf example.com example.com "no,alpn" 7443
old_redirect 8443; old_redirect 8443; old_redirect 7443
iptables -t nat -I PREROUTING 1 -p tcp --dport 443 -j REDIRECT --to-ports 5555
out=$(acme_migrate_nginx_install true 2>&1)
it "old redirects: all copies in both chains are removed, foreign ones kept"
assert_eq "$(nat_rules)" "-A PREROUTING -p tcp --dport 443 -j REDIRECT --to-ports 5555"
it "old redirects: the user is told"
assert_contains "$out" "Removed 6 leftover 443 redirect"
old_redirect 8443
out=$(acme_migrate_nginx_install true 2>&1)
it "old redirects: one that appears after the cleanup is the admin's and stays"
assert_contains "$(nat_rules)" "-A PREROUTING -p tcp --dport 443 -j REDIRECT --to-ports 8443"
out=$(acme_migrate_nginx_install false 2>&1)
it "old redirects: renew-ssl only names it afterwards"
assert_contains "$(nat_rules)" "-A PREROUTING -p tcp --dport 443 -j REDIRECT --to-ports 8443"
assert_contains "$out" "iptables -t nat -D PREROUTING -p tcp --dport 443 -j REDIRECT --to-ports 8443"

setup
nginx_install
old_redirect 8443
export STUB_LISTEN="80:nginx 8443:haproxy"
acme_migrate_nginx_install true > /dev/null 2>&1
it "old redirects: kept while something listens on the target port"
assert_eq "$(nat_rules | wc -l | tr -d ' ')" "2"

setup
nginx_install
old_redirect 8443
export STUB_FLOCK_RC=1
acme_migrate_nginx_install true > /dev/null 2>&1
it "old redirects: not touched while a renewal holds the lock"
assert_eq "$(nat_rules | wc -l | tr -d ' ')" "2"

# --- signal right after the rule, CA API failures ------------------------------------------

setup
export STUB_LISTEN="80:apache2"
(
    export STUB_SIGNAL_ON_ADD=$BASHPID
    issue_ssl_certificate example.com "$APP_DIR/ssl" true > /dev/null 2>&1
)
it "SIGTERM right after the redirect is added still removes it"
assert_eq "$(nat_rules)" ""

setup
export STUB_LISTEN="" STUB_HTTP_RC=1 STUB_HTTP_OUT="Please refer to https://curl.haxx.se/libcurl/c/libcurl-errors.html for error code: 28
Operation timed out
Cannot init API for https://acme-v02.api.letsencrypt.org/directory"
run_issue
it "Let's Encrypt API unreachable: no TLS-ALPN attempt"
assert_eq "$(issue_calls)" "1"
it "Let's Encrypt API unreachable: no redirect"
assert_not_contains "$(cat "$SANDBOX/ipt.log")" "-I PREROUTING"
it "Let's Encrypt API unreachable: named as an outbound problem"
assert_contains "$ISSUE_OUT" "could not reach the Let's Encrypt API"
it "classifier: a refused connection to the API is not a challenge problem"
assert_eq "$(acme_classify_error "curl: (7) Failed to connect to acme-v02.api.letsencrypt.org port 443: Connection refused")" "network"
it "classifier: a challenge the CA saw refused still is"
assert_eq "$(acme_classify_error "Verify error:203.0.113.10: Fetching http://example.com/: Connection refused")" "reachability"
for reason in "Connection refused" "Connection reset by peer"; do
    setup
    export STUB_LISTEN="" STUB_HTTP_RC=1 STUB_HTTP_OUT="example.com: Invalid status. Verification error details: 203.0.113.10: Fetching http://example.com/.well-known/acme-challenge/x: $reason"
    run_issue
    it "HTTP-01 '$reason' (current acme.sh wording) falls back to TLS-ALPN"
    assert_eq "$(issue_calls)" "2"
done
it "classifier: losing the CA while polling is a network problem"
assert_eq "$(acme_classify_error "example.com: Invalid code. Verification error: curl: (28) timed out")" "network"

finish_suite
