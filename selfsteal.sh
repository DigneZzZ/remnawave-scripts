#!/usr/bin/env bash
# ╔════════════════════════════════════════════════════════════════╗
# ║  Selfsteal - Web Server for Reality Traffic Masking           ║
# ║  Supports: Caddy and Nginx (asked on install, or by flag)     ║
# ║                                                                ║
# ║  Project: gig.ovh                                              ║
# ║  Author:  DigneZzZ (https://github.com/DigneZzZ)               ║
# ║  License: MIT                                                  ║
# ╚════════════════════════════════════════════════════════════════╝
# VERSION=2.13.0

SCRIPT_VERSION="2.13.0"

# Handle @ prefix for consistency with other scripts
if [ $# -gt 0 ] && [ "$1" = "@" ]; then
    shift
fi

# Debug mode - set via --debug flag
DEBUG_MODE=false
SCRIPT_URL="https://raw.githubusercontent.com/dignezzz/remnawave-scripts/main/selfsteal.sh"
UPDATE_URL="$SCRIPT_URL"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --debug)
            DEBUG_MODE=true
            echo "🔧 DEBUG MODE ENABLED"
            shift
        ;;
        --source)
           if [[ -n "$2" && "$2" =~ selfsteal\.sh$ ]]; then
               SCRIPT_URL="$2"
               shift 2
           else
               echo "Error: --source parameter must be a URL to a selfsteal.sh file."
               exit 1
           fi
        ;;
        *)
            break
        ;;
    esac
done

# Only enable strict mode if not debugging
if [ "$DEBUG_MODE" = true ]; then
    set -u  # Only undefined variables
    # Trap errors to show where they occur
    trap 'echo "❌ ERROR at line $LINENO: $BASH_COMMAND (exit code: $?)"' ERR
else
    set -euo pipefail
fi

# ACME Configuration
# Ensure HOME is set correctly (important for sudo)
[ -z "$HOME" ] && HOME=$(getent passwd "$(id -u)" | cut -d: -f6)
[ "$(id -u)" = "0" ] && HOME="/root"
ACME_HOME="$HOME/.acme.sh"
ACME_INSTALL_URL="https://get.acme.sh"
# Certificates for Nginx: HTTP-01 on port 80 first; TLS-ALPN-01 (443 redirected
# to a local port) only as a fallback. ACME_PORT is that port (--acme-port).
ACME_PORT=""
# TLS-ALPN default port and the single alternative used only when it is busy
ACME_FALLBACK_PORTS=(8443 10443)
# Comment tag of the temporary 443 REDIRECT rules (cleanup finds them by it)
ACME_REDIRECT_TAG="selfsteal-acme"
# Full acme.sh output (mode 0600, rotated at 1 MB)
ACME_LOG_FILE="/var/log/selfsteal-acme.log"
# Shared by selfsteal and the cron wrapper so they never run acme.sh together
ACME_LOCK_FILE="/run/selfsteal-acme.lock"
# PATH of the cron wrapper (cron's own PATH lacks /usr/sbin, i.e. iptables)
ACME_WRAPPER_PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
ACME_LAST_OUTPUT=""
ACME_LAST_CATEGORY=""
ACME_ISSUED_METHOD=""
ACME_ACTIVE_REDIRECT_PORT=""
# Ports whose untagged 443 REDIRECTs selfsteal <= 2.12.0 could leave behind
ACME_LEGACY_PORTS=(8443 9443 10443 18443 28443)
ACME_TRAPS_ON=false
ACME_PAIR_BACKUP=""
ACME_PAIR_DIR=""
ACME_KEY_ARGS=()
ACME_AAAA_LOCAL=false
ACME_RUN_TMP=""
ACME_LOCK_FD=""
ACME_REDIRECT_SPEC=()
ACME_WRAPPER_CHANGED=false
ACME_CRON_CHANGED=false
# TLDs that Let's Encrypt refuses as an account contact domain
ACME_RESERVED_TLDS="local localdomain localhost lan home internal intranet corp private invalid test example onion arpa"

# Force mode - skip DNS validation and interactive prompts
FORCE_MODE=false
FORCE_DOMAIN=""
FORCE_PORT=""
FORCE_TEMPLATE=""

# Manual SSL certificate paths (for wildcard/custom certs)
MANUAL_SSL_CERT=""
MANUAL_SSL_KEY=""

# Web Server Selection (caddy or nginx)
WEB_SERVER="caddy"
WEB_SERVER_EXPLICIT=false
WEB_SERVER_CONFIG_FILE=""

# HTTP/3 (QUIC) for Caddy — DISABLED by default.
# Reality forwards TCP only; advertising/serving QUIC on a TCP-only dest
# is a needless fingerprint. Enable explicitly with --h3 / --quic if wanted.
ENABLE_H3=false

# Per-install template mutation (anti-fingerprint) — ENABLED by default.
# Makes each install byte-unique (title/brand/colors/noise) and strips known
# provenance leaks (README, beacons, placeholder manifest). Disable: --no-randomize
RANDOMIZE_TEMPLATE=true

# Socket Configuration (nginx only)
# By default uses Unix socket for better performance
# Use --tcp flag to switch to TCP port
USE_SOCKET=true
SOCKET_MODE_FLAG=""   # "--tcp"/"--socket" when given; warned about if Caddy is used
SOCKET_PATH="/dev/shm/nginx.sock"

# Docker Configuration (will be set based on web server)
CONTAINER_NAME=""
VOLUME_PREFIX=""
CADDY_VERSION="2.11.4"
NGINX_VERSION="1.30.7-alpine"

# Paths Configuration (initialized by init_web_server_config)
APP_NAME="selfsteal"
APP_DIR=""
HTML_DIR=""
LOG_FILE="/var/log/selfsteal.log"

# Default Settings
DEFAULT_PORT="9443"

# Template Registry (id:folder:emoji:name)
declare -A TEMPLATE_FOLDERS=(
    ["1"]="10gag"
    ["2"]="convertit"
    ["3"]="converter"
    ["4"]="downloader"
    ["5"]="filecloud"
    ["6"]="games-site"
    ["7"]="modmanager"
    ["8"]="speedtest"
    ["9"]="YouTube"
    ["10"]="503-1"
    ["11"]="503-2"
)

declare -A TEMPLATE_NAMES=(
    ["1"]="😂 10gag - Сайт мемов"
    ["2"]="📁 Convertit - Конвертер файлов"
    ["3"]="🎬 Converter - Видеостудия-конвертер"
    ["4"]="⬇️ Downloader - Даунлоадер"
    ["5"]="☁️ FileCloud - Облачное хранилище"
    ["6"]="🎮 Games-site - Ретро игровой портал"
    ["7"]="🛠️ ModManager - Мод-менеджер для игр"
    ["8"]="🚀 SpeedTest - Спидтест"
    ["9"]="📺 YouTube - Видеохостинг с капчей"
    ["10"]="⚠️ 503 Error - Страница ошибки v1"
    ["11"]="⚠️ 503 Error - Страница ошибки v2"
)

# Color definitions
readonly RED='\033[0;31m'
readonly GREEN='\033[0;32m'
readonly YELLOW='\033[1;33m'
readonly BLUE='\033[0;34m'
readonly PURPLE='\033[0;35m'
readonly CYAN='\033[0;36m'
readonly WHITE='\033[1;37m'
readonly GRAY='\033[0;37m'
readonly NC='\033[0m' # No Color

# Logging functions
log_info() {
    echo -e "${WHITE}ℹ️  $*${NC}"
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [INFO] $*" >> "$LOG_FILE" 2>/dev/null || true
}

log_success() {
    echo -e "${GREEN}✅ $*${NC}"
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [SUCCESS] $*" >> "$LOG_FILE" 2>/dev/null || true
}

log_warning() {
    echo -e "${YELLOW}⚠️  $*${NC}"
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [WARNING] $*" >> "$LOG_FILE" 2>/dev/null || true
}

log_error() {
    echo -e "${RED}❌ $*${NC}" >&2
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [ERROR] $*" >> "$LOG_FILE" 2>/dev/null || true
}

# Error handler
cleanup_on_error() {
    local exit_code=$?
    if [ $exit_code -ne 0 ]; then
        log_error "Script terminated with error code: $exit_code"
    fi
}
trap cleanup_on_error EXIT

# Safe directory creation
create_dir_safe() {
    local dir="$1"
    if [ ! -d "$dir" ]; then
        mkdir -p "$dir" || { log_error "Failed to create directory: $dir"; return 1; }
    fi
    return 0
}

# ============================================
# Docker image acquisition (Docker Hub rate-limit / RU-block resilient)
# ============================================
# Mirrors tried (in order) when a direct Docker Hub pull fails:
#   - mirror.gcr.io        Google's pull-through cache of Docker Hub library
#                          images. Trusted, RU-reachable, and pulls do NOT count
#                          against Docker Hub rate limits. Tried first.
#   - the rest             RU-reachable community mirrors, last resort only
#                          (logged when used — they could substitute images).
# Each mirror image is re-tagged to the bare reference (caddy:TAG / nginx:TAG)
# so the unchanged docker-compose `image:` and `docker run ... validate` reuse
# the local image with no further registry I/O.
DOCKER_HUB_MIRRORS=("mirror.gcr.io" "dockerhub.timeweb.cloud" "huecker.io" "cr.yandex/mirror")

# ensure_image <bare-ref>   e.g. caddy:2.11.4  or  nginx:1.30.7-alpine
# Guarantees the bare ref exists locally. Returns 0 on success, 1 if the image
# cannot be obtained from Docker Hub or any mirror.
ensure_image() {
    local ref="$1"
    local repo="${ref%%:*}"
    local tag="${ref##*:}"

    # 0) Already present locally — nothing to do (idempotent, no network).
    if docker image inspect "$ref" >/dev/null 2>&1; then
        return 0
    fi

    log_info "Fetching Docker image: $ref"

    # 1) Direct pull — Docker Hub, or via `docker login` creds / daemon.json mirror.
    local out
    if out=$(docker pull "$ref" 2>&1); then
        return 0
    fi

    # Only fall back to mirrors for registry/rate-limit/network problems.
    if echo "$out" | grep -qiE 'pull rate limit|unauthenticated pull|toomanyrequests|error from registry|manifest unknown|manifest for .* not found|not found: manifest|no such host|connection refused|i/o timeout|timeout exceeded|tls handshake|denied|forbidden'; then
        log_warning "Direct pull of $ref failed (Docker Hub rate limit or block). Trying mirrors..."
    else
        log_error "docker pull failed for $ref:"
        echo "$out" | tail -3
        return 1
    fi

    # 2) Mirror fallback: pull via explicit registry path, then retag to bare ref.
    local mirror src
    for mirror in "${DOCKER_HUB_MIRRORS[@]}"; do
        if [ "$mirror" = "cr.yandex/mirror" ]; then
            src="$mirror/$repo:$tag"          # Yandex: no /library segment
        else
            src="$mirror/library/$repo:$tag"
        fi
        if docker pull "$src" >/dev/null 2>&1; then
            if docker tag "$src" "$ref" >/dev/null 2>&1; then
                docker rmi "$src" >/dev/null 2>&1 || true
                if [ "$mirror" = "mirror.gcr.io" ]; then
                    log_success "Image obtained via $mirror (Google cache): $ref"
                else
                    log_warning "Image obtained via fallback mirror '$mirror': $ref"
                fi
                return 0
            fi
        fi
    done

    log_error "Could not obtain image $ref from Docker Hub or any mirror."
    echo -e "${GRAY}   Options:${NC}"
    echo -e "${GRAY}     • docker login                                  # raises the pull limit${NC}"
    echo -e "${GRAY}     • add a registry mirror to /etc/docker/daemon.json, then: systemctl restart docker${NC}"
    echo -e "${GRAY}     • retry later (Docker Hub anonymous limit resets in ~6h)${NC}"
    return 1
}

# Ensure the image for the currently selected web server is present locally.
ensure_runtime_image() {
    if [ "$WEB_SERVER" = "nginx" ]; then
        ensure_image "nginx:${NGINX_VERSION}"
    else
        ensure_image "caddy:${CADDY_VERSION}"
    fi
}

report_nginx_version() {
    [[ "$WEB_SERVER" == nginx && -f "$APP_DIR/docker-compose.yml" ]] || return 0

    local output image major minor patch
    local version_pattern='^nginx version: nginx/([0-9]{1,4})\.([0-9]{1,4})\.([0-9]{1,4})([[:space:]]|$)'
    if output=$(docker exec "$CONTAINER_NAME" nginx -v 2>&1) &&
        [[ "$output" =~ $version_pattern ]]; then
        printf '   NGINX version: %s.%s.%s\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}"
        major=$((10#${BASH_REMATCH[1]}))
        minor=$((10#${BASH_REMATCH[2]}))
        patch=$((10#${BASH_REMATCH[3]}))

        # The stable fix does not cover mainline 1.31.0 through 1.31.8.
        if (( major < 1 || (major == 1 &&
            (minor < 30 || (minor == 30 && patch < 7) || (minor == 31 && patch < 9))) )); then
            echo -e "${YELLOW}⚠️  NGINX is below the nginx2root security fixes (stable 1.30.7, mainline 1.31.9).${NC}"
            printf '   Set the nginx service image to nginx:%s in %s/docker-compose.yml and recreate the container.\n' \
                "$NGINX_VERSION" "$APP_DIR"
        fi
        return 0
    fi

    echo -e "${YELLOW}⚠️  Could not verify the NGINX binary version in $CONTAINER_NAME.${NC}"
    if image=$(docker container inspect --format '{{.Config.Image}}' "$CONTAINER_NAME" 2>/dev/null) &&
        [ -n "$image" ]; then
        printf '   Container image: %s\n' "$image"
    elif image=$(cd "$APP_DIR" && docker compose config --images nginx 2>/dev/null) && [ -n "$image" ]; then
        printf '   Configured image: %s\n' "$image"
    fi
}

# ============================================
# ACME SSL Certificate Functions
# ============================================

# Check if acme.sh is installed
check_acme_installed() {
    if [ -f "$ACME_HOME/acme.sh" ]; then
        return 0
    fi
    return 1
}

# Build the ACME account contact address for a domain.
# The certificate domain is by definition a real registrable name, so it is
# always an address Let's Encrypt accepts. Empty output means "no contact".
acme_account_email() {
    local domain="${1:-}"
    domain="${domain#\*.}"   # *.example.com -> example.com
    if [ -n "$domain" ]; then
        echo "admin@$domain"
    fi
}

# Validate an address for use as an ACME account contact.
# Let's Encrypt rejects contacts whose domain has no valid public suffix, e.g.
# the "user35123@debian.debian" addresses older versions built from `hostname -f`.
acme_email_is_valid() {
    local email="${1:-}"
    [ -n "$email" ] || return 1

    # Shape: local-part@domain.tld
    if ! [[ "$email" =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]]; then
        return 1
    fi

    local local_part="${email%@*}"
    local domain_part="${email#*@}"
    local tld lower_tld reserved
    tld="${domain_part##*.}"
    lower_tld=$(printf '%s' "$tld" | tr 'A-Z' 'a-z')

    for reserved in $ACME_RESERVED_TLDS; do
        if [ "$lower_tld" = "$reserved" ]; then
            return 1
        fi
    done

    # Built from the machine hostname (debian.debian, srv1.localdomain, ...)
    local host_fqdn host_short
    host_fqdn=$(hostname -f 2>/dev/null || echo "")
    host_short=$(hostname 2>/dev/null || echo "")
    if [ -n "$host_fqdn" ] && [ "$domain_part" = "$host_fqdn" ]; then
        return 1
    fi
    if [ -n "$host_short" ] && [ "$domain_part" = "$host_short" ]; then
        return 1
    fi

    # Signature of the old generator: user<5 digits>@<single-word-ish host>
    if [[ "$local_part" =~ ^user[0-9]{5}$ ]] && [ "${domain_part%%.*}" = "${domain_part##*.}" ]; then
        return 1
    fi

    return 0
}

# Repair an unusable ACME account contact left behind by earlier versions.
# https://github.com/DigneZzZ/remnawave-scripts/issues/47
ensure_valid_acme_account() {
    local domain="${1:-}"
    local conf="$ACME_HOME/account.conf"

    check_acme_installed || return 0

    local current_email=""
    if [ -f "$conf" ]; then
        current_email=$(grep -m1 "^ACCOUNT_EMAIL=" "$conf" 2>/dev/null | cut -d'=' -f2- | tr -d "'\"" )
    fi

    if acme_email_is_valid "$current_email"; then
        [ "$DEBUG_MODE" = true ] && echo "DEBUG: ACME account email '$current_email' looks valid"
        return 0
    fi

    local new_email
    new_email=$(acme_account_email "$domain")

    if [ -n "$new_email" ]; then
        log_warning "ACME account email is not usable${current_email:+ ($current_email)}, replacing with $new_email"
    else
        log_warning "ACME account email is not usable${current_email:+ ($current_email)}, registering without a contact"
    fi

    # Rewrite ACCOUNT_EMAIL (rewrite the file rather than sed -i, which is not
    # portable and would silently leave the bad address in place)
    local tmp_conf="${conf}.tmp.$$"
    if [ -f "$conf" ]; then
        grep -v "^ACCOUNT_EMAIL=" "$conf" > "$tmp_conf" 2>/dev/null || true
    else
        : > "$tmp_conf"
    fi
    if [ -n "$new_email" ]; then
        echo "ACCOUNT_EMAIL='$new_email'" >> "$tmp_conf"
    fi
    if ! mv "$tmp_conf" "$conf"; then
        rm -f "$tmp_conf" 2>/dev/null || true
        log_error "Could not update $conf"
        return 1
    fi
    chmod 600 "$conf" 2>/dev/null || true

    # Drop the account cached under the rejected contact so acme.sh registers
    # a fresh one instead of replaying the same failure
    rm -rf "$ACME_HOME/ca/acme-v02.api.letsencrypt.org" 2>/dev/null || true

    # Register up front, so a contact problem is reported here instead of
    # being buried in the certificate issuance output
    local reg_args=(--register-account --server letsencrypt)
    [ -n "$new_email" ] && reg_args+=(-m "$new_email")

    local reg_output="" reg_code=0
    reg_output=$("$ACME_HOME/acme.sh" "${reg_args[@]}" 2>&1) || reg_code=$?

    if [ $reg_code -eq 0 ]; then
        log_success "ACME account registered"
        return 0
    fi

    log_error "Failed to register ACME account with Let's Encrypt"
    echo "$reg_output" | tail -10
    return 1
}

# acme.sh's installer refuses to run without crontab (it wants a renewal
# job) and setup_ssl_auto_renewal() writes the crontab itself, so cron must
# exist before acme.sh is touched. Only the Nginx auto-SSL path needs it;
# Caddy does its own ACME. Returns 0 when crontab is usable, 1 otherwise.
ensure_cron_installed() {
    if command -v crontab >/dev/null 2>&1 || command -v fcrontab >/dev/null 2>&1; then
        return 0
    fi

    log_info "Installing cron (acme.sh needs it for certificate auto-renewal)..."
    local installed=false
    if command -v apt-get >/dev/null 2>&1; then
        # A failed index refresh must not block the install (cron is in the base repo)
        apt-get update -qq >/dev/null 2>&1 || true
        if apt-get install -y -qq cron >/dev/null 2>&1; then
            systemctl enable --now cron >/dev/null 2>&1 || service cron start >/dev/null 2>&1 || true
            installed=true
        fi
    elif command -v dnf >/dev/null 2>&1; then
        if dnf install -y -q cronie >/dev/null 2>&1; then
            systemctl enable --now crond >/dev/null 2>&1 || service crond start >/dev/null 2>&1 || true
            installed=true
        fi
    elif command -v yum >/dev/null 2>&1; then
        if yum install -y -q cronie >/dev/null 2>&1; then
            systemctl enable --now crond >/dev/null 2>&1 || service crond start >/dev/null 2>&1 || true
            installed=true
        fi
    elif command -v pacman >/dev/null 2>&1; then
        if pacman -S --noconfirm --needed --quiet cronie >/dev/null 2>&1; then
            systemctl enable --now cronie >/dev/null 2>&1 || true
            installed=true
        fi
    elif command -v apk >/dev/null 2>&1; then
        if apk add --quiet cronie >/dev/null 2>&1; then
            rc-update add cronie default >/dev/null 2>&1 || true
            rc-service cronie start >/dev/null 2>&1 || true
            installed=true
        fi
    fi

    if [ "$installed" = true ] && command -v crontab >/dev/null 2>&1; then
        log_success "cron installed and enabled"
        return 0
    fi

    log_error "cron is not installed and could not be installed automatically"
    echo -e "${GRAY}   acme.sh refuses to install without it. Install cron, then run the command again:${NC}"
    if command -v apt-get >/dev/null 2>&1; then
        echo -e "${CYAN}     apt-get install -y cron${NC}"
    elif command -v dnf >/dev/null 2>&1; then
        echo -e "${CYAN}     dnf install -y cronie${NC}"
    elif command -v yum >/dev/null 2>&1; then
        echo -e "${CYAN}     yum install -y cronie${NC}"
    else
        echo -e "${CYAN}     install the 'cron' / 'cronie' package of your distribution${NC}"
    fi
    return 1
}

# Install acme.sh
# $1 - domain the certificate is for, used as the account contact domain
install_acme() {
    local domain="${1:-}"
    log_info "Installing acme.sh..."
    
    # Disable exit on error and pipefail for this function
    set +e
    set +o pipefail 2>/dev/null || true
    
    [ "$DEBUG_MODE" = true ] && echo "DEBUG: Starting install_acme, ACME_HOME=$ACME_HOME"
    
    # Check for required dependencies
    if ! command -v curl >/dev/null 2>&1; then
        log_error "curl is required for acme.sh installation"
        set -e
        set -o pipefail 2>/dev/null || true
        return 1
    fi

    # acme.sh --install exits 1 without crontab (unless --force), and the
    # renewal job is written to crontab later on — check before the
    # "already installed" shortcut so both paths are covered.
    if ! ensure_cron_installed; then
        [ "$DEBUG_MODE" = false ] && set -e
        [ "$DEBUG_MODE" = false ] && set -o pipefail 2>/dev/null || true
        return 1
    fi
    
    # Check if already installed
    if [ -f "$ACME_HOME/acme.sh" ]; then
        log_success "acme.sh is already installed"
        "$ACME_HOME/acme.sh" --set-default-ca --server letsencrypt >/dev/null 2>&1 || true
        set -e
        set -o pipefail 2>/dev/null || true
        return 0
    fi
    
    [ "$DEBUG_MODE" = true ] && echo "DEBUG: acme.sh not found at $ACME_HOME/acme.sh"
    
    # Account contact. Never derive it from the hostname: Let's Encrypt rejects
    # domains without a valid public suffix (debian.debian, srv.localdomain, ...)
    local acme_email
    acme_email=$(acme_account_email "$domain")
    
    if [ -n "$acme_email" ]; then
        echo -e "${GRAY}   Email: $acme_email${NC}"
    else
        echo -e "${GRAY}   Email: (none, account registered without a contact)${NC}"
    fi
    echo -e "${GRAY}   Downloading and installing acme.sh...${NC}"
    
    # Download script first, then execute (more reliable than pipe)
    local temp_script="/tmp/acme_install_$$.sh"
    local install_output=""
    local install_exit_code=0
    
    [ "$DEBUG_MODE" = true ] && echo "DEBUG: Downloading from https://get.acme.sh to $temp_script"
    
    if curl -sS --connect-timeout 30 --max-time 60 https://get.acme.sh -o "$temp_script" 2>/dev/null; then
        if [ -s "$temp_script" ]; then
            echo -e "${GRAY}   Running acme.sh installer...${NC}"
            [ "$DEBUG_MODE" = true ] && echo "DEBUG: Script size: $(wc -c < "$temp_script") bytes"
            
            if [ -n "$acme_email" ]; then
                install_output=$(sh "$temp_script" email="$acme_email" 2>&1) || install_exit_code=$?
            else
                install_output=$(sh "$temp_script" 2>&1) || install_exit_code=$?
            fi
            echo -e "${GRAY}   Installer finished with code: $install_exit_code${NC}"
            
            [ "$DEBUG_MODE" = true ] && echo "DEBUG: Install output:"
            [ "$DEBUG_MODE" = true ] && echo "$install_output"
        else
            echo -e "${YELLOW}   Downloaded script is empty${NC}"
        fi
    else
        echo -e "${YELLOW}   Failed to download from get.acme.sh${NC}"
    fi
    rm -f "$temp_script"
    
    # Note: Don't source .bashrc directly - it contains 'return' for non-interactive shells
    # which would terminate the entire script. Instead, just search for acme.sh in known paths.
    
    [ "$DEBUG_MODE" = true ] && echo "DEBUG: Checking for acme.sh at $ACME_HOME/acme.sh"
    [ "$DEBUG_MODE" = true ] && echo "DEBUG: HOME=$HOME"
    [ "$DEBUG_MODE" = true ] && { ls -la "$ACME_HOME/" 2>/dev/null || echo "DEBUG: $ACME_HOME does not exist"; }
    
    # Check multiple possible locations
    local acme_found=false
    for acme_path in "$ACME_HOME/acme.sh" "$HOME/.acme.sh/acme.sh" "/root/.acme.sh/acme.sh"; do
        [ "$DEBUG_MODE" = true ] && echo "DEBUG: Checking $acme_path"
        if [ -f "$acme_path" ]; then
            ACME_HOME=$(dirname "$acme_path")
            acme_found=true
            [ "$DEBUG_MODE" = true ] && echo "DEBUG: Found at $acme_path, setting ACME_HOME=$ACME_HOME"
            break
        fi
    done
    
    if [ "$acme_found" = true ]; then
        log_success "acme.sh installed successfully"
        
        # Set default CA to Let's Encrypt
        "$ACME_HOME/acme.sh" --set-default-ca --server letsencrypt >/dev/null 2>&1 || true
        
        [ "$DEBUG_MODE" = false ] && set -e
        [ "$DEBUG_MODE" = false ] && set -o pipefail 2>/dev/null || true
        return 0
    fi
    
    # If first method failed, try git clone method
    log_warning "First method failed, trying git clone method..."
    
    if command -v git >/dev/null 2>&1; then
        local temp_dir="/tmp/acme_git_$$"
        rm -rf "$temp_dir"
        
        echo -e "${GRAY}   Cloning acme.sh repository...${NC}"
        if git clone --depth 1 https://github.com/acmesh-official/acme.sh.git "$temp_dir" 2>/dev/null; then
            cd "$temp_dir" || true
            echo -e "${GRAY}   Running installer from git...${NC}"
            if [ -n "$acme_email" ]; then
                install_output=$(./acme.sh --install -m "$acme_email" 2>&1) || install_exit_code=$?
            else
                install_output=$(./acme.sh --install 2>&1) || install_exit_code=$?
            fi
            echo -e "${GRAY}   Git installer finished with code: $install_exit_code${NC}"
            [ "$DEBUG_MODE" = true ] && echo "DEBUG: Git install output: $install_output"
            cd - >/dev/null || true
            rm -rf "$temp_dir"
            
            # Note: Don't source .bashrc - it would terminate the script
            # Just search for acme.sh in known paths below.
            
            # Check again in multiple locations
            for acme_path in "$ACME_HOME/acme.sh" "$HOME/.acme.sh/acme.sh" "/root/.acme.sh/acme.sh"; do
                if [ -f "$acme_path" ]; then
                    ACME_HOME=$(dirname "$acme_path")
                    log_success "acme.sh installed successfully via git"
                    "$ACME_HOME/acme.sh" --set-default-ca --server letsencrypt >/dev/null 2>&1 || true
                    [ "$DEBUG_MODE" = false ] && set -e
                    [ "$DEBUG_MODE" = false ] && set -o pipefail 2>/dev/null || true
                    return 0
                fi
            done
        else
            echo -e "${YELLOW}   Git clone failed${NC}"
        fi
        rm -rf "$temp_dir"
    else
        echo -e "${YELLOW}   Git not available for fallback${NC}"
    fi
    
    log_error "Failed to install acme.sh"
    if [ -n "${install_output:-}" ]; then
        echo -e "${YELLOW}Installation output:${NC}"
        echo "$install_output" | tail -20
    fi
    [ "$DEBUG_MODE" = false ] && set -e
    [ "$DEBUG_MODE" = false ] && set -o pipefail 2>/dev/null || true
    return 1
}

# ============================================
# Remnanode Socket Integration Functions
# ============================================

# Check if container has /dev/shm volume mounted
check_container_shm_volume() {
    local container_name="$1"
    
    if ! docker inspect "$container_name" >/dev/null 2>&1; then
        return 1
    fi
    
    # Check if /dev/shm is mounted from host
    if docker inspect "$container_name" --format '{{range .Mounts}}{{.Source}}:{{.Destination}} {{end}}' 2>/dev/null | grep -q "/dev/shm:/dev/shm"; then
        return 0
    fi
    
    # Also check Binds format
    if docker inspect "$container_name" --format '{{json .HostConfig.Binds}}' 2>/dev/null | grep -q "/dev/shm:/dev/shm"; then
        return 0
    fi
    
    return 1
}

# Detect if remnanode was installed by our script
detect_remnanode_installation() {
    # Check standard path from remnanode.sh
    if [ -f "/opt/remnanode/docker-compose.yml" ]; then
        echo "/opt/remnanode"
        return 0
    fi
    
    # Try to find remnanode container and its compose file
    if docker ps -a --format '{{.Names}}' 2>/dev/null | grep -q "^remnanode$"; then
        # Check common paths
        for path in "/opt/remnanode" "/root/remnanode" "/home/*/remnanode"; do
            if [ -f "$path/docker-compose.yml" ]; then
                echo "$path"
                return 0
            fi
        done
    fi
    
    return 1
}

# Check if /dev/shm volume is already configured in docker-compose.yml
check_shm_in_compose() {
    local compose_file="$1"
    
    # Check for uncommented /dev/shm mount
    if grep -qE "^[[:space:]]*-[[:space:]]*/dev/shm:/dev/shm" "$compose_file"; then
        echo "active"
        return 0
    fi
    
    # Check for commented /dev/shm mount
    if grep -qE "^[[:space:]]*#.*-[[:space:]]*/dev/shm:/dev/shm" "$compose_file"; then
        echo "commented"
        return 0
    fi
    
    echo "missing"
    return 0
}

# Uncomment /dev/shm volume in docker-compose.yml
uncomment_shm_volume() {
    local compose_file="$1"
    local backup_file="${compose_file}.backup.$(date +%Y%m%d_%H%M%S)"
    
    # Create backup
    cp "$compose_file" "$backup_file"
    log_info "Created backup: $backup_file"
    
    # First, check if 'volumes:' is also commented and uncomment it
    if grep -qE "^[[:space:]]*#[[:space:]]*volumes:" "$compose_file"; then
        sed -i 's|^[[:space:]]*#[[:space:]]*\(volumes:\)|    \1|' "$compose_file"
    fi
    
    # Then uncomment the /dev/shm line
    sed -i 's|^[[:space:]]*#[[:space:]]*\(-[[:space:]]*/dev/shm:/dev/shm.*\)|      \1|' "$compose_file"
    
    # Validate the modified compose file
    if docker compose -f "$compose_file" config >/dev/null 2>&1; then
        log_success "Uncommented /dev/shm volume in docker-compose.yml"
        return 0
    else
        log_error "Failed to validate modified docker-compose.yml, restoring backup"
        mv "$backup_file" "$compose_file"
        return 1
    fi
}

# Add /dev/shm volume to docker-compose.yml
add_shm_volume_to_compose() {
    local compose_file="$1"
    local backup_file="${compose_file}.backup.$(date +%Y%m%d_%H%M%S)"
    
    # First check current state
    local shm_state=$(check_shm_in_compose "$compose_file")
    
    case "$shm_state" in
        "active")
            log_success "/dev/shm volume is already configured"
            return 0
            ;;
        "commented")
            log_info "Found commented /dev/shm volume, uncommenting..."
            uncomment_shm_volume "$compose_file"
            return $?
            ;;
        "missing")
            log_info "Adding /dev/shm volume to docker-compose.yml..."
            ;;
    esac
    
    # Create backup
    cp "$compose_file" "$backup_file"
    log_info "Created backup: $backup_file"
    
    # Check if volumes section exists (uncommented)
    if grep -qE "^[[:space:]]+volumes:" "$compose_file"; then
        # Volumes section exists - add /dev/shm after it
        sed -i '/^[[:space:]]*volumes:/a\      - /dev/shm:/dev/shm' "$compose_file"
    # Check if volumes section exists but commented
    elif grep -qE "^[[:space:]]*#[[:space:]]*volumes:" "$compose_file"; then
        # Uncomment volumes and add /dev/shm
        sed -i 's|^[[:space:]]*#[[:space:]]*\(volumes:\)|\    \1|' "$compose_file"
        sed -i '/^[[:space:]]*volumes:/a\      - /dev/shm:/dev/shm' "$compose_file"
    else
        # No volumes section - add it before network_mode or restart
        if grep -q "^[[:space:]]*network_mode:" "$compose_file"; then
            sed -i '/^[[:space:]]*network_mode:/i\    volumes:\n      - /dev/shm:/dev/shm' "$compose_file"
        elif grep -q "^[[:space:]]*restart:" "$compose_file"; then
            sed -i '/^[[:space:]]*restart:/i\    volumes:\n      - /dev/shm:/dev/shm' "$compose_file"
        else
            # Append at the end of service definition
            echo "    volumes:" >> "$compose_file"
            echo "      - /dev/shm:/dev/shm" >> "$compose_file"
        fi
    fi
    
    # Validate the modified compose file
    if docker compose -f "$compose_file" config >/dev/null 2>&1; then
        log_success "docker-compose.yml updated successfully"
        return 0
    else
        log_error "Failed to validate modified docker-compose.yml, restoring backup"
        mv "$backup_file" "$compose_file"
        return 1
    fi
}

# Configure remnanode for socket access
configure_remnanode_socket() {
    echo
    echo -e "${CYAN}🔍 Checking Xray/Remnanode Socket Configuration${NC}"
    echo -e "${GRAY}───────────────────────────────────────${NC}"
    
    # Only relevant for socket mode
    if [ "$USE_SOCKET" != true ]; then
        echo -e "${GRAY}   ℹ️  TCP mode - socket configuration not needed${NC}"
        return 0
    fi
    
    # Find containers that might need socket access
    local xray_containers=$(docker ps --format '{{.Names}}' 2>/dev/null | grep -E "remnanode|xray|marzban" || true)
    
    if [ -z "$xray_containers" ]; then
        echo -e "${GRAY}   ℹ️  No Xray containers detected${NC}"
        echo -e "${GRAY}   When you install Xray, ensure /dev/shm is mounted${NC}"
        return 0
    fi
    
    for container in $xray_containers; do
        echo -e "${GRAY}   Checking container: ${WHITE}$container${NC}"
        
        if check_container_shm_volume "$container"; then
            echo -e "${GREEN}   ✅ $container has /dev/shm mounted${NC}"
            continue
        fi
        
        echo -e "${YELLOW}   ⚠️  $container does NOT have /dev/shm mounted${NC}"
        echo -e "${GRAY}   Socket path: $SOCKET_PATH${NC}"
        echo
        
        # Try to detect if it's our remnanode installation
        local remnanode_path=$(detect_remnanode_installation)
        
        if [ -n "$remnanode_path" ] && [ -f "$remnanode_path/docker-compose.yml" ]; then
            echo -e "${CYAN}   📦 Detected remnanode installation at: $remnanode_path${NC}"
            
            # Check current state in docker-compose.yml
            local shm_state=$(check_shm_in_compose "$remnanode_path/docker-compose.yml")
            
            case "$shm_state" in
                "active")
                    echo -e "${GREEN}   ✅ /dev/shm is already configured in docker-compose.yml${NC}"
                    echo -e "${YELLOW}   ⚠️  But container doesn't have it mounted. Needs restart.${NC}"
                    echo
                    echo -e "${CYAN}   Options:${NC}"
                    echo -e "${WHITE}   1)${NC} ${GRAY}Restart container now${NC}"
                    echo -e "${WHITE}   2)${NC} ${GRAY}Skip (restart later)${NC}"
                    echo
                    
                    local choice
                    read -p "$(echo -e "${CYAN}   Select option [1-2]: ${NC}")" choice
                    
                    if [ "$choice" = "1" ]; then
                        echo
                        log_info "Restarting $container..."
                        cd "$remnanode_path"
                        if docker compose down && docker compose up -d; then
                            log_success "$container restarted"
                            sleep 2
                            if check_container_shm_volume "$container"; then
                                echo -e "${GREEN}   ✅ Verified: /dev/shm is now accessible${NC}"
                            fi
                        else
                            log_error "Failed to restart $container"
                        fi
                        cd - >/dev/null
                    fi
                    continue
                    ;;
                "commented")
                    echo -e "${YELLOW}   ℹ️  /dev/shm volume is configured but commented out${NC}"
                    echo
                    echo -e "${CYAN}   Options:${NC}"
                    echo -e "${WHITE}   1)${NC} ${GRAY}Uncomment and restart automatically${NC}"
                    echo -e "${WHITE}   2)${NC} ${GRAY}Show manual instructions${NC}"
                    echo -e "${WHITE}   3)${NC} ${GRAY}Skip (configure later)${NC}"
                    ;;
                "missing")
                    echo
                    echo -e "${WHITE}   The container '$container' needs access to the socket file.${NC}"
                    echo -e "${WHITE}   To fix this, /dev/shm must be mounted in the container.${NC}"
                    echo
                    echo -e "${CYAN}   Options:${NC}"
                    echo -e "${WHITE}   1)${NC} ${GRAY}Fix automatically (modify docker-compose.yml and restart)${NC}"
                    echo -e "${WHITE}   2)${NC} ${GRAY}Show manual instructions${NC}"
                    echo -e "${WHITE}   3)${NC} ${GRAY}Skip (configure later)${NC}"
                    ;;
            esac
            echo
            
            local choice
            read -p "$(echo -e "${CYAN}   Select option [1-3]: ${NC}")" choice
            
            case "$choice" in
                1)
                    echo
                    log_info "Modifying $remnanode_path/docker-compose.yml..."
                    
                    if add_shm_volume_to_compose "$remnanode_path/docker-compose.yml"; then
                        echo
                        log_info "Restarting $container..."
                        
                        cd "$remnanode_path"
                        if docker compose down && docker compose up -d; then
                            log_success "$container restarted with /dev/shm mounted"
                            
                            # Verify the fix
                            sleep 2
                            if check_container_shm_volume "$container"; then
                                echo -e "${GREEN}   ✅ Verified: /dev/shm is now accessible${NC}"
                            fi
                        else
                            log_error "Failed to restart $container"
                            echo -e "${YELLOW}   Please restart manually: cd $remnanode_path && docker compose up -d${NC}"
                        fi
                        cd - >/dev/null
                    fi
                    ;;
                2)
                    echo
                    echo -e "${WHITE}   📋 Manual Instructions:${NC}"
                    echo -e "${GRAY}   ─────────────────────────────────────${NC}"
                    echo -e "${GRAY}   1. Edit docker-compose.yml:${NC}"
                    echo -e "${CYAN}      nano $remnanode_path/docker-compose.yml${NC}"
                    echo
                    echo -e "${GRAY}   2. Add to the volumes section:${NC}"
                    echo -e "${WHITE}      volumes:${NC}"
                    echo -e "${CYAN}        - /dev/shm:/dev/shm${NC}"
                    echo
                    echo -e "${GRAY}   3. Restart the container:${NC}"
                    echo -e "${CYAN}      cd $remnanode_path && docker compose down && docker compose up -d${NC}"
                    echo -e "${GRAY}   ─────────────────────────────────────${NC}"
                    ;;
                3|*)
                    echo -e "${GRAY}   Skipped. Remember to configure socket access later.${NC}"
                    ;;
            esac
        else
            # Unknown installation - show generic instructions
            echo -e "${YELLOW}   ⚠️  Could not detect docker-compose.yml location${NC}"
            echo
            echo -e "${WHITE}   To enable socket access, add this volume to your Xray container:${NC}"
            echo -e "${CYAN}      - /dev/shm:/dev/shm${NC}"
            echo
            echo -e "${WHITE}   Then restart the container.${NC}"
        fi
        
        echo
    done
    
    return 0
}

# ============================================
# Certificate issuance for Nginx (acme.sh)
# ============================================
# Method order (#59): HTTP-01 first, TLS-ALPN-01 only as a fallback.
#   1. Nginx already serves :80   -> --webroot (no downtime, 443 untouched)
#   2. port 80 is free            -> --standalone (HTTP-01 on :80)
#   3. otherwise, or HTTP-01 could not reach this server
#                                 -> --alpn --tlsport P (never together with
#                                    --standalone) behind a temporary, tagged
#                                    443 -> P REDIRECT
# Once Nginx is up, standalone/ALPN certificates are switched to webroot, so
# renewals neither stop Nginx nor touch Xray's port 443.

# Listening TCP sockets on a port, as ss prints them (empty when free)
port_listeners() {
    local port="$1"
    ss -ltnp 2>/dev/null | awk -v p="$port" 'NR > 1 { n = split($4, a, ":"); if (a[n] == p) print }' || true
}

port_is_busy() {
    [ -n "$(port_listeners "$1")" ]
}

# Who holds a port: process names from ss, or the bound address
port_holder() {
    local lines procs
    lines=$(port_listeners "$1")
    [ -n "$lines" ] || return 1
    procs=$(printf '%s\n' "$lines" | grep -oE '\("[^"]+",pid=[0-9]+' | tr -d '("' | sed 's/,pid=/ pid /' | awk '!seen[$0]++' | tr '\n' ',' | sed 's/,$//; s/,/, /g') || procs=""
    if [ -n "$procs" ]; then
        echo "$procs"
    else
        printf '%s\n' "$lines" | awk 'NR == 1 { print $4 }'
    fi
}

# Advisory firewall check for an inbound TCP port. Prints a hint and returns
# 1 when ufw, firewalld or iptables look like they block it. Only a hint:
# port ranges, custom chains, nftables or a provider firewall are not seen.
check_firewall_port() {
    local port="$1"
    local firewall_issues=""

    # UFW
    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
        if ! ufw status 2>/dev/null | grep -qE "^$port(/tcp)?[[:space:]]+ALLOW"; then
            firewall_issues="ufw"
            log_warning "UFW is active and port $port may be blocked"
            log_info "To open: ufw allow $port/tcp"
        fi
    fi

    # firewalld
    if command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active firewalld >/dev/null 2>&1; then
        local fw_open=false
        if firewall-cmd --list-ports 2>/dev/null | grep -qE "(^|[[:space:]])$port/tcp"; then
            fw_open=true
        elif [ "$port" = "80" ] && firewall-cmd --list-services 2>/dev/null | grep -qw "http"; then
            fw_open=true
        fi
        if [ "$fw_open" != true ]; then
            [ -n "$firewall_issues" ] && firewall_issues="$firewall_issues, "
            firewall_issues="${firewall_issues}firewalld"
            log_warning "firewalld is active and port $port may be blocked"
            log_info "To open: firewall-cmd --add-port=$port/tcp --permanent && firewall-cmd --reload"
        fi
    fi

    # iptables: only suspicious when INPUT drops something at all (policy or
    # a DROP/REJECT rule); then an explicit ACCEPT for the port is expected
    if command -v iptables >/dev/null 2>&1; then
        local rules policy
        rules=$(iptables -w -S INPUT 2>/dev/null) || rules=""
        if [ -n "$rules" ]; then
            policy=$(printf '%s\n' "$rules" | awk '$1 == "-P" { print $3; exit }')
            if [ "${policy:-ACCEPT}" != "ACCEPT" ] || printf '%s\n' "$rules" | grep -qE -- '-j (DROP|REJECT)'; then
                if ! iptables -w -C INPUT -p tcp --dport "$port" -j ACCEPT >/dev/null 2>&1; then
                    [ -n "$firewall_issues" ] && firewall_issues="$firewall_issues, "
                    firewall_issues="${firewall_issues}iptables"
                    log_warning "iptables may be blocking port $port (no ACCEPT rule for it, INPUT drops traffic)"
                    log_info "To open: iptables -I INPUT -p tcp --dport $port -j ACCEPT"
                fi
            fi
        fi
    fi

    if [ -n "$firewall_issues" ]; then
        echo -e "${GRAY}   (advisory: a provider/cloud firewall must allow port $port as well)${NC}"
        return 1
    fi
    return 0
}

# --- acme.sh output: full log on disk, the reason on screen -----------------

acme_log_prepare() {
    local dir size
    dir=$(dirname "$ACME_LOG_FILE")
    [ -d "$dir" ] || mkdir -p "$dir" 2>/dev/null || true
    if [ -f "$ACME_LOG_FILE" ]; then
        size=$(wc -c < "$ACME_LOG_FILE" 2>/dev/null | tr -d ' ') || size=0
        if [ "${size:-0}" -gt 1048576 ]; then
            mv -f "$ACME_LOG_FILE" "$ACME_LOG_FILE.1" 2>/dev/null || : > "$ACME_LOG_FILE"
        fi
    fi
    ( umask 077; [ -e "$ACME_LOG_FILE" ] || : > "$ACME_LOG_FILE" ) 2>/dev/null || true
    chmod 600 "$ACME_LOG_FILE" 2>/dev/null || true
    [ -f "$ACME_LOG_FILE.1" ] && chmod 600 "$ACME_LOG_FILE.1" 2>/dev/null
    return 0
}

# Run acme.sh; the full output goes to ACME_LOG_FILE and ACME_LAST_OUTPUT.
# --debug only with selfsteal --debug (its tail is socat build info, #59).
acme_run() {
    local rc=0
    local args=("$@")
    [ "$DEBUG_MODE" = true ] && args+=(--debug 2)
    acme_log_prepare
    ACME_RUN_TMP=$(mktemp 2>/dev/null) || ACME_RUN_TMP="/tmp/selfsteal-acme.$$"
    "$ACME_HOME/acme.sh" "${args[@]}" > "$ACME_RUN_TMP" 2>&1 || rc=$?
    ACME_LAST_OUTPUT=$(cat "$ACME_RUN_TMP" 2>/dev/null) || ACME_LAST_OUTPUT=""
    {
        printf '\n===== %s acme.sh %s (exit %s) =====\n' "$(date '+%Y-%m-%d %H:%M:%S')" "${args[*]}" "$rc"
        cat "$ACME_RUN_TMP"
    } >> "$ACME_LOG_FILE" 2>/dev/null || true
    rm -f "$ACME_RUN_TMP"
    ACME_RUN_TMP=""
    return $rc
}

# account | ratelimit | caa | dns | port | reachability | network | client
# "reachability" needs the CA's own verdict on a challenge; a bare "timed out"
# or "connection refused" is our connection to the CA ("network").
acme_classify_error() {
    local out
    out=$(printf '%s\n' "${1:-}" | grep -v '^#define') || out=""
    if printf '%s' "$out" | grep -qiE 'rateLimited|too many (certificates|failed authori[sz]ations|new orders|registrations)'; then
        echo "ratelimit"
    elif printf '%s' "$out" | grep -qiE 'invalidContact|invalidEmail|contact email has invalid domain|valid public suffix|accountDoesNotExist|externalAccountRequired'; then
        echo "account"
    elif printf '%s' "$out" | grep -qiE 'acme:error:caa|CAA record'; then
        echo "caa"
    elif printf '%s' "$out" | grep -qiE 'acme:error:dns|DNS problem|NXDOMAIN|no valid (A|AAAA) records|rejectedIdentifier'; then
        echo "dns"
    elif printf '%s' "$out" | grep -qiE 'is already used by|Address already in use|Can not listen|Please stop it first'; then
        echo "port"
    elif printf '%s' "$out" | grep -qiE 'acme:error:(connection|unauthorized|tls|incorrectResponse)|Timeout during connect|Invalid response from|Verify error|Invalid status[.,] Verification error'; then
        echo "reachability"
    elif printf '%s' "$out" | grep -qiE 'Cannot init API|error code: [0-9]|Could not get nonce|Could not resolve host|curl: \([0-9]+\)|Connection refused|Connection reset|No route to host|Network is unreachable|timed out'; then
        # This server could not talk to the CA: no challenge took place
        echo "network"
    elif printf '%s' "$out" | grep -qiE 'Register account Error|Create new account error|Can not (create|register) account'; then
        echo "account"
    else
        echo "client"
    fi
}

# The lines that carry the actual reason, without colours, keys or socat noise
acme_key_lines() {
    local esc
    esc=$(printf '\033')
    printf '%s\n' "${1:-}" | sed "s/${esc}\[[0-9;]*m//g" \
        | grep -E 'urn:ietf:params:acme:error:|Verify error|Timeout during connect|rateLimited|DNS problem|Connection refused|already used by|Address already in use|Invalid response|"detail"|Register account Error|Can not listen|Cannot init API|curl: |error' \
        | grep -vE '^#define|PRIVATE KEY|BEGIN |_debug|socat' \
        | awk '!seen[$0]++' | head -n 8 | cut -c1-300 || true
}

acme_report_failure() {
    local category="${1:-client}" out="${2:-}" domain="${3:-the domain}"
    echo
    case "$category" in
        account)
            log_error "Let's Encrypt rejected the ACME account (contact e-mail / registration) - not a port problem"
            echo -e "${GRAY}   Fix it and run the command again:${NC}"
            echo -e "${GRAY}      rm -rf $ACME_HOME/ca/acme-v02.api.letsencrypt.org${NC}"
            echo -e "${GRAY}      $ACME_HOME/acme.sh --register-account -m <your-email>${NC}"
            ;;
        ratelimit)
            log_error "Let's Encrypt rate limit reached - retrying now will not help"
            echo -e "${GRAY}   Wait for the limit to reset: https://letsencrypt.org/docs/rate-limits/${NC}"
            ;;
        caa)
            log_error "A CAA DNS record of $domain does not allow Let's Encrypt"
            echo -e "${GRAY}   Add 'CAA 0 issue \"letsencrypt.org\"' or remove the CAA record${NC}"
            ;;
        dns)
            log_error "DNS problem: Let's Encrypt could not resolve $domain correctly"
            echo -e "${GRAY}   Check the A (and AAAA) records: dig +short A $domain; dig +short AAAA $domain${NC}"
            ;;
        port)
            log_error "acme.sh could not listen on the challenge port (already in use)"
            ;;
        reachability)
            log_error "Let's Encrypt could not reach this server for the challenge"
            echo -e "${GRAY}   Open port 80 (HTTP-01) in every firewall, including the provider's; check that A/AAAA point here${NC}"
            ;;
        network)
            log_error "This server could not reach the Let's Encrypt API (outbound network problem)"
            echo -e "${GRAY}   Check outbound HTTPS and DNS: curl -sSI https://acme-v02.api.letsencrypt.org/directory${NC}"
            ;;
        redirect)
            log_error "The temporary 443 redirect for TLS-ALPN could not be set up"
            ;;
        *)
            log_error "acme.sh failed"
            ;;
    esac
    local lines
    lines=$(acme_key_lines "$out")
    if [ -n "$lines" ]; then
        echo -e "${YELLOW}   acme.sh says:${NC}"
        printf '%s\n' "$lines" | sed 's/^/      /'
    fi
    echo -e "${GRAY}   Full acme.sh output: $ACME_LOG_FILE${NC}"
}

# Checklist after a failed Nginx certificate request
show_acme_troubleshooting() {
    local domain="${1:-<domain>}"
    local alpn_port="${ACME_PORT:-${ACME_FALLBACK_PORTS[0]}}"
    echo
    echo -e "${WHITE}Troubleshooting:${NC}"
    echo
    echo -e "${YELLOW}   1. Port 80 must be reachable from the Internet (HTTP-01):${NC}"
    echo -e "${GRAY}      ufw allow 80/tcp  OR  iptables -I INPUT -p tcp --dport 80 -j ACCEPT${NC}"
    echo -e "${GRAY}      and the provider's/cloud firewall; nothing else may listen on it: ss -ltnp 'sport = :80'${NC}"
    echo
    echo -e "${YELLOW}   2. DNS must point to this server:${NC}"
    echo -e "${GRAY}      dig +short A $domain     → this server's IPv4${NC}"
    echo -e "${GRAY}      dig +short AAAA $domain  → empty, or this server's IPv6${NC}"
    echo
    echo -e "${YELLOW}   3. The real error is in the acme.sh log:${NC}"
    echo -e "${GRAY}      less $ACME_LOG_FILE${NC}"
    echo
    echo -e "${YELLOW}   4. TLS-ALPN fallback (only when port 80 cannot be used):${NC}"
    echo -e "${GRAY}      port $alpn_port must be free and open (ufw allow $alpn_port/tcp), iptables nat available;${NC}"
    echo -e "${GRAY}      another port: --acme-port <port>${NC}"
    echo
    echo -e "${YELLOW}   5. Let's Encrypt rate limits: https://letsencrypt.org/docs/rate-limits/${NC}"
    echo
}

# --- acme.sh domain configuration ------------------------------------------

# --ecc for a conf in an _ecc directory. acme.sh picks the RSA directory when
# both exist, even one left by a failed attempt. Sets ACME_KEY_ARGS.
acme_key_args() {
    ACME_KEY_ARGS=()
    case "$(dirname "$1")" in
        *_ecc) ACME_KEY_ARGS=(--ecc) ;;
    esac
}

# Certificate and key exist and belong together
cert_pair_ok() {
    local cert="$1" key="$2" cert_pub key_pub
    [ -s "$cert" ] && [ -s "$key" ] || return 1
    cert_pub=$(openssl x509 -pubkey -noout -in "$cert" 2>/dev/null) || return 1
    key_pub=$(openssl pkey -pubout -passin pass: -in "$key" 2>/dev/null) || return 1
    [ -n "$cert_pub" ] && [ "$cert_pub" = "$key_pub" ]
}

cert_fingerprint() {
    openssl x509 -fingerprint -sha256 -noout -in "$1" 2>/dev/null
}

# Epoch of notBefore ($2 = startdate) or notAfter (enddate); 0 if unreadable
cert_epoch() {
    local d
    d=$(openssl x509 "-$2" -noout -in "$1" 2>/dev/null | cut -d= -f2) || d=""
    [ -n "$d" ] || { echo 0; return 0; }
    date -d "$d" +%s 2>/dev/null || date -j -f "%b %d %H:%M:%S %Y %Z" "$d" +%s 2>/dev/null || echo 0
}

# Confs of certificates acme.sh really issued for the domain: fullchain.cer
# and key present, matching, covering the domain (expired ones included). A
# failed issuance leaves only a conf and a key - that is not a certificate.
acme_issued_confs() {
    local d="$1" dir
    for dir in "$ACME_HOME/$d" "$ACME_HOME/${d}_ecc"; do
        [ -f "$dir/$d.conf" ] || continue
        cert_pair_ok "$dir/fullchain.cer" "$dir/$d.key" || continue
        case "$(classify_domain_certificate "$dir/fullchain.cer" "$d")" in
            valid:*|warning:*|expiring_soon:*|expired) echo "$dir/$d.conf" ;;
        esac
    done
    return 0
}

# The conf whose certificate may be installed: issued and unexpired; the one
# matching the installed certificate ($2) first, else the longest-lived.
acme_usable_conf() {
    local d="$1" installed="${2:-}" conf cert end best="" best_end=0 fp=""
    [ -s "$installed" ] && fp=$(cert_fingerprint "$installed")
    while IFS= read -r conf; do
        [ -n "$conf" ] || continue
        cert="$(dirname "$conf")/fullchain.cer"
        [ "$(classify_domain_certificate "$cert" "$d")" = "expired" ] && continue
        if [ -n "$fp" ] && [ "$(cert_fingerprint "$cert")" = "$fp" ]; then
            echo "$conf"
            return 0
        fi
        end=$(cert_epoch "$cert" enddate)
        if [ -z "$best" ] || [ "$end" -gt "$best_end" ]; then
            best="$conf"
            best_end="$end"
        fi
    done < <(acme_issued_confs "$d")
    [ -n "$best" ] || return 1
    echo "$best"
}

# A working, CA-issued certificate in ssl_dir that is at least as new as
# acme.sh's: nothing to install.
acme_installed_is_current() {
    local conf="$1" ssl_dir="$2" domain="$3" cert
    cert="$(dirname "$conf")/fullchain.cer"
    cert_pair_ok "$ssl_dir/fullchain.crt" "$ssl_dir/private.key" || return 1
    case "$(classify_domain_certificate "$ssl_dir/fullchain.crt" "$domain")" in
        valid:*|warning:*|expiring_soon:*) ;;
        *) return 1 ;;
    esac
    [ "$(cert_epoch "$ssl_dir/fullchain.crt" startdate)" -ge "$(cert_epoch "$cert" startdate)" ]
}

acme_conf_get() {
    local v
    v=$(grep -m1 "^$2=" "$1" 2>/dev/null | cut -d= -f2-) || v=""
    v=${v#\'}; v=${v%\'}; v=${v#\"}; v=${v%\"}
    printf '%s' "$v"
}

# Challenge acme.sh really uses for a single-domain cert: the first field of
# Le_Webroot ('no,alpn' from the old --standalone --alpn args is standalone)
acme_conf_method() {
    local wr
    wr=$(acme_conf_get "$1" Le_Webroot)
    wr=${wr%%,*}
    case "$wr" in
        "")    echo "unknown" ;;
        no)    echo "standalone" ;;
        alpn)  echo "alpn" ;;
        dns*)  echo "dns" ;;
        *)     echo "webroot" ;;
    esac
}

# Make renewals use the webroot: Le_Webroot=<dir>, no Le_TLSPort
acme_conf_set_webroot() {
    local conf="$1" webroot="$2" tmp
    tmp="$conf.selfsteal.$$"
    if ! { grep -vE '^(Le_Webroot|Le_TLSPort)=' "$conf" || true; printf "Le_Webroot='%s'\n" "$webroot"; } > "$tmp"; then
        rm -f "$tmp"
        return 1
    fi
    chmod 600 "$tmp" 2>/dev/null || true
    mv -f "$tmp" "$conf"
}

# --- IPv6 preflight ----------------------------------------------------------

domain_aaaa_records() {
    local domain="$1" recs=""
    if command -v dig >/dev/null 2>&1; then
        recs=$(dig +short AAAA "$domain" 2>/dev/null) || recs=""
    elif command -v getent >/dev/null 2>&1; then
        recs=$(getent ahostsv6 "$domain" 2>/dev/null | awk '{ print $1 }') || recs=""
    fi
    printf '%s\n' "$recs" | tr 'A-F' 'a-f' | grep -E '^[0-9a-f:]+$' | grep ':' | grep -v '^::ffff:' | sort -u || true
}

local_ipv6_addresses() {
    ip -6 -o addr show scope global 2>/dev/null | awk '{ sub(/\/.*/, "", $4); print tolower($4) }' | sort -u || true
}

# A stale AAAA record is the classic HTTP-01/TLS-ALPN failure: Let's Encrypt
# prefers IPv6. Stop before any attempt when an AAAA is not on this host.
# Sets ACME_AAAA_LOCAL=true when the domain has AAAA records and all are local.
acme_ipv6_preflight() {
    local domain="$1" aaaa local_addrs addr foreign=""
    ACME_AAAA_LOCAL=false
    aaaa=$(domain_aaaa_records "$domain")
    [ -n "$aaaa" ] || return 0
    local_addrs=$(local_ipv6_addresses)
    while IFS= read -r addr; do
        [ -n "$addr" ] || continue
        if ! printf '%s\n' "$local_addrs" | grep -qxF "$addr"; then
            foreign="$foreign $addr"
        fi
    done <<< "$aaaa"
    if [ -n "$foreign" ]; then
        log_error "$domain has an AAAA (IPv6) record that is not an address of this server:$foreign"
        echo -e "${GRAY}   Let's Encrypt prefers IPv6, so the challenge would go to that address and fail.${NC}"
        echo -e "${GRAY}   Remove the AAAA record, or point it to this server's IPv6: ${local_addrs:-(none configured)}${NC}"
        ACME_LAST_CATEGORY="dns"
        return 1
    fi
    ACME_AAAA_LOCAL=true
    return 0
}

# --- webroot served by the running Nginx --------------------------------------

nginx_container_running() {
    [ -n "$CONTAINER_NAME" ] || return 1
    docker ps --filter "name=^${CONTAINER_NAME}\$" --format '{{.Names}}' 2>/dev/null | grep -qx "$CONTAINER_NAME"
}

# acme.sh writes the token world-readable; the directories must be too
ensure_acme_webroot_dir() {
    [ -n "$HTML_DIR" ] || return 1
    local dir="$HTML_DIR/.well-known/acme-challenge"
    mkdir -p "$dir" 2>/dev/null || return 1
    chmod 755 "$HTML_DIR/.well-known" "$dir" 2>/dev/null || true
    return 0
}

# Does the running Nginx serve $HTML_DIR/.well-known/acme-challenge/ on :80?
# Writes a probe file and fetches it over http://127.0.0.1 with the Host header.
acme_webroot_selftest() {
    local domain="$1"
    [ "$WEB_SERVER" = "nginx" ] || return 1
    nginx_container_running || return 1
    ensure_acme_webroot_dir || return 1
    local dir="$HTML_DIR/.well-known/acme-challenge"
    local name="selfsteal-probe-$$-$RANDOM" token
    token="probe-$RANDOM$RANDOM-$(date +%s)"
    ( umask 022; printf '%s' "$token" > "$dir/$name" ) 2>/dev/null || return 1
    local body=""
    body=$(curl -s --noproxy '*' --max-time 5 -H "Host: $domain" \
        "http://127.0.0.1/.well-known/acme-challenge/$name" 2>/dev/null) || body=""
    rm -f "$dir/$name"
    [ "$body" = "$token" ]
}

# webroot | standalone | alpn
acme_select_method() {
    local domain="$1"
    if acme_webroot_selftest "$domain"; then
        echo "webroot"
    elif ! port_is_busy 80; then
        echo "standalone"
    else
        echo "alpn"
    fi
}

# --- the temporary 443 -> P redirect for TLS-ALPN ------------------------------
# PREROUTING only (Let's Encrypt connects from outside), tagged with a comment
# so leftovers can always be found and removed.

acme_redirect_rule() {
    ACME_REDIRECT_SPEC=(-p tcp --dport 443 -m comment --comment "$ACME_REDIRECT_TAG" -j REDIRECT --to-ports "$1")
}

acme_redirect_add() {
    local port="$1" with_v6="${2:-false}" tool out
    local tools=(iptables)
    [ "$with_v6" = true ] && tools+=(ip6tables)
    acme_redirect_rule "$port"
    # Before the first rule: a signal right after -I must find it
    ACME_ACTIVE_REDIRECT_PORT="$port"
    for tool in "${tools[@]}"; do
        if ! command -v "$tool" >/dev/null 2>&1; then
            log_error "$tool is not available - cannot redirect 443 -> $port for TLS-ALPN"
            acme_redirect_remove "$port" >/dev/null 2>&1 || true
            return 1
        fi
        out=""
        if ! out=$("$tool" -w -t nat -I PREROUTING 1 "${ACME_REDIRECT_SPEC[@]}" 2>&1) \
            || ! "$tool" -w -t nat -C PREROUTING "${ACME_REDIRECT_SPEC[@]}" >/dev/null 2>&1; then
            log_error "Could not add the temporary $tool redirect 443 -> $port for TLS-ALPN"
            [ -n "$out" ] && echo -e "${GRAY}   $tool: $out${NC}"
            echo -e "${GRAY}   The nat table or the 'comment' match is not available here (nftables-only kernel, container/VPS without NAT).${NC}"
            echo -e "${GRAY}   TLS-ALPN cannot be used; free port 80 so HTTP-01 can be used instead.${NC}"
            acme_redirect_remove "$port" >/dev/null 2>&1 || true
            return 1
        fi
    done
    return 0
}

# Remove the redirect (all copies) and verify it is gone
acme_redirect_remove() {
    local port="$1" tool i rc=0
    acme_redirect_rule "$port"
    for tool in iptables ip6tables; do
        command -v "$tool" >/dev/null 2>&1 || continue
        for i in 1 2 3 4 5 6 7 8 9 10; do
            "$tool" -w -t nat -C PREROUTING "${ACME_REDIRECT_SPEC[@]}" >/dev/null 2>&1 || break
            "$tool" -w -t nat -D PREROUTING "${ACME_REDIRECT_SPEC[@]}" >/dev/null 2>&1 || break
        done
        if "$tool" -w -t nat -C PREROUTING "${ACME_REDIRECT_SPEC[@]}" >/dev/null 2>&1; then
            log_error "The temporary $tool redirect 443 -> $port could not be removed - new connections to Xray on 443 are affected!"
            echo -e "${GRAY}   Remove it by hand: $tool -t nat -D PREROUTING ${ACME_REDIRECT_SPEC[*]}${NC}"
            rc=1
        fi
    done
    [ $rc -eq 0 ] && ACME_ACTIVE_REDIRECT_PORT=""
    return $rc
}

# Remove every leftover tagged redirect (killed run, older version, crash)
acme_redirect_sweep() {
    local tool line removed=0
    local -a spec
    for tool in iptables ip6tables; do
        command -v "$tool" >/dev/null 2>&1 || continue
        while IFS= read -r line; do
            [ -n "$line" ] || continue
            line=${line//\"/}
            read -r -a spec <<< "$line"
            [ "${spec[0]:-}" = "-A" ] || continue
            spec[0]="-D"
            if "$tool" -w -t nat "${spec[@]}" >/dev/null 2>&1; then
                removed=$((removed + 1))
            fi
        done < <("$tool" -w -t nat -S PREROUTING 2>/dev/null | grep -F -- "$ACME_REDIRECT_TAG" || true)
    done
    if [ "$removed" -gt 0 ]; then
        log_warning "Removed $removed leftover temporary 443 redirect rule(s) ($ACME_REDIRECT_TAG)"
    fi
    return 0
}

# Remove the untagged redirects selfsteal <= 2.12.0 left on 443 when its cron
# wrapper died in `set -e` or an issuance was interrupted (#59). Exact old
# rules only, and only when nothing listens on the target port: a listener
# may mean the admin wants that redirect. Deletes on the first run only
# (marker file): such a rule showing up later is the admin's, its service may
# just be stopped. Call with the shared lock held.
acme_legacy_redirect_sweep() {
    local domain="$1" quiet="${2:-true}" conf port removed=0 left chain
    local marker="$APP_DIR/.legacy-443-cleaned" done_before=false failed=false
    [ -e "$marker" ] && done_before=true
    [ "$done_before" = true ] && [ "$quiet" = true ] && return 0
    local ports=("${ACME_LEGACY_PORTS[@]}")
    local -a rule
    command -v iptables >/dev/null 2>&1 && command -v ss >/dev/null 2>&1 || return 0
    for conf in "$ACME_HOME"/*/*.conf; do
        [ -f "$conf" ] || continue
        [ "$(acme_conf_get "$conf" Le_RealKeyPath)" = "$APP_DIR/ssl/private.key" ] \
            || [ "${conf##*/}" = "$domain.conf" ] || continue
        port=$(acme_conf_get "$conf" Le_TLSPort)
        [[ "$port" =~ ^[0-9]+$ ]] && [ "$port" != "443" ] || continue
        [[ " ${ports[*]} " == *" $port "* ]] || ports+=("$port")
    done
    for port in "${ports[@]}"; do
        for chain in PREROUTING OUTPUT; do
            rule=("$chain" -p tcp --dport 443)
            [ "$chain" = "OUTPUT" ] && rule+=(-o lo)
            rule+=(-j REDIRECT --to-ports "$port")
            iptables -w -t nat -C "${rule[@]}" >/dev/null 2>&1 || continue
            if port_is_busy "$port"; then
                [ "$quiet" = true ] || log_warning "443 is redirected to $port, where $(port_holder "$port") listens - left alone. If it is not yours: iptables -t nat -D ${rule[*]}"
                continue
            fi
            if [ "$done_before" = true ]; then
                log_warning "443 is redirected to $port, where nothing listens - Xray gets no new connections. If it is not yours: iptables -t nat -D ${rule[*]}"
                continue
            fi
            left=true
            while [ "$left" = true ]; do
                iptables -w -t nat -D "${rule[@]}" >/dev/null 2>&1 || break
                removed=$((removed + 1))
                iptables -w -t nat -C "${rule[@]}" >/dev/null 2>&1 || left=false
            done
            if [ "$left" = false ]; then
                echo -e "${GRAY}   Removed: iptables -t nat -A ${rule[*]}${NC}"
            else
                failed=true
                log_error "Could not remove an old redirect: iptables -t nat -D ${rule[*]}"
            fi
        done
    done
    if [ "$removed" -gt 0 ]; then
        log_warning "Removed $removed leftover 443 redirect rule(s) of an older selfsteal version - they kept new connections away from Xray"
    fi
    if [ "$failed" = false ]; then
        : 2>/dev/null > "$marker" || true
    fi
    return 0
}

# --- the installed key/certificate pair ----------------------------------------
# acme.sh writes key and fullchain one after the other with `cat src > dst`:
# a missing source or a failure in between leaves an empty or mismatched pair
# and Nginx does not start any more.

# Put the saved pair back. Keeps the backup (and says where) if that fails.
acme_pair_restore() {
    local f rc=0
    for f in private.key fullchain.crt; do
        if [ -e "$ACME_PAIR_BACKUP/$f" ]; then
            cmp -s "$ACME_PAIR_BACKUP/$f" "$ACME_PAIR_DIR/$f" && continue
            cp -p "$ACME_PAIR_BACKUP/$f" "$ACME_PAIR_DIR/$f" || rc=1
        else
            rm -f "$ACME_PAIR_DIR/$f" || rc=1
        fi
    done
    if [ $rc -ne 0 ]; then
        log_error "Could not restore the previous certificate in $ACME_PAIR_DIR - a copy is in $ACME_PAIR_BACKUP"
        ACME_PAIR_BACKUP=""
    fi
    return $rc
}

acme_pair_forget() {
    [ -n "$ACME_PAIR_BACKUP" ] && rm -rf "$ACME_PAIR_BACKUP"
    ACME_PAIR_BACKUP=""
    ACME_PAIR_DIR=""
    return 0
}

# acme_run for commands that write into ssl_dir. $1 = install: any failure
# puts the old pair back; $1 = issue: only when the pair is not valid (a new
# certificate whose reload hook failed is kept).
acme_run_guarded() {
    local mode="$1" ssl_dir="$2" rc=0 f own_traps=false
    shift 2
    ACME_LAST_OUTPUT=""
    ACME_PAIR_BACKUP=$(mktemp -d "$ssl_dir/.acme-backup.XXXXXX") || {
        ACME_PAIR_BACKUP=""
        log_error "Could not back up the certificate in $ssl_dir - nothing changed"
        return 1
    }
    ACME_PAIR_DIR="$ssl_dir"
    for f in private.key fullchain.crt; do
        [ -e "$ssl_dir/$f" ] || continue
        if ! cp -p "$ssl_dir/$f" "$ACME_PAIR_BACKUP/$f"; then
            log_error "Could not back up $ssl_dir/$f - nothing changed"
            acme_pair_forget
            return 1
        fi
    done
    if [ "$ACME_TRAPS_ON" != true ]; then
        acme_redirect_traps_on
        own_traps=true
    fi
    acme_run "$@" || rc=$?
    if ! cert_pair_ok "$ssl_dir/fullchain.crt" "$ssl_dir/private.key"; then
        [ $rc -eq 0 ] && log_error "acme.sh reported success but left no valid key/certificate pair in $ssl_dir"
        acme_pair_restore || true
        [ $rc -eq 0 ] && rc=1
    elif [ $rc -ne 0 ] && [ "$mode" = "install" ]; then
        acme_pair_restore || true
    fi
    acme_pair_forget
    [ "$own_traps" = true ] && acme_redirect_traps_off
    return $rc
}

# Install the certificate of an acme.sh conf into ssl_dir; $3 = reload command
acme_install_cert() {
    local conf="$1" ssl_dir="$2" reload_cmd="${3:-}" domain
    domain=$(basename "$conf" .conf)
    acme_key_args "$conf"
    local args=(--install-cert -d "$domain")
    [ ${#ACME_KEY_ARGS[@]} -gt 0 ] && args+=("${ACME_KEY_ARGS[@]}")
    args+=(--key-file "$ssl_dir/private.key" --fullchain-file "$ssl_dir/fullchain.crt")
    [ -n "$reload_cmd" ] && args+=(--reloadcmd "$reload_cmd")
    acme_run_guarded install "$ssl_dir" "${args[@]}"
}

acme_redirect_emergency_cleanup() {
    if [ -n "${ACME_ACTIVE_REDIRECT_PORT:-}" ]; then
        acme_redirect_remove "$ACME_ACTIVE_REDIRECT_PORT" || true
    fi
    if [ -n "${ACME_RUN_TMP:-}" ]; then
        rm -f "$ACME_RUN_TMP"
    fi
    if [ -n "${ACME_PAIR_BACKUP:-}" ]; then
        cert_pair_ok "$ACME_PAIR_DIR/fullchain.crt" "$ACME_PAIR_DIR/private.key" || acme_pair_restore || true
        acme_pair_forget
    fi
    return 0
}

acme_on_exit() {
    local rc=$?
    acme_redirect_emergency_cleanup
    (exit "$rc") || cleanup_on_error
}

acme_on_signal() {
    acme_redirect_emergency_cleanup
    exit "$1"
}

acme_redirect_traps_on() {
    ACME_TRAPS_ON=true
    trap acme_on_exit EXIT
    trap 'acme_on_signal 130' INT
    trap 'acme_on_signal 143' TERM
}

acme_redirect_traps_off() {
    ACME_TRAPS_ON=false
    trap cleanup_on_error EXIT
    trap - INT TERM
}

# --- serialisation with the cron wrapper ---------------------------------------

# Take the lock shared with acme-renew.sh; $1 = seconds to wait (0 = no wait)
acme_lock() {
    command -v flock >/dev/null 2>&1 || return 0
    [ -n "${ACME_LOCK_FD:-}" ] && return 0
    local dir
    dir=$(dirname "$ACME_LOCK_FILE")
    [ -d "$dir" ] || mkdir -p "$dir" 2>/dev/null || return 0
    exec {ACME_LOCK_FD}>"$ACME_LOCK_FILE" || { ACME_LOCK_FD=""; return 0; }
    if ! flock -w "${1:-0}" "$ACME_LOCK_FD"; then
        exec {ACME_LOCK_FD}>&-
        ACME_LOCK_FD=""
        return 1
    fi
    return 0
}

acme_unlock() {
    [ -n "${ACME_LOCK_FD:-}" ] || return 0
    exec {ACME_LOCK_FD}>&-
    ACME_LOCK_FD=""
}

# --- issuance ---------------------------------------------------------------------

ensure_socat() {
    command -v socat >/dev/null 2>&1 && return 0
    log_info "Installing socat (used by acme.sh standalone mode)..."
    if command -v apt-get >/dev/null 2>&1; then
        { apt-get update -qq && apt-get install -y -qq socat; } >/dev/null 2>&1 || true
    elif command -v dnf >/dev/null 2>&1; then
        dnf install -y -q socat >/dev/null 2>&1 || true
    elif command -v yum >/dev/null 2>&1; then
        yum install -y -q socat >/dev/null 2>&1 || true
    elif command -v apk >/dev/null 2>&1; then
        apk add --quiet socat >/dev/null 2>&1 || true
    fi
    command -v socat >/dev/null 2>&1
}

# rc 0 = issued; rc 2 = acme.sh skipped it because a valid certificate exists
# and is not due (RENEW_SKIP) -> install that one into ssl_dir.
# Sets ACME_LAST_CATEGORY on failure.
acme_handle_result() {
    local rc="$1" domain="$2" ssl_dir="$3" method="$4"
    if [ "$rc" -eq 2 ]; then
        local conf
        if ! conf=$(acme_usable_conf "$domain" "$ssl_dir/fullchain.crt"); then
            log_error "acme.sh says the certificate for $domain is not due, but has no valid certificate files for it"
            echo -e "${GRAY}   Request a new one with: $APP_NAME renew-ssl (option 2)${NC}"
            ACME_LAST_CATEGORY="client"
            return 1
        fi
        rc=0
        if acme_installed_is_current "$conf" "$ssl_dir" "$domain"; then
            log_info "The installed certificate for $domain is valid and not due"
        else
            log_info "A valid certificate for $domain already exists and is not due - installing it"
            acme_install_cert "$conf" "$ssl_dir" || rc=$?
        fi
    fi
    if [ "$rc" -eq 0 ]; then
        chmod 600 "$ssl_dir/private.key" 2>/dev/null || true
        chmod 644 "$ssl_dir/fullchain.crt" 2>/dev/null || true
        ACME_ISSUED_METHOD="$method"
        ACME_LAST_CATEGORY=""
        log_success "Certificate issued and installed ($method)"
        return 0
    fi
    ACME_LAST_CATEGORY=$(acme_classify_error "$ACME_LAST_OUTPUT")
    return 1
}

# HTTP-01: $1 = webroot | standalone, then domain, ssl_dir, common acme.sh args
acme_issue_http() {
    local method="$1" domain="$2" ssl_dir="$3"
    shift 3
    local args=(--issue "$@")
    if [ "$method" = "webroot" ]; then
        ensure_acme_webroot_dir || true
        args+=(--webroot "$HTML_DIR")
        log_info "Issuing certificate via HTTP-01 (webroot served by the running Nginx)..."
    else
        ensure_socat || log_warning "socat is not available; acme.sh will try its built-in fallback"
        args+=(--standalone)
        # Older acme.sh listens on IPv4 only unless --listen-v6 (socat -6 is
        # dual-stack on Linux); newer ones open one socket per family.
        if [ "$ACME_AAAA_LOCAL" = true ] && ! grep -q 'SOCAT_OPTIONS6' "$ACME_HOME/acme.sh" 2>/dev/null; then
            args+=(--listen-v6)
        fi
        log_info "Issuing certificate via HTTP-01 (standalone on port 80)..."
    fi
    check_firewall_port 80 || true
    echo -e "${GRAY}This may take a minute...${NC}"
    local rc=0
    acme_run_guarded issue "$ssl_dir" "${args[@]}" || rc=$?
    acme_handle_result "$rc" "$domain" "$ssl_dir" "$method"
}

# TLS-ALPN-01 on P (--acme-port or 8443), one fallback port only when P is
# busy or cannot be bound. Never combined with --standalone (#59).
acme_issue_alpn() {
    local domain="$1" ssl_dir="$2"
    shift 2
    local ports=() port tried=0 rc
    if [ -n "$ACME_PORT" ]; then
        ports=("$ACME_PORT")
    else
        ports=("${ACME_FALLBACK_PORTS[@]:0:2}")
    fi
    local with_v6=false
    [ "$ACME_AAAA_LOCAL" = true ] && with_v6=true

    for port in "${ports[@]}"; do
        if port_is_busy "$port"; then
            log_warning "Port $port is in use ($(port_holder "$port")) - not usable for TLS-ALPN"
            continue
        fi
        tried=1
        check_firewall_port "$port" || true
        log_info "Issuing certificate via TLS-ALPN-01 (temporary redirect 443 -> $port)..."
        echo -e "${GRAY}This may take a minute...${NC}"
        acme_redirect_traps_on
        if ! acme_redirect_add "$port" "$with_v6"; then
            acme_redirect_traps_off
            ACME_LAST_CATEGORY="redirect"
            return 1
        fi
        rc=0
        acme_run_guarded issue "$ssl_dir" --issue "$@" --alpn --tlsport "$port" || rc=$?
        acme_redirect_remove "$port" || true
        acme_redirect_traps_off
        if acme_handle_result "$rc" "$domain" "$ssl_dir" "alpn"; then
            return 0
        fi
        # Only a local bind problem is worth trying another port
        [ "$ACME_LAST_CATEGORY" = "port" ] && continue
        return 1
    done

    if [ "$tried" -eq 0 ]; then
        log_error "No free port for the TLS-ALPN challenge (checked: ${ports[*]})"
        echo -e "${GRAY}   Choose another one with: --acme-port <port>${NC}"
        ACME_LAST_CATEGORY="port"
        ACME_LAST_OUTPUT=""
    fi
    return 1
}

_issue_ssl_certificate() {
    local domain="$1" ssl_dir="$2" skip_reload="$3" force="$4"

    if ! check_acme_installed; then
        install_acme "$domain" || return 1
        # install_acme turns errexit back on
        set +e
        set +o pipefail
    fi
    # An account contact the CA refuses fails every method identically
    if ! ensure_valid_acme_account "$domain"; then
        ACME_LAST_CATEGORY="account"
        return 1
    fi
    create_dir_safe "$ssl_dir" || return 1
    acme_log_prepare

    if ! acme_lock 300; then
        log_error "Another certificate operation (cron renewal) is still running - try again in a few minutes"
        return 1
    fi
    acme_redirect_sweep
    acme_ipv6_preflight "$domain" || return 1

    local common=(-d "$domain"
        --key-file "$ssl_dir/private.key"
        --fullchain-file "$ssl_dir/fullchain.crt"
        --server letsencrypt)
    if [ "$skip_reload" != "true" ] && nginx_container_running; then
        common+=(--reloadcmd "docker exec $CONTAINER_NAME nginx -s reload")
    fi
    [ "$force" = "true" ] && common+=(--force)

    local method
    method=$(acme_select_method "$domain")
    if [ "$method" != "alpn" ]; then
        if acme_issue_http "$method" "$domain" "$ssl_dir" "${common[@]}"; then
            return 0
        fi
        case "$ACME_LAST_CATEGORY" in
            reachability|port)
                log_warning "HTTP-01 did not succeed ($ACME_LAST_CATEGORY) - falling back to TLS-ALPN-01"
                acme_key_lines "$ACME_LAST_OUTPUT" | sed 's/^/      /'
                ;;
            *)
                acme_report_failure "$ACME_LAST_CATEGORY" "$ACME_LAST_OUTPUT" "$domain"
                return 1
                ;;
        esac
    else
        log_info "Port 80 is held by $(port_holder 80) and no running Nginx serves it - using TLS-ALPN-01"
    fi

    if acme_issue_alpn "$domain" "$ssl_dir" "${common[@]}"; then
        return 0
    fi
    [ "$ACME_LAST_CATEGORY" = "redirect" ] || acme_report_failure "$ACME_LAST_CATEGORY" "$ACME_LAST_OUTPUT" "$domain"
    return 1
}

# Issue a certificate for the Nginx install (method order: see above).
# $3 skip_reload: true during install (Nginx is not running yet)
# $4 force:       true only for an explicit renew-ssl / reissue
issue_ssl_certificate() {
    local domain="$1" ssl_dir="$2" skip_reload="${3:-false}" force="${4:-false}"
    local had_errexit=false had_pipefail=false rc=0

    log_info "Requesting SSL certificate for $domain..."
    ACME_LAST_CATEGORY=""
    ACME_LAST_OUTPUT=""
    ACME_ISSUED_METHOD=""

    # Not $(set +o): a command substitution does not inherit errexit
    [[ $- == *e* ]] && had_errexit=true
    shopt -qo pipefail && had_pipefail=true
    set +e
    set +o pipefail
    _issue_ssl_certificate "$domain" "$ssl_dir" "$skip_reload" "$force"
    rc=$?
    acme_unlock
    [ "$had_pipefail" = true ] && set -o pipefail
    [ "$had_errexit" = true ] && set -e
    return $rc
}

# After Nginx is up: renew through the webroot (no downtime, 443 untouched)
# and let acme.sh reload Nginx after a renewal. Idempotent; with quiet=true
# it prints only what it changes. $4 swap: may replace a working certificate
# that did not come from acme.sh (self-signed) - explicit renew-ssl only.
acme_finalize_nginx() {
    local rc=0 own_lock=false
    if [ -z "$ACME_LOCK_FD" ]; then
        if ! acme_lock 60; then
            log_warning "A certificate renewal is running - renewal settings left unchanged"
            return 1
        fi
        own_lock=true
    fi
    _acme_finalize_nginx "$@" || rc=$?
    [ "$own_lock" = true ] && acme_unlock
    return $rc
}

# The conf installs into our ssl directory (or nowhere yet)
acme_conf_is_ours() {
    case "$(acme_conf_get "$1" Le_RealKeyPath)" in
        ""|"$APP_DIR/ssl/private.key") return 0 ;;
    esac
    return 1
}

_acme_finalize_nginx() {
    local domain="$1" quiet="${2:-false}" attempts="${3:-1}" swap="${4:-false}"
    [ "$WEB_SERVER" = "nginx" ] && [ -n "$domain" ] || return 0
    check_acme_installed || return 0
    if grep -q '^# SSL: Manual' "$APP_DIR/.env" 2>/dev/null; then
        return 0
    fi
    local confs
    confs=$(acme_issued_confs "$domain")
    [ -n "$confs" ] || return 0
    if ! nginx_container_running; then
        [ "$quiet" = true ] || log_warning "Nginx is not running - renewal settings for $domain left unchanged"
        return 0
    fi

    # Renewal method: only the acme.sh conf changes, ssl/ is not touched. An
    # expired certificate counts too - its renewals are what #59 broke.
    local rc=0 conf method i probed=""
    while IFS= read -r conf; do
        acme_conf_is_ours "$conf" || continue
        method=$(acme_conf_method "$conf")
        [ "$method" = "standalone" ] || [ "$method" = "alpn" ] || continue
        if [ -z "$probed" ]; then
            probed=failed
            for ((i = 1; i <= attempts; i++)); do
                if acme_webroot_selftest "$domain"; then
                    probed=ok
                    break
                fi
                [ "$i" -lt "$attempts" ] && sleep 1
            done
        fi
        if [ "$probed" != ok ]; then
            [ "$quiet" = true ] || log_warning "Nginx does not serve /.well-known/acme-challenge/ on port 80 - renewals for $domain keep using $method"
            rc=1
        elif acme_conf_set_webroot "$conf" "$HTML_DIR"; then
            log_success "Renewals for $domain now use HTTP-01 via the running Nginx (webroot): no downtime, port 443 untouched"
        else
            log_warning "Could not update $conf - renewals keep using $method"
            rc=1
        fi
    done <<< "$confs"

    # Reload hook, or a certificate acme.sh has but Nginx does not
    local ssl_dir="$APP_DIR/ssl" cert key_path
    conf=$(acme_usable_conf "$domain" "$ssl_dir/fullchain.crt") || return $rc
    acme_conf_is_ours "$conf" || return $rc
    cert="$(dirname "$conf")/fullchain.cer"
    key_path=$(acme_conf_get "$conf" Le_RealKeyPath)
    if cert_pair_ok "$ssl_dir/fullchain.crt" "$ssl_dir/private.key"; then
        if [ "$(cert_fingerprint "$ssl_dir/fullchain.crt")" = "$(cert_fingerprint "$cert")" ]; then
            [ -z "$(acme_conf_get "$conf" Le_ReloadCmd)" ] || [ -z "$key_path" ] || return $rc
        elif acme_installed_is_current "$conf" "$ssl_dir" "$domain"; then
            return $rc
        elif [ "$swap" != true ] && { [ -z "$key_path" ] \
            || [ "$(classify_domain_certificate "$ssl_dir/fullchain.crt")" = "selfsigned" ]; }; then
            [ "$quiet" = true ] || log_info "acme.sh has a valid certificate for $domain that is not installed - options 1 and 2 of '$APP_NAME renew-ssl' install one"
            return $rc
        fi
    fi
    if acme_install_cert "$conf" "$ssl_dir" "docker exec $CONTAINER_NAME nginx -s reload"; then
        log_success "Renewed certificates are loaded by Nginx automatically (reload hook registered)"
    else
        log_warning "Could not install the certificate / register the Nginx reload hook; the previous files are kept (see $ACME_LOG_FILE)"
        rc=1
    fi
    return $rc
}

# --- renewal ------------------------------------------------------------------------

# Write the cron wrapper (only when its content changes).
# Sets ACME_WRAPPER_CHANGED.
write_acme_renew_wrapper() {
    local wrapper="$1" content tmp
    ACME_WRAPPER_CHANGED=false
    IFS= read -r -d '' content <<'WRAPPER_EOF' || true
#!/usr/bin/env bash
# Certificate renewal for selfsteal (Nginx + acme.sh), generated by
# selfsteal __VERSION__ - changes are overwritten.
#
# HTTP-01 certificates (webroot/standalone) renew with a plain
# `acme.sh --cron`. A TLS-ALPN-01 certificate needs Let's Encrypt's
# connection to 443 redirected to its Le_TLSPort while Xray keeps 443:
# each such certificate is renewed on its own with only its redirect in
# place, and the redirect is removed again whatever happens. `--cron` cannot
# leave a certificate out and would retry these without a redirect, so with
# such certificates around the others are renewed one by one as well.
PATH="__PATH__"
HOME="__HOME__"
export PATH HOME
ACME_HOME="__ACME_HOME__"
TAG="__TAG__"
LOG="__LOG__"
LOCK="__LOCK__"

WEBROOT="__WEBROOT__"

# 022, not 077: acme.sh creates the challenge directories in the webroot and
# Nginx (another user inside the container) must be able to read them
umask 022
mkdir -p "$(dirname "$LOG")" "$(dirname "$LOCK")"
if [ -f "$LOG" ] && [ "$(wc -c < "$LOG")" -gt 1048576 ]; then
    mv -f "$LOG" "$LOG.1"
fi
touch "$LOG" && chmod 600 "$LOG"
if [ -d "$WEBROOT" ]; then
    mkdir -p "$WEBROOT/.well-known/acme-challenge"
    chmod 755 "$WEBROOT/.well-known" "$WEBROOT/.well-known/acme-challenge"
fi

log() {
    printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >> "$LOG"
}

exec 9> "$LOCK" || exit 1
if ! flock -n 9; then
    log "another selfsteal certificate run holds $LOCK - skipped"
    exit 75
fi

# Remove every redirect carrying our tag (also leftovers of a killed run)
sweep() {
    local tool
    local -a spec
    for tool in iptables ip6tables; do
        command -v "$tool" > /dev/null 2>&1 || continue
        while read -r -a spec; do
            [ "${spec[0]:-}" = "-A" ] || continue
            spec[0]="-D"
            "$tool" -w -t nat "${spec[@]}" > /dev/null 2>&1 && log "removed $tool redirect: ${spec[*]}"
        done < <("$tool" -w -t nat -S PREROUTING 2> /dev/null | grep -F -- "$TAG" | tr -d '"')
    done
    return 0
}
trap sweep EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
sweep

conf_get() {
    grep -m1 "^$2=" "$1" 2> /dev/null | cut -d= -f2- | tr -d "'\""
}

worst=0
note_rc() {
    # 2 is acme.sh's "skipped, not due yet"
    if [ "$1" -ne 0 ] && [ "$1" -ne 2 ] && [ "$1" -gt "$worst" ]; then
        worst=$1
    fi
}

have_v6=false
if command -v ip6tables > /dev/null 2>&1 && ip -6 -o addr show scope global 2> /dev/null | grep -q inet6; then
    have_v6=true
fi
now=$(date +%s)

# acme.sh --renew for the conf at hand ($domain, $dir)
renew() {
    local rc=0
    local -a key_args=()
    case "$dir" in
        *_ecc) key_args=(--ecc) ;;
        *_mldsa) key_args=(--mldsa) ;;
    esac
    "$ACME_HOME/acme.sh" --renew -d "$domain" "${key_args[@]}" --home "$ACME_HOME" >> "$LOG" 2>&1 || rc=$?
    log "$domain: acme.sh --renew exit $rc"
    note_rc "$rc"
}

others=()
alpn_seen=false
for conf in "$ACME_HOME"/*/*.conf; do
    [ -f "$conf" ] || continue
    dir=$(basename "$(dirname "$conf")")
    domain="${dir%_ecc}"
    domain="${domain%_mldsa}"
    [ "$conf" = "$ACME_HOME/$dir/$domain.conf" ] || continue
    # Never issued (a failed attempt): acme.sh --cron skips these too
    [ -n "$(conf_get "$conf" Le_CertCreateTime)" ] || continue
    webroot=$(conf_get "$conf" Le_Webroot)
    if [ "${webroot%%,*}" != "alpn" ]; then
        others+=("$dir")
        continue
    fi
    alpn_seen=true
    next=$(conf_get "$conf" Le_NextRenewTime)
    if [ -n "$next" ] && [ "$now" -lt "$next" ] 2> /dev/null; then
        continue
    fi
    port=$(conf_get "$conf" Le_TLSPort)
    port=${port:-443}
    rule=(-p tcp --dport 443 -m comment --comment "$TAG" -j REDIRECT --to-ports "$port")
    if [ "$port" != "443" ]; then
        if ! iptables -w -t nat -I PREROUTING 1 "${rule[@]}" >> "$LOG" 2>&1 \
            || ! iptables -w -t nat -C PREROUTING "${rule[@]}" > /dev/null 2>&1; then
            log "$domain: could not add the 443 -> $port redirect, TLS-ALPN renewal skipped"
            sweep
            note_rc 1
            continue
        fi
        if [ "$have_v6" = true ]; then
            ip6tables -w -t nat -I PREROUTING 1 "${rule[@]}" >> "$LOG" 2>&1 \
                || log "$domain: no IPv6 redirect (ip6tables nat unavailable)"
        fi
    fi
    log "$domain: TLS-ALPN renewal (443 -> $port)"
    renew
    sweep
done

# Everything else (webroot, standalone, certificates of other tools)
if [ "$alpn_seen" = true ]; then
    # --cron would do this first
    if [ "$(conf_get "$ACME_HOME/account.conf" AUTO_UPGRADE)" = "1" ]; then
        rc=0
        "$ACME_HOME/acme.sh" --upgrade --home "$ACME_HOME" >> "$LOG" 2>&1 || rc=$?
        log "acme.sh --upgrade exit $rc"
    fi
    for dir in "${others[@]}"; do
        domain="${dir%_ecc}"
        domain="${domain%_mldsa}"
        renew
    done
else
    rc=0
    "$ACME_HOME/acme.sh" --cron --home "$ACME_HOME" >> "$LOG" 2>&1 || rc=$?
    log "acme.sh --cron exit $rc"
    note_rc "$rc"
fi
exit "$worst"
WRAPPER_EOF
    content=${content//__VERSION__/"$SCRIPT_VERSION"}
    content=${content//__PATH__/"$ACME_WRAPPER_PATH"}
    content=${content//__HOME__/"$HOME"}
    content=${content//__ACME_HOME__/"$ACME_HOME"}
    content=${content//__TAG__/"$ACME_REDIRECT_TAG"}
    content=${content//__LOG__/"$ACME_LOG_FILE"}
    content=${content//__LOCK__/"$ACME_LOCK_FILE"}
    content=${content//__WEBROOT__/"$HTML_DIR"}

    if [ -f "$wrapper" ] && [ "$(cat "$wrapper" 2>/dev/null)" = "${content%$'\n'}" ]; then
        chmod 700 "$wrapper" 2>/dev/null || true
        return 0
    fi
    tmp="$wrapper.tmp.$$"
    if ! printf '%s' "$content" > "$tmp" || ! chmod 700 "$tmp" || ! mv -f "$tmp" "$wrapper"; then
        rm -f "$tmp"
        return 1
    fi
    ACME_WRAPPER_CHANGED=true
    return 0
}

# Crontab text in, crontab text out: keep the first line running the wrapper
# (a custom schedule survives), drop duplicates of it and acme.sh's own
# `acme.sh --cron` job for this ACME_HOME (the wrapper runs it under the
# lock), leave every other line - comments included - alone.
crontab_with_wrapper() {
    local current="$1" wrapper="$2"
    {
        [ -n "$current" ] && printf '%s\n' "$current"
    } | awk -v w="$wrapper" -v h="$ACME_HOME" '
        /^[ \t]*#/ { print; next }
        index($0, w) { if (!kept) { print; kept = 1 }; next }
        index($0, h) && $0 ~ /acme\.sh"? +--cron/ { next }
        { print }
        END { if (!kept) print "0 0 * * * " w }
    '
}

crontab_without_wrapper() {
    local current="$1" wrapper="$2"
    {
        [ -n "$current" ] && printf '%s\n' "$current"
    } | awk -v w="$wrapper" '/^[ \t]*#/ || !index($0, w)'
}

# Sets ACME_CRON_CHANGED
install_acme_renew_cron() {
    local wrapper="$1" current="" updated
    ACME_CRON_CHANGED=false
    if ! command -v crontab >/dev/null 2>&1; then
        log_warning "crontab is not available - automatic renewal is not scheduled"
        return 1
    fi
    current=$(crontab -l 2>/dev/null) || current=""
    updated=$(crontab_with_wrapper "$current" "$wrapper")
    [ "$updated" = "$current" ] && return 0
    if ! printf '%s\n' "$updated" | crontab -; then
        log_error "Could not update the crontab"
        return 1
    fi
    ACME_CRON_CHANGED=true
    return 0
}

remove_acme_renew_cron() {
    local wrapper="$1" current="" updated
    command -v crontab >/dev/null 2>&1 || return 0
    current=$(crontab -l 2>/dev/null) || return 0
    updated=$(crontab_without_wrapper "$current" "$wrapper")
    [ "$updated" = "$current" ] && return 0
    if [ -n "$updated" ]; then
        printf '%s\n' "$updated" | crontab - 2>/dev/null || true
    else
        crontab -r 2>/dev/null || true
    fi
}

# Check now, through the same wrapper cron runs
renew_ssl_certificates() {
    log_info "Checking for certificate renewal..."

    if ! check_acme_installed; then
        log_warning "acme.sh not installed, skipping renewal"
        return 1
    fi

    local wrapper="$APP_DIR/acme-renew.sh"
    if ! write_acme_renew_wrapper "$wrapper"; then
        log_error "Could not write $wrapper"
        return 1
    fi
    acme_log_prepare
    local before rc=0 out
    before=$(wc -c < "$ACME_LOG_FILE" 2>/dev/null | tr -d ' ') || before=0
    bash "$wrapper" || rc=$?
    case "$rc" in
        0)
            log_success "Certificate renewal check completed"
            return 0
            ;;
        75)
            log_warning "Another certificate renewal is running right now - try again in a minute"
            return 1
            ;;
    esac
    out=$(tail -c +"$(( ${before:-0} + 1 ))" "$ACME_LOG_FILE" 2>/dev/null) || out=""
    acme_report_failure "$(acme_classify_error "$out")" "$out" ""
    return 1
}

# Setup auto-renewal cron job ($1 = quiet: report only changes)
setup_ssl_auto_renewal() {
    local quiet="${1:-false}"
    [ "$quiet" = true ] || log_info "Setting up auto-renewal for SSL certificates..."

    if ! check_acme_installed; then
        [ "$quiet" = true ] || log_warning "acme.sh not installed, skipping auto-renewal setup"
        return 1
    fi

    local wrapper="$APP_DIR/acme-renew.sh"
    if ! write_acme_renew_wrapper "$wrapper"; then
        log_error "Could not write $wrapper"
        return 1
    fi
    install_acme_renew_cron "$wrapper" || return 1

    if [ "$quiet" != true ]; then
        log_success "Auto-renewal configured: $wrapper runs daily from cron"
    elif [ "$ACME_WRAPPER_CHANGED" = true ] || [ "$ACME_CRON_CHANGED" = true ]; then
        log_info "Certificate auto-renewal updated ($wrapper)"
    fi
    return 0
}

# Bring an existing Nginx + acme.sh install to the current renewal setup:
# wrapper + crontab line, no leftover redirects, webroot renewals and the
# Nginx reload hook. Idempotent; quiet when nothing changes.
acme_migrate_nginx_install() {
    local quiet="${1:-true}"
    [ "$WEB_SERVER" = "nginx" ] || return 0
    [ "$(id -u)" = "0" ] || return 0
    [ -f "$APP_DIR/docker-compose.yml" ] || return 0
    check_acme_installed || return 0
    local domain
    domain=$(grep -m1 "^SELF_STEAL_DOMAIN=" "$APP_DIR/.env" 2>/dev/null | cut -d= -f2-) || domain=""
    [ -n "$domain" ] || return 0
    if grep -q '^# SSL: Manual' "$APP_DIR/.env" 2>/dev/null; then
        return 0
    fi

    # A running renewal owns its redirect and its files: next time then
    acme_lock 0 || return 0
    acme_redirect_sweep
    acme_legacy_redirect_sweep "$domain" "$quiet"   # reads Le_TLSPort: before finalize
    if [ -f "$APP_DIR/acme-renew.sh" ] || [ -n "$(acme_issued_confs "$domain")" ]; then
        setup_ssl_auto_renewal true || true
    fi
    acme_finalize_nginx "$domain" "$quiet" || true
    acme_unlock
    return 0
}

# ============================================
# Certificate inspection (menu / status)
# ============================================
# Where the certificate came from, set by load_domain_certificate() for display.
DOMAIN_CERT_SOURCE=""

# Days until the certificate expires (negative = already expired, floor
# division so "expired 2 hours ago" is -1, not 0). Prints nothing (rc 1)
# when the expiry date cannot be read.
cert_days_left() {
    local cert_file="$1"
    local expiry_date expiry_epoch now_epoch secs_left
    expiry_date=$(openssl x509 -enddate -noout -in "$cert_file" 2>/dev/null | cut -d= -f2)
    [ -n "$expiry_date" ] || return 1
    expiry_epoch=$(date -d "$expiry_date" +%s 2>/dev/null \
        || date -j -f "%b %d %H:%M:%S %Y %Z" "$expiry_date" +%s 2>/dev/null) || return 1
    [ -n "$expiry_epoch" ] || return 1
    now_epoch=$(date +%s)
    secs_left=$((expiry_epoch - now_epoch))
    if [ "$secs_left" -lt 0 ]; then
        echo $(( (secs_left - 86399) / 86400 ))
    else
        echo $(( secs_left / 86400 ))
    fi
}

# Issuer label for humans: the organisation ("Let's Encrypt", "ZeroSSL"),
# falling back to the common name when the issuer has no O.
cert_issuer_label() {
    local cert_file="$1"
    local names label
    names=$(openssl x509 -issuer -noout -nameopt sep_multiline,utf8 -in "$cert_file" 2>/dev/null) || return 1
    label=$(echo "$names" | sed -n 's/^ *O=//p' | head -1)
    [ -n "$label" ] || label=$(echo "$names" | sed -n 's/^ *CN=//p' | head -1)
    [ -n "$label" ] || return 1
    echo "$label"
}

# Subject common name, or the first DNS SAN when the certificate has no CN
# (Let's Encrypt is phasing the CN out).
cert_subject_cn() {
    local cert_file="$1"
    local cn
    cn=$(openssl x509 -subject -noout -nameopt sep_multiline,utf8 -in "$cert_file" 2>/dev/null | sed -n 's/^ *CN=//p' | head -1)
    if [ -z "$cn" ]; then
        cn=$(openssl x509 -ext subjectAltName -noout -in "$cert_file" 2>/dev/null \
            | grep -o 'DNS:[^,[:space:]]*' | head -1 | sed 's/^DNS://')
    fi
    [ -n "$cn" ] || return 1
    echo "$cn"
}

# Classify a certificate file against the domain it must cover. Prints:
#   none | invalid | mismatch | selfsigned | expired |
#   expiring_soon:<days> | warning:<days> | valid:<days>
# "mismatch" = not issued for $domain (SAN/wildcard aware); "selfsigned" =
# issuer equals subject or Caddy's local CA, i.e. not publicly trusted.
# An empty domain skips the hostname check.
classify_domain_certificate() {
    local cert_file="$1" domain="${2:-}"
    local subject issuer days
    if [ ! -s "$cert_file" ]; then
        echo "none"
        return 0
    fi
    subject=$(openssl x509 -subject -noout -in "$cert_file" 2>/dev/null) || subject=""
    if [ -z "$subject" ]; then
        echo "invalid"
        return 0
    fi
    issuer=$(openssl x509 -issuer -noout -in "$cert_file" 2>/dev/null || true)
    if [ -n "$domain" ]; then
        # -checkhost understands SAN and wildcards. Its exit code differs
        # between OpenSSL versions, so go by the printed verdict.
        if ! openssl x509 -noout -checkhost "$domain" -in "$cert_file" 2>/dev/null | grep -q "does match"; then
            echo "mismatch"
            return 0
        fi
    fi
    if [ "${subject#subject=}" = "${issuer#issuer=}" ] || echo "$issuer" | grep -qi "Caddy Local Authority"; then
        echo "selfsigned"
        return 0
    fi
    if ! days=$(cert_days_left "$cert_file"); then
        echo "invalid"
        return 0
    fi
    if [ "$days" -lt 0 ]; then
        echo "expired"
    elif [ "$days" -lt 7 ]; then
        echo "expiring_soon:$days"
    elif [ "$days" -lt 30 ]; then
        echo "warning:$days"
    else
        echo "valid:$days"
    fi
    return 0
}

# True when the Caddy install was made with --ssl-cert/--ssl-key (the
# Caddyfile points at /etc/caddy/ssl instead of letting Caddy run ACME).
caddy_uses_manual_ssl() {
    [ -f "$APP_DIR/Caddyfile" ] && grep -q "tls /etc/caddy/ssl/" "$APP_DIR/Caddyfile" 2>/dev/null
}

# Host path of the certificate the web server actually loads for $domain.
# Nginx and manual-SSL Caddy: $APP_DIR/ssl/fullchain.crt. ACME Caddy: the
# newest <domain>.crt in the data volume, read via the volume's host
# mountpoint (no container needed). Prints nothing (rc 1) when absent.
find_domain_certificate_file() {
    local domain="$1"
    local ssl_file="$APP_DIR/ssl/fullchain.crt"
    if [ "$WEB_SERVER" = "nginx" ] || caddy_uses_manual_ssl; then
        [ -f "$ssl_file" ] || return 1
        echo "$ssl_file"
        return 0
    fi
    [ -n "$domain" ] || return 1
    local vol mountpoint newest=""
    vol=$(get_caddy_data_volume 2>/dev/null) || return 1
    mountpoint=$(docker volume inspect -f '{{ .Mountpoint }}' "$vol" 2>/dev/null) || return 1
    [ -n "$mountpoint" ] && [ -d "$mountpoint" ] || return 1
    newest=$(ls -t "$mountpoint"/caddy/certificates/*/"$domain"/"$domain".crt 2>/dev/null | head -1) || true
    [ -n "$newest" ] && [ -r "$newest" ] || return 1
    echo "$newest"
}

# PEM of the certificate the web server uses for $domain, to stdout (empty
# when none). When Caddy's volume mountpoint is not readable from the host
# (rootless / snap Docker) fall back to reading through the running
# container, then through a throwaway one (only if the image is local, so
# the menu never blocks on a pull). Sets DOMAIN_CERT_SOURCE for display.
load_domain_certificate() {
    local domain="$1"
    local file vol pem=""
    DOMAIN_CERT_SOURCE=""
    if file=$(find_domain_certificate_file "$domain"); then
        DOMAIN_CERT_SOURCE="$file"
        cat "$file" 2>/dev/null || true
        return 0
    fi
    if [ "$WEB_SERVER" = "nginx" ] || caddy_uses_manual_ssl || [ -z "$domain" ]; then
        return 0
    fi
    vol=$(get_caddy_data_volume 2>/dev/null) || return 0
    pem=$(docker exec "$CONTAINER_NAME" sh -c \
        "f=\$(ls -t /data/caddy/certificates/*/${domain}/${domain}.crt 2>/dev/null | head -1); [ -n \"\$f\" ] && cat \"\$f\"" 2>/dev/null || true)
    if [ -z "$pem" ] && docker image inspect "caddy:${CADDY_VERSION}" >/dev/null 2>&1; then
        pem=$(read_caddy_stored_cert "$vol" "$domain")
    fi
    if [ -n "$pem" ]; then
        DOMAIN_CERT_SOURCE="docker volume $vol"
        printf '%s\n' "$pem"
    fi
    return 0
}

# One-line summary for the menu: "<status>|<issuer>|<cert name>|<source>"
describe_domain_certificate() {
    local domain="$1"
    local tmp status="none" issuer="" cn=""
    tmp=$(mktemp 2>/dev/null) || { echo "none|||"; return 0; }
    load_domain_certificate "$domain" > "$tmp"
    if [ -s "$tmp" ]; then
        status=$(classify_domain_certificate "$tmp" "$domain")
        issuer=$(cert_issuer_label "$tmp" 2>/dev/null || true)
        cn=$(cert_subject_cn "$tmp" 2>/dev/null || true)
    fi
    rm -f "$tmp"
    echo "${status}|${issuer}|${cn}|${DOMAIN_CERT_SOURCE:-}"
}

# Render the "SSL:" line of the main menu. Returns 0 when the certificate
# is fine, 1 when the operator should act (the caller shows a tip).
print_menu_ssl_line() {
    local domain="$1"
    local summary status rest issuer cn suffix="" days
    summary=$(describe_domain_certificate "$domain")
    status=${summary%%|*}
    rest=${summary#*|}; issuer=${rest%%|*}
    rest=${rest#*|};    cn=${rest%%|*}
    [ -n "$issuer" ] && suffix=" ($issuer)"
    case "$status" in
        valid:*)
            printf "   ${WHITE}%-10s${NC} ${GREEN}✅ Valid, %s days left%s${NC}\n" "SSL:" "${status#valid:}" "$suffix"
            return 0
            ;;
        warning:*)
            printf "   ${WHITE}%-10s${NC} ${YELLOW}⚠️  Valid, renew soon: %s days left%s${NC}\n" "SSL:" "${status#warning:}" "$suffix"
            return 0
            ;;
        expiring_soon:*)
            days=${status#expiring_soon:}
            if [ "$days" -eq 0 ]; then
                printf "   ${WHITE}%-10s${NC} ${RED}🔴 Expires today%s${NC}\n" "SSL:" "$suffix"
            else
                printf "   ${WHITE}%-10s${NC} ${RED}🔴 Expires in %s days%s${NC}\n" "SSL:" "$days" "$suffix"
            fi
            ;;
        expired)
            printf "   ${WHITE}%-10s${NC} ${RED}❌ Expired%s${NC}\n" "SSL:" "$suffix"
            ;;
        selfsigned)
            printf "   ${WHITE}%-10s${NC} ${YELLOW}⚠️  Self-signed, not trusted%s${NC}\n" "SSL:" "$suffix"
            ;;
        mismatch)
            printf "   ${WHITE}%-10s${NC} ${YELLOW}⚠️  Issued for %s, not %s${NC}\n" "SSL:" "${cn:-another domain}" "$domain"
            ;;
        invalid)
            printf "   ${WHITE}%-10s${NC} ${RED}❌ Unreadable certificate${NC}\n" "SSL:"
            ;;
        *)
            printf "   ${WHITE}%-10s${NC} ${RED}❌ No certificate issued for %s yet${NC}\n" "SSL:" "$domain"
            ;;
    esac
    return 1
}

# Display certificate details for a PEM file. $domain (optional) enables the
# hostname check; $source (optional) is shown as "Storage:".
show_ssl_certificate_info() {
    local cert_file="$1" domain="${2:-}" source="${3:-}"

    if [ ! -s "$cert_file" ]; then
        log_warning "Certificate file not found: $cert_file"
        return 1
    fi

    echo -e "${WHITE}🔐 SSL Certificate Information${NC}"
    echo -e "${GRAY}$(printf '─%.0s' $(seq 1 40))${NC}"

    local subject issuer expiry start
    subject=$(openssl x509 -subject -noout -in "$cert_file" 2>/dev/null | sed 's/subject=//')
    issuer=$(openssl x509 -issuer -noout -in "$cert_file" 2>/dev/null | sed 's/issuer=//')
    expiry=$(openssl x509 -enddate -noout -in "$cert_file" 2>/dev/null | sed 's/notAfter=//')
    start=$(openssl x509 -startdate -noout -in "$cert_file" 2>/dev/null | sed 's/notBefore=//')

    printf "   ${WHITE}%-15s${NC} ${GRAY}%s${NC}\n" "Subject:" "$subject"
    printf "   ${WHITE}%-15s${NC} ${GRAY}%s${NC}\n" "Issuer:" "$issuer"
    printf "   ${WHITE}%-15s${NC} ${GRAY}%s${NC}\n" "Valid From:" "$start"
    printf "   ${WHITE}%-15s${NC} ${GRAY}%s${NC}\n" "Valid Until:" "$expiry"
    if [ -n "$source" ]; then
        printf "   ${WHITE}%-15s${NC} ${GRAY}%s${NC}\n" "Storage:" "$source"
    fi

    local status days
    status=$(classify_domain_certificate "$cert_file" "$domain")

    if [ -n "$domain" ]; then
        if [ "$status" = "mismatch" ]; then
            echo -e "   ${WHITE}Domain:${NC}         ${RED}❌ does not cover $domain${NC}"
        elif [ "$status" != "invalid" ]; then
            echo -e "   ${WHITE}Domain:${NC}         ${GREEN}✅ covers $domain${NC}"
        fi
    fi

    case "$status" in
        valid:*)
            days="${status#valid:}"
            echo -e "   ${WHITE}Status:${NC}         ${GREEN}✅ Valid ($days days remaining)${NC}"
            ;;
        warning:*)
            days="${status#warning:}"
            echo -e "   ${WHITE}Status:${NC}         ${YELLOW}⚠️  Renewal recommended ($days days remaining)${NC}"
            ;;
        expiring_soon:*)
            days="${status#expiring_soon:}"
            echo -e "   ${WHITE}Status:${NC}         ${RED}🔴 Expiring soon! ($days days remaining)${NC}"
            ;;
        expired)
            echo -e "   ${WHITE}Status:${NC}         ${RED}❌ EXPIRED${NC}"
            ;;
        selfsigned)
            echo -e "   ${WHITE}Status:${NC}         ${YELLOW}⚠️  Self-signed / local CA — not publicly trusted${NC}"
            ;;
        mismatch)
            echo -e "   ${WHITE}Status:${NC}         ${YELLOW}⚠️  Issued for a different domain${NC}"
            ;;
        *)
            echo -e "   ${WHITE}Status:${NC}         ${YELLOW}⚠️  Unknown${NC}"
            ;;
    esac

    echo
}

# Certificate block for `status`: works for Nginx, manual-SSL Caddy and
# ACME Caddy (whose certificate lives in the Docker volume).
show_domain_certificate_info() {
    local domain="$1"
    local tmp
    tmp=$(mktemp 2>/dev/null) || return 1
    load_domain_certificate "$domain" > "$tmp"
    if [ -s "$tmp" ]; then
        show_ssl_certificate_info "$tmp" "$domain" "$DOMAIN_CERT_SOURCE"
    else
        echo -e "${WHITE}🔐 SSL Certificate Information${NC}"
        echo -e "${GRAY}$(printf '─%.0s' $(seq 1 40))${NC}"
        echo -e "   ${RED}❌ No certificate issued for ${domain:-this domain} yet${NC}"
        if [ "$WEB_SERVER" = "nginx" ]; then
            echo -e "${GRAY}   Obtain one with: ${CYAN}$APP_NAME renew-ssl${NC}"
        else
            echo -e "${GRAY}   Caddy requests it on start (needs :80 reachable + correct DNS).${NC}"
            echo -e "${GRAY}   Watch: ${CYAN}$APP_NAME logs${NC}${GRAY}   Force: ${CYAN}$APP_NAME reissue-cert${NC}"
        fi
        echo
    fi
    rm -f "$tmp"
}


# Parse command line arguments
COMMAND=""
ARGS=()

while [ $# -gt 0 ]; do
    case "$1" in
        --help|-h)
            # show_help is defined further down; dispatch it with the commands.
            COMMAND="help"
            break
            ;;
        --version|-v)
            echo "Selfsteal Management Script v$SCRIPT_VERSION"
            exit 0
            ;;
        --nginx)
            WEB_SERVER="nginx"
            WEB_SERVER_EXPLICIT=true
            shift
            ;;
        --caddy)
            WEB_SERVER="caddy"
            WEB_SERVER_EXPLICIT=true
            shift
            ;;
        --acme-port)
            if [ -n "$2" ] && [[ "$2" =~ ^[0-9]+$ ]]; then
                ACME_PORT="$2"
                shift 2
            else
                log_error "--acme-port requires a valid port number"
                exit 1
            fi
            ;;
        --acme-port=*)
            ACME_PORT="${1#*=}"
            if ! [[ "$ACME_PORT" =~ ^[0-9]+$ ]]; then
                log_error "--acme-port requires a valid port number"
                exit 1
            fi
            shift
            ;;
        --debug)
            # Already handled at the top of the script
            shift
            ;;
        --tcp)
            # Use TCP port instead of Unix socket (nginx only)
            USE_SOCKET=false
            SOCKET_MODE_FLAG="--tcp"
            shift
            ;;
        --socket)
            # Use Unix socket (default for nginx)
            USE_SOCKET=true
            SOCKET_MODE_FLAG="--socket"
            shift
            ;;
        --h3|--quic|--enable-h3)
            # Enable HTTP/3 (QUIC) in Caddy (off by default; Reality is TCP-only)
            ENABLE_H3=true
            shift
            ;;
        --no-randomize|--no-mutate)
            # Disable per-install template mutation (serve templates as downloaded)
            RANDOMIZE_TEMPLATE=false
            shift
            ;;
        --force|-f)
            # Force mode - skip DNS validation and interactive prompts
            FORCE_MODE=true
            shift
            ;;
        --domain)
            if [ -n "$2" ] && [[ ! "$2" =~ ^- ]]; then
                FORCE_DOMAIN="$2"
                shift 2
            else
                log_error "--domain requires a domain name"
                exit 1
            fi
            ;;
        --domain=*)
            FORCE_DOMAIN="${1#*=}"
            if [ -z "$FORCE_DOMAIN" ]; then
                log_error "--domain requires a domain name"
                exit 1
            fi
            shift
            ;;
        --port)
            if [ -n "$2" ] && [[ "$2" =~ ^[0-9]+$ ]]; then
                FORCE_PORT="$2"
                shift 2
            else
                log_error "--port requires a valid port number"
                exit 1
            fi
            ;;
        --port=*)
            FORCE_PORT="${1#*=}"
            if ! [[ "$FORCE_PORT" =~ ^[0-9]+$ ]]; then
                log_error "--port requires a valid port number"
                exit 1
            fi
            shift
            ;;
        --template)
            if [ -n "$2" ] && [[ "$2" =~ ^[0-9]+$ ]]; then
                FORCE_TEMPLATE="$2"
                shift 2
            else
                log_error "--template requires a template number (1-11)"
                exit 1
            fi
            ;;
        --template=*)
            FORCE_TEMPLATE="${1#*=}"
            if ! [[ "$FORCE_TEMPLATE" =~ ^[0-9]+$ ]]; then
                log_error "--template requires a template number (1-11)"
                exit 1
            fi
            shift
            ;;
        --ssl-cert)
            if [ -n "$2" ] && [[ ! "$2" =~ ^- ]]; then
                MANUAL_SSL_CERT="$2"
                shift 2
            else
                log_error "--ssl-cert requires a path to certificate file"
                exit 1
            fi
            ;;
        --ssl-cert=*)
            MANUAL_SSL_CERT="${1#*=}"
            if [ -z "$MANUAL_SSL_CERT" ]; then
                log_error "--ssl-cert requires a path to certificate file"
                exit 1
            fi
            shift
            ;;
        --ssl-key)
            if [ -n "$2" ] && [[ ! "$2" =~ ^- ]]; then
                MANUAL_SSL_KEY="$2"
                shift 2
            else
                log_error "--ssl-key requires a path to key file"
                exit 1
            fi
            ;;
        --ssl-key=*)
            MANUAL_SSL_KEY="${1#*=}"
            if [ -z "$MANUAL_SSL_KEY" ]; then
                log_error "--ssl-key requires a path to key file"
                exit 1
            fi
            shift
            ;;
        -*)
            log_error "Unknown option: $1"
            echo "Use --help for usage information."
            exit 1
            ;;
        *)
            if [ -z "$COMMAND" ]; then
                COMMAND="$1"
            else
                ARGS+=("$1")
            fi
            shift
            ;;
    esac
done

# Initialize web server configuration based on selection
init_web_server_config() {
    case "$WEB_SERVER" in
        nginx)
            CONTAINER_NAME="nginx-selfsteal"
            VOLUME_PREFIX="nginx"
            APP_DIR="/opt/nginx-selfsteal"
            HTML_DIR="/opt/nginx-selfsteal/html"
            WEB_SERVER_CONFIG_FILE="nginx.conf"
            ;;
        caddy|*)
            CONTAINER_NAME="caddy-selfsteal"
            VOLUME_PREFIX="caddy"
            APP_DIR="/opt/caddy"
            HTML_DIR="/opt/caddy/html"
            WEB_SERVER_CONFIG_FILE="Caddyfile"
            ;;
    esac
}

# Detect existing installation
detect_existing_installation() {
    if [ -d "/opt/nginx-selfsteal" ] && [ -f "/opt/nginx-selfsteal/docker-compose.yml" ]; then
        WEB_SERVER="nginx"
    elif [ -d "/opt/caddy" ] && [ -f "/opt/caddy/docker-compose.yml" ]; then
        WEB_SERVER="caddy"
    fi
    init_web_server_config
}

# Ask which web server to install when none was chosen by flag.
# Asks only on a fresh host in an interactive terminal: --caddy/--nginx,
# --force and non-interactive runs keep the old default (Caddy).
# An existing installation is kept as the target, so a bare `install`
# never offers to replace Nginx with Caddy by accident.
installed_web_server_exists() {
    [ -f "/opt/nginx-selfsteal/docker-compose.yml" ] || [ -f "/opt/caddy/docker-compose.yml" ]
}

stdin_is_terminal() {
    [ -t 0 ]
}

select_web_server_interactive() {
    [ "$WEB_SERVER_EXPLICIT" = true ] && return 0

    if installed_web_server_exists; then
        detect_existing_installation
        return 0
    fi

    [ "$FORCE_MODE" = true ] && return 0
    stdin_is_terminal || return 0

    local nginx_mode="Unix socket"
    [ "$USE_SOCKET" = false ] && nginx_mode="TCP"

    echo -e "${WHITE}🌐 Select web server:${NC}"
    echo -e "   ${WHITE}1)${NC} Caddy ${GRAY}(default; automatic SSL)${NC}"
    echo -e "   ${WHITE}2)${NC} Nginx ${GRAY}($nginx_mode; quieter against active probing)${NC}"
    echo

    local choice
    while true; do
        read -r -p "Select option [1-2, Enter = 1]: " choice || choice=""
        case "$choice" in
            ""|1) WEB_SERVER="caddy"; break ;;
            2)    WEB_SERVER="nginx"; break ;;
            *)    echo -e "${RED}❌ Enter 1 or 2${NC}" ;;
        esac
    done
    # WEB_SERVER_EXPLICIT stays false: the answer is per install attempt, so a
    # cancelled install (or uninstall + install) in the menu asks again.
    init_web_server_config
    echo
}

# Initialize config
init_web_server_config
# Fetch IP address with fallback
get_server_ip() {
    local ip
    ip=$(curl -s -4 --connect-timeout 5 ifconfig.io 2>/dev/null) || \
    ip=$(curl -s -4 --connect-timeout 5 icanhazip.com 2>/dev/null) || \
    ip=$(curl -s -4 --connect-timeout 5 ipecho.net/plain 2>/dev/null) || \
    ip="127.0.0.1"
    echo "${ip:-127.0.0.1}"
}
# help needs no network; skip the IP lookup so it prints at once offline.
if [ "$COMMAND" = "help" ]; then
    NODE_IP=""
else
    NODE_IP=$(get_server_ip)
fi

# Check if running as root
check_running_as_root() {
    if [ "${EUID:-$(id -u)}" -ne 0 ]; then
        log_error "This script must be run as root (use sudo)"
        exit 1
    fi
}

# Check system requirements
# Install Docker using official script
install_docker() {
    log_info "Installing Docker..."
    echo -ne "${CYAN}📦 Installing Docker... ${NC}"
    
    # Run installation silently, capture output for error reporting
    local install_log=$(mktemp)
    if curl -fsSL https://get.docker.com 2>/dev/null | sh >"$install_log" 2>&1; then
        rm -f "$install_log"
        
        # Start and enable Docker service
        if command -v systemctl >/dev/null 2>&1; then
            systemctl start docker >/dev/null 2>&1 || true
            systemctl enable docker >/dev/null 2>&1 || true
        fi
        
        log_success "Docker installed successfully"
        echo -e "${GREEN}Done!${NC}"
        return 0
    else
        echo -e "${RED}Failed!${NC}"
        log_error "Failed to install Docker"
        echo -e "${RED}❌ Installation failed. Error log:${NC}"
        tail -20 "$install_log" 2>/dev/null
        rm -f "$install_log"
        return 1
    fi
}

check_system_requirements() {
    echo -e "${WHITE}🔍 Checking System Requirements${NC}"
    echo -e "${GRAY}$(printf '─%.0s' $(seq 1 40))${NC}"
    echo

    local requirements_met=true

    # Check Docker
    if ! command -v docker >/dev/null 2>&1; then
        echo -e "${YELLOW}⚠️  Docker is not installed${NC}"
        echo -e "${CYAN}   Installing Docker automatically...${NC}"
        echo
        
        if install_docker; then
            local docker_version=$(docker --version | cut -d' ' -f3 | tr -d ',')
            echo -e "${GREEN}✅ Docker installed: $docker_version${NC}"
        else
            echo -e "${RED}❌ Failed to install Docker${NC}"
            echo -e "${GRAY}   Please install Docker manually: curl -fsSL https://get.docker.com | sh${NC}"
            requirements_met=false
        fi
    else
        local docker_version=$(docker --version | cut -d' ' -f3 | tr -d ',')
        echo -e "${GREEN}✅ Docker installed: $docker_version${NC}"
    fi

    # Check Docker Compose (Docker 20.10+ includes compose as plugin)
    if ! docker compose version >/dev/null 2>&1; then
        echo -e "${YELLOW}⚠️  Docker Compose V2 is not available${NC}"
        echo -e "${GRAY}   Note: Docker Compose V2 is included with modern Docker installations${NC}"
        
        # If Docker was just installed, it should have compose
        if command -v docker >/dev/null 2>&1; then
            echo -e "${GRAY}   Checking again after Docker installation...${NC}"
            sleep 1
            if docker compose version >/dev/null 2>&1; then
                local compose_version=$(docker compose version --short 2>/dev/null || echo "unknown")
                echo -e "${GREEN}✅ Docker Compose V2: $compose_version${NC}"
            else
                echo -e "${RED}❌ Docker Compose V2 is still not available${NC}"
                requirements_met=false
            fi
        else
            requirements_met=false
        fi
    else
        local compose_version=$(docker compose version --short 2>/dev/null || echo "unknown")
        echo -e "${GREEN}✅ Docker Compose V2: $compose_version${NC}"
    fi

    # Check curl
    if ! command -v curl >/dev/null 2>&1; then
        echo -e "${RED}❌ curl is not installed${NC}"
        requirements_met=false
    else
        echo -e "${GREEN}✅ curl is available${NC}"
    fi

    # cron: acme.sh (Nginx auto-SSL) won't install without crontab and keeps
    # its renewal job there. Caddy and --ssl-cert installs don't need it.
    if [ "$WEB_SERVER" = "nginx" ] && [ -z "$MANUAL_SSL_CERT" ]; then
        if ensure_cron_installed; then
            echo -e "${GREEN}✅ cron is available (acme.sh auto-renewal)${NC}"
        else
            echo -e "${RED}❌ cron is required by acme.sh for Nginx auto-SSL${NC}"
            requirements_met=false
        fi
    fi

    # Check available disk space
    local available_space=$(df / | tail -1 | awk '{print $4}')
    local available_gb=$((available_space / 1024 / 1024))
    
    if [ $available_gb -lt 1 ]; then
        echo -e "${RED}❌ Insufficient disk space: ${available_gb}GB available${NC}"
        requirements_met=false
    else
        echo -e "${GREEN}✅ Sufficient disk space: ${available_gb}GB available${NC}"
    fi

    echo

    if [ "$requirements_met" = false ]; then
        echo -e "${RED}❌ System requirements not met!${NC}"
        return 1
    else
        echo -e "${GREEN}🎉 All system requirements satisfied!${NC}"
        return 0
    fi
}


validate_domain_dns() {
    local domain="$1"
    local server_ip="$2"
    
    echo -e "${WHITE}🔍 Validating DNS Configuration${NC}"
    echo -e "${GRAY}$(printf '─%.0s' $(seq 1 40))${NC}"
    echo
    
    # Check if domain format is valid
    if ! [[ "$domain" =~ ^[a-zA-Z0-9]([a-zA-Z0-9\-]{0,61}[a-zA-Z0-9])?(\.[a-zA-Z0-9]([a-zA-Z0-9\-]{0,61}[a-zA-Z0-9])?)*$ ]]; then
        echo -e "${RED}❌ Invalid domain format!${NC}"
        echo -e "${GRAY}   Domain should be in format: subdomain.domain.com${NC}"
        return 1
    fi
    
    echo -e "${WHITE}📝 Domain:${NC} $domain"
    echo -e "${WHITE}🖥️  Server IP:${NC} $server_ip"
    echo
    
    # Check if dig is available
    if ! command -v dig >/dev/null 2>&1; then
        echo -e "${YELLOW}⚠️  Installing dig utility...${NC}"
        if command -v apt-get >/dev/null 2>&1; then
            apt-get update >/dev/null 2>&1
            apt-get install -y dnsutils >/dev/null 2>&1
        elif command -v yum >/dev/null 2>&1; then
            yum install -y bind-utils >/dev/null 2>&1
        elif command -v dnf >/dev/null 2>&1; then
            dnf install -y bind-utils >/dev/null 2>&1
        else
            echo -e "${RED}❌ Cannot install dig utility automatically${NC}"
            echo -e "${GRAY}   Please install manually: apt install dnsutils${NC}"
            return 1
        fi
        
        if ! command -v dig >/dev/null 2>&1; then
            echo -e "${RED}❌ Failed to install dig utility${NC}"
            return 1
        fi
        echo -e "${GREEN}✅ dig utility installed${NC}"
        echo
    fi
    
    # Perform DNS lookups
    echo -e "${WHITE}🔍 Checking DNS Records:${NC}"
    echo
    
    # Initialize dns_match to false
    local dns_match="false"
    
    # A record check
    echo -e "${GRAY}   Checking A record...${NC}"
    local a_records=$(dig +short A "$domain" 2>/dev/null | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$')
    
    if [ -z "$a_records" ]; then
        echo -e "${RED}   ❌ No A record found${NC}"
        local dns_status="failed"
    else
        echo -e "${GREEN}   ✅ A record found:${NC}"
        while IFS= read -r ip; do
            echo -e "${GRAY}      → $ip${NC}"
            if [ "$ip" = "$server_ip" ]; then
                dns_match="true"
            fi
        done <<< "$a_records"
    fi
    
    # AAAA record check (IPv6)
    echo -e "${GRAY}   Checking AAAA record...${NC}"
    local aaaa_records=$(dig +short AAAA "$domain" 2>/dev/null)
    
    if [ -z "$aaaa_records" ]; then
        echo -e "${GRAY}   ℹ️  No AAAA record found (IPv6)${NC}"
    else
        echo -e "${GREEN}   ✅ AAAA record found:${NC}"
        while IFS= read -r ip; do
            echo -e "${GRAY}      → $ip${NC}"
        done <<< "$aaaa_records"
    fi
    
    # CNAME record check
    echo -e "${GRAY}   Checking CNAME record...${NC}"
    local cname_record=$(dig +short CNAME "$domain" 2>/dev/null)
    
    if [ -n "$cname_record" ]; then
        echo -e "${GREEN}   ✅ CNAME record found:${NC}"
        echo -e "${GRAY}      → $cname_record${NC}"
        
        # Check CNAME target
        echo -e "${GRAY}   Resolving CNAME target...${NC}"
        local cname_a_records=$(dig +short A "$cname_record" 2>/dev/null | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$')
        
        if [ -n "$cname_a_records" ]; then
            echo -e "${GREEN}   ✅ CNAME target resolved:${NC}"
            while IFS= read -r ip; do
                echo -e "${GRAY}      → $ip${NC}"
                if [ "$ip" = "$server_ip" ]; then
                    dns_match="true"
                fi
            done <<< "$cname_a_records"
        fi
    else
        echo -e "${GRAY}   ℹ️  No CNAME record found${NC}"
    fi
    
    echo
    
    # DNS propagation check with multiple servers
    echo -e "${WHITE}🌐 Checking DNS Propagation:${NC}"
    echo
    
    local dns_servers=("8.8.8.8" "1.1.1.1" "208.67.222.222" "9.9.9.9")
    local propagation_count=0
    
    for dns_server in "${dns_servers[@]}"; do
        echo -e "${GRAY}   Checking via $dns_server...${NC}"
        local remote_a=$(dig @"$dns_server" +short A "$domain" 2>/dev/null | head -1)
        
        if [ -n "$remote_a" ] && [[ "$remote_a" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
            if [ "$remote_a" = "$server_ip" ]; then
                echo -e "${GREEN}   ✅ $remote_a (matches server)${NC}"
                ((propagation_count++))
            else
                echo -e "${YELLOW}   ⚠️  $remote_a (different IP)${NC}"
            fi
        else
            echo -e "${RED}   ❌ No response${NC}"
        fi
    done
    
    echo
    
    # Port availability check (только важные для Reality)
    echo -e "${WHITE}🔧 Checking Port Availability:${NC}"
    echo
    
    # Check if port 443 is free (should be free for Xray)
    echo -e "${GRAY}   Checking port 443 availability...${NC}"
    if ss -tlnp | grep -q ":443 "; then
        echo -e "${YELLOW}   ⚠️  Port 443 is occupied${NC}"
        echo -e "${GRAY}      This port will be needed for Xray Reality${NC}"
        local port_info=$(ss -tlnp | grep ":443 " | head -1 | awk '{print $1, $4}')
        echo -e "${GRAY}      Current: $port_info${NC}"
    else
        echo -e "${GREEN}   ✅ Port 443 is available for Xray${NC}"
    fi
    
    # Check if port 80 is free (used for HTTP redirects)
    echo -e "${GRAY}   Checking port 80 availability...${NC}"
    if ss -tlnp | grep -q ":80 "; then
        echo -e "${YELLOW}   ⚠️  Port 80 is occupied${NC}"
        if [ "$WEB_SERVER" = "nginx" ]; then
            echo -e "${GRAY}      Nginx needs this port (certificates, HTTP → HTTPS redirect) - installation will stop until it is free${NC}"
        else
            echo -e "${GRAY}      This port will be used for HTTP → HTTPS redirects${NC}"
        fi
        local port80_occupied=$(ss -tlnp | grep ":80 " | head -1)
        echo -e "${GRAY}      Current: $port80_occupied${NC}"
    else
        echo -e "${GREEN}   ✅ Port 80 is available for HTTP redirects${NC}"
    fi
    
    echo
    
    # Summary and recommendations
    echo -e "${WHITE}📋 DNS Validation Summary:${NC}"
    echo -e "${GRAY}$(printf '─%.0s' $(seq 1 35))${NC}"
    
    if [ "$dns_match" = "true" ]; then
        echo -e "${GREEN}✅ Domain correctly points to this server${NC}"
        echo -e "${GREEN}✅ DNS propagation: $propagation_count/4 servers${NC}"
        
        if [ "$propagation_count" -ge 2 ]; then
            echo -e "${GREEN}✅ DNS propagation looks good${NC}"
            return 0
        else
            echo -e "${YELLOW}⚠️  DNS propagation is limited${NC}"
            echo -e "${GRAY}   This might cause issues if needed${NC}"
        fi
    else
        echo -e "${RED}❌ Domain does not point to this server${NC}"
        echo -e "${GRAY}   Expected IP: $server_ip${NC}"
        
        if [ -n "$a_records" ]; then
            echo -e "${GRAY}   Current IPs: $(echo "$a_records" | tr '\n' ' ')${NC}"
        fi
    fi
    
    echo
    echo -e "${WHITE}🔧 Setup Requirements for Reality:${NC}"
    echo -e "${GRAY}   • Domain must point to this server ✓${NC}"
    echo -e "${GRAY}   • Port 443 must be free for Xray ✓${NC}"
    echo -e "${GRAY}   • Port 80 will be used for HTTP → HTTPS redirects${NC}"
    if [ "$WEB_SERVER" = "caddy" ]; then
        echo -e "${GRAY}   • Caddy will serve content on internal port${NC}"
    else
        if [ "$USE_SOCKET" = true ]; then
            echo -e "${GRAY}   • Nginx will use Unix socket: $SOCKET_PATH${NC}"
        else
            echo -e "${GRAY}   • Nginx will serve content on internal port${NC}"
        fi
    fi
    echo -e "${GRAY}   • Configure Xray Reality AFTER installation${NC}"
    
    echo
    
    # Ask user decision
    if [ "$dns_match" = "true" ] && [ "$propagation_count" -ge 2 ]; then
        echo -e "${GREEN}🎉 DNS validation passed! Ready for installation.${NC}"
        return 0
    else
        echo -e "${YELLOW}⚠️  DNS validation has warnings.${NC}"
        echo
        read -p "Do you want to continue anyway? [y/N]: " -r continue_anyway
        
        if [[ $continue_anyway =~ ^[Yy]$ ]]; then
            echo -e "${YELLOW}⚠️  Continuing with installation despite DNS issues...${NC}"
            return 0
        else
            echo -e "${GRAY}Installation cancelled. Please fix DNS configuration first.${NC}"
            return 1
        fi
    fi
}

# Create Caddy configuration files
create_caddy_config() {
    local domain="$1"
    local port="$2"
    
    # Determine if using manual SSL certificates
    local use_manual_ssl=false
    local ssl_source="Automatic (Caddy internal)"
    if [ -n "$MANUAL_SSL_CERT" ] && [ -n "$MANUAL_SSL_KEY" ]; then
        use_manual_ssl=true
        ssl_source="Manual (wildcard certificate)"
    fi
    
    # Create .env file
    cat > "$APP_DIR/.env" << EOF
# Caddy for Reality Selfsteal Configuration
# Web Server: Caddy
# Domain Configuration
SELF_STEAL_DOMAIN=$domain
SELF_STEAL_PORT=$port

# Generated on $(date)
# Server IP: $NODE_IP
# SSL: $ssl_source
EOF

    log_success ".env file created"
    
    # Handle manual SSL certificates
    if [ "$use_manual_ssl" = true ]; then
        echo
        echo -e "${WHITE}🔐 SSL Certificate Configuration${NC}"
        echo -e "${GRAY}$(printf '─%.0s' $(seq 1 40))${NC}"
        echo
        
        log_info "Using manual SSL certificates..."
        
        # Create SSL directory
        create_dir_safe "$APP_DIR/ssl" || return 1
        
        # Validate that files exist
        if [ ! -f "$MANUAL_SSL_CERT" ]; then
            log_error "SSL certificate file not found: $MANUAL_SSL_CERT"
            return 1
        fi
        if [ ! -f "$MANUAL_SSL_KEY" ]; then
            log_error "SSL key file not found: $MANUAL_SSL_KEY"
            return 1
        fi
        
        # Copy certificates to SSL directory
        cp "$MANUAL_SSL_CERT" "$APP_DIR/ssl/fullchain.crt" || {
            log_error "Failed to copy SSL certificate"
            return 1
        }
        cp "$MANUAL_SSL_KEY" "$APP_DIR/ssl/private.key" || {
            log_error "Failed to copy SSL key"
            return 1
        }
        
        # Set proper permissions
        chmod 600 "$APP_DIR/ssl/private.key"
        chmod 644 "$APP_DIR/ssl/fullchain.crt"
        
        log_success "Manual SSL certificates installed"
        
        # Validate certificate matches domain (or is wildcard)
        local cert_domain
        cert_domain=$(openssl x509 -in "$APP_DIR/ssl/fullchain.crt" -noout -subject 2>/dev/null | grep -oP 'CN\s*=\s*\K[^,]+' || true)
        
        if [ -n "$cert_domain" ]; then
            echo -e "${GRAY}   Certificate CN: $cert_domain${NC}"
            
            # Check if it's a wildcard that matches
            if [[ "$cert_domain" == "*."* ]]; then
                local wildcard_base="${cert_domain#\*.}"
                if [[ "$domain" == *".$wildcard_base" ]] || [[ "$domain" == "$wildcard_base" ]]; then
                    log_success "Wildcard certificate matches domain"
                else
                    log_warning "Wildcard certificate may not match domain $domain"
                fi
            elif [ "$cert_domain" != "$domain" ]; then
                log_warning "Certificate CN ($cert_domain) doesn't match domain ($domain)"
            else
                log_success "Certificate matches domain"
            fi
        fi
    fi

    # Create docker-compose.yml with or without SSL volume
    if [ "$use_manual_ssl" = true ]; then
        cat > "$APP_DIR/docker-compose.yml" << EOF
services:
  caddy:
    image: caddy:${CADDY_VERSION}
    container_name: ${CONTAINER_NAME}
    restart: unless-stopped
    volumes:
      - ./Caddyfile:/etc/caddy/Caddyfile
      - ${HTML_DIR}:/var/www/html
      - ./logs:/var/log/caddy
      - ./ssl:/etc/caddy/ssl:ro
      - ${VOLUME_PREFIX}_data:/data
      - ${VOLUME_PREFIX}_config:/config
    env_file:
      - .env
    network_mode: "host"
    logging:
      driver: "json-file"
      options:
        max-size: "10m"
        max-file: "3"

volumes:
  ${VOLUME_PREFIX}_data:
  ${VOLUME_PREFIX}_config:
EOF
        log_success "docker-compose.yml created (with manual SSL)"
    else
        cat > "$APP_DIR/docker-compose.yml" << EOF
services:
  caddy:
    image: caddy:${CADDY_VERSION}
    container_name: ${CONTAINER_NAME}
    restart: unless-stopped
    volumes:
      - ./Caddyfile:/etc/caddy/Caddyfile
      - ${HTML_DIR}:/var/www/html
      - ./logs:/var/log/caddy
      - ${VOLUME_PREFIX}_data:/data
      - ${VOLUME_PREFIX}_config:/config
    env_file:
      - .env
    network_mode: "host"
    logging:
      driver: "json-file"
      options:
        max-size: "10m"
        max-file: "3"

volumes:
  ${VOLUME_PREFIX}_data:
  ${VOLUME_PREFIX}_config:
EOF
        log_success "docker-compose.yml created"
    fi

    # Create Caddyfile - different config for manual vs automatic SSL
    if [ "$use_manual_ssl" = true ]; then
        # Caddyfile with manual SSL certificates
        cat > "$APP_DIR/Caddyfile" << 'EOF'
{
	https_port {$SELF_STEAL_PORT}
	default_bind 127.0.0.1
	servers {
		protocols __CADDY_PROTOCOLS__
		listener_wrappers {
			proxy_protocol {
				allow 127.0.0.1/32
			}
			tls
		}
	}
	auto_https disable_redirects
	# Disable the admin API (:2019). We never use `caddy reload`/admin here
	# (Caddy is managed via docker compose), and its default bind resolves the
	# hostname "localhost" — which fails under network_mode: host when the
	# container has no 127.0.0.1 localhost entry, causing a boot loop.
	admin off
	log {
		output file /var/log/caddy/access.log {
			roll_size 10MB
			roll_keep 5
			roll_keep_for 720h
		}
		level ERROR
		format json
	}
}

http://{$SELF_STEAL_DOMAIN} {
	bind 0.0.0.0
	redir https://{$SELF_STEAL_DOMAIN}{uri} permanent
	log {
		output file /var/log/caddy/redirect.log {
			roll_size 5MB
			roll_keep 3
			roll_keep_for 168h
		}
	}
}

https://{$SELF_STEAL_DOMAIN} {
	# Compression (gzip only) + headers to mirror the mainstream nginx profile.
	# zstd Content-Encoding is rare on real sites; gzip matches the working nginx.
	encode gzip
	header {
		-Server
		X-Content-Type-Options "nosniff"
		X-Frame-Options "SAMEORIGIN"
		X-XSS-Protection "1; mode=block"
	}
	tls /etc/caddy/ssl/fullchain.crt /etc/caddy/ssl/private.key
	root * /var/www/html
	try_files {path} /index.html
	file_server
	log {
		output file /var/log/caddy/access.log {
			roll_size 10MB
			roll_keep 5
			roll_keep_for 720h
		}
		level ERROR
	}
}

:{$SELF_STEAL_PORT} {
	tls internal
	respond 204
	log off
}

:80 {
	bind 0.0.0.0
	respond 204
	log off
}
EOF
        log_success "Caddyfile created (with manual SSL)"
    else
        # Caddyfile with automatic SSL (Caddy internal)
        cat > "$APP_DIR/Caddyfile" << 'EOF'
{
	https_port {$SELF_STEAL_PORT}
	default_bind 127.0.0.1
	servers {
		protocols __CADDY_PROTOCOLS__
		listener_wrappers {
			proxy_protocol {
				allow 127.0.0.1/32
			}
			tls
		}
	}
	auto_https disable_redirects
	# Disable the admin API (:2019). We never use `caddy reload`/admin here
	# (Caddy is managed via docker compose), and its default bind resolves the
	# hostname "localhost" — which fails under network_mode: host when the
	# container has no 127.0.0.1 localhost entry, causing a boot loop.
	admin off
	log {
		output file /var/log/caddy/access.log {
			roll_size 10MB
			roll_keep 5
			roll_keep_for 720h
		}
		level ERROR
		format json
	}
}

http://{$SELF_STEAL_DOMAIN} {
	bind 0.0.0.0
	redir https://{$SELF_STEAL_DOMAIN}{uri} permanent
	log {
		output file /var/log/caddy/redirect.log {
			roll_size 5MB
			roll_keep 3
			roll_keep_for 168h
		}
	}
}

https://{$SELF_STEAL_DOMAIN} {
	# Compression (gzip only) + headers to mirror the mainstream nginx profile.
	# zstd Content-Encoding is rare on real sites; gzip matches the working nginx.
	encode gzip
	header {
		-Server
		X-Content-Type-Options "nosniff"
		X-Frame-Options "SAMEORIGIN"
		X-XSS-Protection "1; mode=block"
	}
	root * /var/www/html
	try_files {path} /index.html
	file_server
	log {
		output file /var/log/caddy/access.log {
			roll_size 10MB
			roll_keep 5
			roll_keep_for 720h
		}
		level ERROR
	}
}

:{$SELF_STEAL_PORT} {
	tls internal
	respond 204
	log off
}

:80 {
	bind 0.0.0.0
	respond 204
	log off
}
EOF
        log_success "Caddyfile created"
    fi

    # Apply HTTP/3 toggle. Default = "h1 h2" (TCP-only, matches Reality + nginx).
    # --h3/--quic switches to "h1 h2 h3" and lets Caddy advertise/serve QUIC.
    local caddy_protocols="h1 h2"
    if [ "${ENABLE_H3:-false}" = true ]; then
        caddy_protocols="h1 h2 h3"
    fi
    sed -i "s|__CADDY_PROTOCOLS__|$caddy_protocols|g" "$APP_DIR/Caddyfile"
    if [ "$caddy_protocols" = "h1 h2" ]; then
        log_info "HTTP/3 (QUIC) disabled — TCP-only profile (enable with --h3 if you need it)"
    else
        log_warning "HTTP/3 (QUIC) enabled — note: Reality forwards TCP only, so QUIC/UDP is still not actually served"
    fi
}

# Create Nginx configuration files
create_nginx_config() {
    local domain="$1"
    local port="$2"
    
    [ "$DEBUG_MODE" = true ] && echo "DEBUG: create_nginx_config started, domain=$domain, port=$port"
    
    # Create .env file
    local connection_mode="socket"
    local connection_target="$SOCKET_PATH"
    if [ "$USE_SOCKET" != true ]; then
        connection_mode="tcp"
        connection_target="127.0.0.1:$port"
    fi
    
    # Determine SSL source
    local ssl_source="ACME (Let's Encrypt)"
    if [ -n "$MANUAL_SSL_CERT" ] && [ -n "$MANUAL_SSL_KEY" ]; then
        ssl_source="Manual (wildcard certificate)"
    fi
    
    cat > "$APP_DIR/.env" << EOF
# Nginx for Reality Selfsteal Configuration
# Web Server: Nginx
# Domain Configuration
SELF_STEAL_DOMAIN=$domain
SELF_STEAL_PORT=$port

# Connection Mode: $connection_mode
# Xray target: $connection_target
# xver: 1 (proxy_protocol v1)

# Generated on $(date)
# Server IP: $NODE_IP
# SSL: $ssl_source
EOF

    log_success ".env file created"
    
    [ "$DEBUG_MODE" = true ] && echo "DEBUG: Creating SSL directory"
    
    # Create SSL directory
    create_dir_safe "$APP_DIR/ssl" || return 1
    
    # Create HTML directory for webroot (needed for ACME)
    create_dir_safe "$HTML_DIR" || return 1
    create_dir_safe "$HTML_DIR/.well-known/acme-challenge" || return 1
    
    [ "$DEBUG_MODE" = true ] && echo "DEBUG: Directories created, starting SSL certificate process"
    
    # Obtain SSL certificate via ACME or use manual certificates
    echo
    echo -e "${WHITE}🔐 SSL Certificate Configuration${NC}"
    echo -e "${GRAY}$(printf '─%.0s' $(seq 1 40))${NC}"
    echo
    
    # Check if manual SSL certificates are provided
    if [ -n "$MANUAL_SSL_CERT" ] && [ -n "$MANUAL_SSL_KEY" ]; then
        log_info "Using manual SSL certificates..."
        
        # Validate that files exist
        if [ ! -f "$MANUAL_SSL_CERT" ]; then
            log_error "SSL certificate file not found: $MANUAL_SSL_CERT"
            return 1
        fi
        if [ ! -f "$MANUAL_SSL_KEY" ]; then
            log_error "SSL key file not found: $MANUAL_SSL_KEY"
            return 1
        fi
        
        # Copy certificates to SSL directory
        cp "$MANUAL_SSL_CERT" "$APP_DIR/ssl/fullchain.crt" || {
            log_error "Failed to copy SSL certificate"
            return 1
        }
        cp "$MANUAL_SSL_KEY" "$APP_DIR/ssl/private.key" || {
            log_error "Failed to copy SSL key"
            return 1
        }
        
        # Set proper permissions
        chmod 600 "$APP_DIR/ssl/private.key"
        chmod 644 "$APP_DIR/ssl/fullchain.crt"
        
        log_success "Manual SSL certificates installed"
        
        # Validate certificate matches domain (or is wildcard)
        local cert_domain
        cert_domain=$(openssl x509 -in "$APP_DIR/ssl/fullchain.crt" -noout -subject 2>/dev/null | grep -oP 'CN\s*=\s*\K[^,]+' || true)
        
        if [ -n "$cert_domain" ]; then
            echo -e "${GRAY}   Certificate CN: $cert_domain${NC}"
            
            # Check if it's a wildcard that matches
            if [[ "$cert_domain" == "*."* ]]; then
                local wildcard_base="${cert_domain#\*.}"
                if [[ "$domain" == *".$wildcard_base" ]] || [[ "$domain" == "$wildcard_base" ]]; then
                    log_success "Wildcard certificate matches domain"
                else
                    log_warning "Wildcard certificate may not match domain $domain"
                fi
            elif [ "$cert_domain" != "$domain" ]; then
                log_warning "Certificate CN ($cert_domain) doesn't match domain ($domain)"
            else
                log_success "Certificate matches domain"
            fi
        fi
        
        # Show certificate info
        show_ssl_certificate_info "$APP_DIR/ssl/fullchain.crt" "$domain"
    else
        # Use ACME for certificate: HTTP-01 on port 80 (free at this point,
        # Nginx is not running yet), TLS-ALPN-01 only as a fallback
        log_info "Obtaining SSL certificate from Let's Encrypt..."
        echo -e "${GRAY}   Method: HTTP-01 on port 80; fallback TLS-ALPN-01 via a temporary 443 -> ${ACME_PORT:-${ACME_FALLBACK_PORTS[0]}} redirect${NC}"
        echo
        
        [ "$DEBUG_MODE" = true ] && echo "DEBUG: Calling issue_ssl_certificate"
        
        # Issue certificate with skip_reload=true since container doesn't exist yet
        if issue_ssl_certificate "$domain" "$APP_DIR/ssl" "true"; then
            log_success "SSL certificate obtained successfully"
            
            # Setup auto-renewal
            setup_ssl_auto_renewal
        else
            log_error "Failed to obtain SSL certificate"
            show_acme_troubleshooting "$domain"
            
            # In force mode, auto-generate self-signed certificate
            if [ "$FORCE_MODE" = true ]; then
                log_warning "Force mode: generating self-signed certificate..."
                openssl req -x509 -nodes -days 365 -newkey rsa:2048 \
                    -keyout "$APP_DIR/ssl/private.key" \
                    -out "$APP_DIR/ssl/fullchain.crt" \
                    -subj "/C=US/ST=State/L=City/O=Organization/CN=$domain" 2>/dev/null || {
                    log_error "Failed to generate self-signed certificate"
                    return 1
                }
                log_warning "Using self-signed certificate (browser warnings expected)"
            else
                read -p "Continue with self-signed certificate (not recommended)? [y/N]: " -r use_selfsigned
                if [[ $use_selfsigned =~ ^[Yy]$ ]]; then
                    log_warning "Generating self-signed certificate as fallback..."
                    openssl req -x509 -nodes -days 365 -newkey rsa:2048 \
                        -keyout "$APP_DIR/ssl/private.key" \
                        -out "$APP_DIR/ssl/fullchain.crt" \
                        -subj "/C=US/ST=State/L=City/O=Organization/CN=$domain" 2>/dev/null || {
                        log_error "Failed to generate self-signed certificate"
                        return 1
                    }
                    log_warning "Using self-signed certificate (browser warnings expected)"
                else
                    return 1
                fi
            fi
        fi
    fi  # End of SSL certificate configuration (manual vs ACME)
    
    [ "$DEBUG_MODE" = true ] && echo "DEBUG: SSL certificate process completed, creating docker-compose.yml"

    # Create docker-compose.yml with socket or TCP configuration
    if [ "$USE_SOCKET" = true ]; then
        cat > "$APP_DIR/docker-compose.yml" << EOF
services:
  nginx:
    image: nginx:${NGINX_VERSION}
    container_name: ${CONTAINER_NAME}
    restart: unless-stopped
    volumes:
      - ./nginx.conf:/etc/nginx/nginx.conf:ro
      - ./conf.d:/etc/nginx/conf.d:ro
      - ${HTML_DIR}:/var/www/html:ro
      - ./logs:/var/log/nginx
      - ./ssl:/etc/nginx/ssl:ro
      - /dev/shm:/dev/shm
    env_file:
      - .env
    network_mode: "host"
    logging:
      driver: "json-file"
      options:
        max-size: "10m"
        max-file: "3"
EOF
        log_success "docker-compose.yml created (Unix socket mode)"
    else
        cat > "$APP_DIR/docker-compose.yml" << EOF
services:
  nginx:
    image: nginx:${NGINX_VERSION}
    container_name: ${CONTAINER_NAME}
    restart: unless-stopped
    volumes:
      - ./nginx.conf:/etc/nginx/nginx.conf:ro
      - ./conf.d:/etc/nginx/conf.d:ro
      - ${HTML_DIR}:/var/www/html:ro
      - ./logs:/var/log/nginx
      - ./ssl:/etc/nginx/ssl:ro
    env_file:
      - .env
    network_mode: "host"
    logging:
      driver: "json-file"
      options:
        max-size: "10m"
        max-file: "3"
EOF
        log_success "docker-compose.yml created (TCP port mode)"
    fi
    
    # Create conf.d directory
    create_dir_safe "$APP_DIR/conf.d" || return 1

    # Create main nginx.conf
    cat > "$APP_DIR/nginx.conf" << 'EOF'
user nginx;
worker_processes auto;
worker_rlimit_nofile 65535;
error_log /var/log/nginx/error.log warn;
pid /var/run/nginx.pid;

events {
    worker_connections 4096;
    use epoll;
    multi_accept on;
}

http {
    include /etc/nginx/mime.types;
    default_type application/octet-stream;

    log_format main '$remote_addr - $remote_user [$time_local] "$request" '
                    '$status $body_bytes_sent "$http_referer" '
                    '"$http_user_agent" "$http_x_forwarded_for"';

    log_format proxy_protocol '$proxy_protocol_addr - $remote_user [$time_local] "$request" '
                              '$status $body_bytes_sent "$http_referer" '
                              '"$http_user_agent"';

    access_log /var/log/nginx/access.log main;

    # Performance optimizations
    sendfile on;
    tcp_nopush on;
    tcp_nodelay on;
    keepalive_timeout 65;
    keepalive_requests 1000;
    types_hash_max_size 2048;
    server_tokens off;

    # Buffer optimizations
    client_body_buffer_size 16k;
    client_header_buffer_size 1k;
    client_max_body_size 8m;
    large_client_header_buffers 4 8k;

    # Open file cache for static files
    open_file_cache max=10000 inactive=30s;
    open_file_cache_valid 60s;
    open_file_cache_min_uses 2;
    open_file_cache_errors on;

    # Gzip compression (aggressive)
    gzip on;
    gzip_vary on;
    gzip_proxied any;
    gzip_comp_level 6;
    gzip_min_length 256;
    gzip_buffers 16 8k;
    gzip_types text/plain text/css text/xml text/javascript application/json application/javascript 
               application/xml application/rss+xml application/atom+xml image/svg+xml
               application/x-javascript application/xhtml+xml application/x-font-ttf
               font/opentype image/x-icon;

    include /etc/nginx/conf.d/*.conf;
}
EOF

    log_success "nginx.conf created"

    # Create site configuration based on socket or TCP mode
    if [ "$USE_SOCKET" = true ]; then
        # Unix socket configuration for Xray Reality
        cat > "$APP_DIR/conf.d/selfsteal.conf" << EOF
# HTTP server - redirect and ACME challenge
server {
    listen 80 default_server;
    listen [::]:80 default_server;
    server_name $domain;
    
    # ACME challenge for Let's Encrypt certificate renewal
    location /.well-known/acme-challenge/ {
        root /var/www/html;
        try_files \$uri =404;
    }
    
    # Redirect all other traffic to HTTPS
    location / {
        return 301 https://\$host\$request_uri;
    }
}

# HTTPS server via Unix socket with proxy_protocol (for Xray Reality)
# Xray forwards traffic to $SOCKET_PATH with xver: 1 (proxy_protocol v1)
server {
    listen unix:$SOCKET_PATH ssl proxy_protocol http2;
    server_name $domain;

    # SSL Configuration with ACME certificates
    ssl_certificate /etc/nginx/ssl/fullchain.crt;
    ssl_certificate_key /etc/nginx/ssl/private.key;
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_ciphers ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES128-GCM-SHA256:ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-RSA-AES256-GCM-SHA384:ECDHE-ECDSA-CHACHA20-POLY1305:ECDHE-RSA-CHACHA20-POLY1305;
    ssl_prefer_server_ciphers off;
    ssl_session_cache shared:SSL:10m;
    ssl_session_timeout 1d;
    ssl_session_tickets off;

    # OCSP Stapling (faster TLS handshake)
    ssl_stapling on;
    ssl_stapling_verify on;
    resolver 1.1.1.1 8.8.8.8 valid=300s;
    resolver_timeout 5s;

    # Logging (proxy_protocol format includes real client IP)
    access_log /var/log/nginx/access.log proxy_protocol;
    error_log /var/log/nginx/error.log warn;

    # Root directory
    root /var/www/html;
    index index.html index.htm;

    # Security headers
    add_header X-Frame-Options "SAMEORIGIN" always;
    add_header X-Content-Type-Options "nosniff" always;
    add_header X-XSS-Protection "1; mode=block" always;

    location / {
        try_files \$uri \$uri/ /index.html;
    }

    # Cache static files
    location ~* \.(css|js|png|jpg|jpeg|gif|ico|svg|woff|woff2|ttf|eot)$ {
        expires 30d;
        add_header Cache-Control "public, immutable";
    }
}
EOF
        log_success "Nginx site configuration created (Unix socket: $SOCKET_PATH)"
        
        # Show Xray configuration hint
        echo
        echo -e "${CYAN}📋 Xray Reality Configuration:${NC}"
        echo -e "${GRAY}───────────────────────────────────────${NC}"
        echo -e "${WHITE}   \"target\": \"$SOCKET_PATH\",${NC}"
        echo -e "${WHITE}   \"xver\": 1${NC}"
        echo -e "${GRAY}───────────────────────────────────────${NC}"
        
    else
        # TCP port configuration
        cat > "$APP_DIR/conf.d/selfsteal.conf" << EOF
# HTTP server - redirect and ACME challenge
server {
    listen 80 default_server;
    listen [::]:80 default_server;
    server_name $domain;
    
    # ACME challenge for Let's Encrypt certificate renewal
    location /.well-known/acme-challenge/ {
        root /var/www/html;
        try_files \$uri =404;
    }
    
    # Redirect all other traffic to HTTPS
    location / {
        return 301 https://\$host\$request_uri;
    }
}

# HTTPS server with proxy_protocol support (for Reality)
# Port 443 is reserved for Xray - all HTTPS traffic comes via proxy_protocol
server {
    listen 127.0.0.1:$port ssl proxy_protocol http2;
    server_name $domain;

    # SSL Configuration with ACME certificates
    ssl_certificate /etc/nginx/ssl/fullchain.crt;
    ssl_certificate_key /etc/nginx/ssl/private.key;
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_ciphers ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES128-GCM-SHA256:ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-RSA-AES256-GCM-SHA384:ECDHE-ECDSA-CHACHA20-POLY1305:ECDHE-RSA-CHACHA20-POLY1305;
    ssl_prefer_server_ciphers off;
    ssl_session_cache shared:SSL:10m;
    ssl_session_timeout 1d;
    ssl_session_tickets off;

    # OCSP Stapling (faster TLS handshake)
    ssl_stapling on;
    ssl_stapling_verify on;
    resolver 1.1.1.1 8.8.8.8 valid=300s;
    resolver_timeout 5s;

    # Logging (proxy_protocol format includes real client IP)
    access_log /var/log/nginx/access.log proxy_protocol;
    error_log /var/log/nginx/error.log warn;

    # Root directory
    root /var/www/html;
    index index.html index.htm;

    # Security headers
    add_header X-Frame-Options "SAMEORIGIN" always;
    add_header X-Content-Type-Options "nosniff" always;
    add_header X-XSS-Protection "1; mode=block" always;

    location / {
        try_files \$uri \$uri/ /index.html;
    }

    # Cache static files
    location ~* \.(css|js|png|jpg|jpeg|gif|ico|svg|woff|woff2|ttf|eot)$ {
        expires 30d;
        add_header Cache-Control "public, immutable";
    }
}

# Fallback server for direct port access (returns 204)
server {
    listen 127.0.0.1:$port ssl default_server;
    server_name _;

    ssl_certificate /etc/nginx/ssl/fullchain.crt;
    ssl_certificate_key /etc/nginx/ssl/private.key;

    return 204;
}
EOF
        log_success "Nginx site configuration created (TCP port: $port)"
        
        # Show Xray configuration hint
        echo
        echo -e "${CYAN}📋 Xray Reality Configuration:${NC}"
        echo -e "${GRAY}───────────────────────────────────────${NC}"
        echo -e "${WHITE}   \"target\": \"127.0.0.1:$port\",${NC}"
        echo -e "${WHITE}   \"xver\": 1${NC}"
        echo -e "${GRAY}───────────────────────────────────────${NC}"
    fi
}

# Install function
install_command() {
    check_running_as_root
    
    # Validate force mode requirements
    if [ "$FORCE_MODE" = true ] && [ -z "$FORCE_DOMAIN" ]; then
        log_error "Force mode requires --domain parameter"
        echo -e "${GRAY}   Example: selfsteal --nginx --force --domain reality.example.com install${NC}"
        return 1
    fi
    
    clear
    select_web_server_interactive
    if [ "$WEB_SERVER" = "caddy" ] && [ -n "$SOCKET_MODE_FLAG" ]; then
        log_warning "$SOCKET_MODE_FLAG applies to Nginx only, ignored for Caddy"
    fi
    local server_display_name
    if [ "$WEB_SERVER" = "nginx" ]; then
        server_display_name="Nginx"
    else
        server_display_name="Caddy"
    fi
    
    echo -e "${WHITE}🚀 $server_display_name for Reality Selfsteal Installation${NC} - version: $SCRIPT_VERSION"
    echo -e "${GRAY}$(printf '─%.0s' $(seq 1 50))${NC}"
    echo -e "${CYAN}📦 Web Server: $server_display_name${NC}"
    echo

    # Check if already installed (any server)
    local existing_install=""
    if [ -d "/opt/caddy" ] && [ -f "/opt/caddy/docker-compose.yml" ]; then
        existing_install="caddy"
    fi
    if [ -d "/opt/nginx-selfsteal" ] && [ -f "/opt/nginx-selfsteal/docker-compose.yml" ]; then
        if [ -n "$existing_install" ]; then
            # Both are installed - this shouldn't happen, but handle it
            echo -e "${RED}❌ Error: Both Caddy and Nginx are installed!${NC}"
            echo -e "${GRAY}   Please uninstall one of them first:${NC}"
            echo -e "${GRAY}   selfsteal --caddy uninstall${NC}"
            echo -e "${GRAY}   selfsteal --nginx uninstall${NC}"
            return 1
        fi
        existing_install="nginx"
    fi
    
    if [ -n "$existing_install" ]; then
        local existing_name
        if [ "$existing_install" = "nginx" ]; then
            existing_name="Nginx"
        else
            existing_name="Caddy"
        fi
        
        # Check if trying to install the same server
        if [ "$existing_install" = "$WEB_SERVER" ]; then
            echo -e "${YELLOW}⚠️  $existing_name is already installed${NC}"
            if [ "$WEB_SERVER_EXPLICIT" != true ] && [ "$FORCE_MODE" != true ]; then
                local other_flag="--nginx"
                [ "$existing_install" = "nginx" ] && other_flag="--caddy"
                echo -e "${GRAY}   To switch web server: $APP_NAME $other_flag install${NC}"
            fi
            
            # In force mode, automatically reinstall
            if [ "$FORCE_MODE" = true ]; then
                log_info "Force mode: reinstalling $existing_name..."
                local remove_dir
                if [ "$existing_install" = "nginx" ]; then
                    remove_dir="/opt/nginx-selfsteal"
                else
                    remove_dir="/opt/caddy"
                fi
                cd "$remove_dir" 2>/dev/null && docker compose down 2>/dev/null || true
                rm -rf "$remove_dir"
                log_success "Existing installation removed"
            else
                echo
                echo -e "${WHITE}Options:${NC}"
                echo -e "   ${WHITE}1)${NC} ${GRAY}Reinstall $existing_name${NC}"
                echo -e "   ${WHITE}2)${NC} ${GRAY}Cancel${NC}"
            fi
        else
            # Trying to install different server
            echo -e "${YELLOW}⚠️  $existing_name is already installed${NC}"
            echo -e "${GRAY}   Only one web server can be installed at a time.${NC}"
            
            # In force mode, automatically replace
            if [ "$FORCE_MODE" = true ]; then
                log_info "Force mode: replacing $existing_name with $server_display_name..."
                local remove_dir
                if [ "$existing_install" = "nginx" ]; then
                    remove_dir="/opt/nginx-selfsteal"
                else
                    remove_dir="/opt/caddy"
                fi
                cd "$remove_dir" 2>/dev/null && docker compose down 2>/dev/null || true
                rm -rf "$remove_dir"
                log_success "Existing installation removed"
            else
                echo
                echo -e "${WHITE}Options:${NC}"
                echo -e "   ${WHITE}1)${NC} ${GRAY}Replace $existing_name with $server_display_name${NC}"
                echo -e "   ${WHITE}2)${NC} ${GRAY}Cancel installation${NC}"
            fi
        fi
        
        # Interactive mode - ask user
        if [ "$FORCE_MODE" != true ]; then
            echo
            read -p "Select option [1-2]: " reinstall_choice
        
        case "$reinstall_choice" in
            1)
                echo
                local remove_dir
                if [ "$existing_install" = "nginx" ]; then
                    remove_dir="/opt/nginx-selfsteal"
                else
                    remove_dir="/opt/caddy"
                fi
                
                # Check for unexpected files before removal
                local expected_files="docker-compose.yml|\.env|nginx\.conf|Caddyfile|html|logs|ssl|conf\.d"
                local unexpected_files=$(find "$remove_dir" -maxdepth 1 -type f -o -type d | grep -v "^$remove_dir$" | xargs -I{} basename {} | grep -vE "^($expected_files)$" 2>/dev/null)
                
                if [ -n "$unexpected_files" ]; then
                    echo -e "${YELLOW}⚠️  Found unexpected files/folders in $remove_dir:${NC}"
                    echo -e "${GRAY}$(echo "$unexpected_files" | head -10 | sed 's/^/   • /')${NC}"
                    local total_unexpected=$(echo "$unexpected_files" | wc -l | tr -d ' ')
                    if [ "$total_unexpected" -gt 10 ]; then
                        echo -e "${GRAY}   ... and $((total_unexpected - 10)) more${NC}"
                    fi
                    echo
                    echo -e "${WHITE}Options:${NC}"
                    echo -e "   ${WHITE}1)${NC} ${GRAY}Create backup and continue${NC}"
                    echo -e "   ${WHITE}2)${NC} ${GRAY}Delete everything without backup${NC}"
                    echo -e "   ${WHITE}3)${NC} ${GRAY}Cancel installation${NC}"
                    echo
                    read -p "Select option [1-3]: " backup_choice
                    
                    case "$backup_choice" in
                        1)
                            local backup_dir="/opt/selfsteal-backup-$(date +%Y%m%d-%H%M%S)"
                            log_info "Creating backup at $backup_dir..."
                            cp -r "$remove_dir" "$backup_dir"
                            log_success "Backup created: $backup_dir"
                            ;;
                        2)
                            log_warning "Proceeding without backup..."
                            ;;
                        *)
                            echo -e "${GRAY}Installation cancelled${NC}"
                            return 0
                            ;;
                    esac
                fi
                
                log_warning "Removing existing $existing_name installation..."
                cd "$remove_dir" 2>/dev/null && docker compose down 2>/dev/null || true
                rm -rf "$remove_dir"
                log_success "Existing installation removed"
                echo
                ;;
            *)
                echo -e "${GRAY}Installation cancelled${NC}"
                return 0
                ;;
        esac
        fi  # End of interactive mode block for existing install
    fi

    # Check system requirements
    if ! check_system_requirements; then
        return 1
    fi

    # Nginx (host network) listens on :80 for HTTP-01 and the HTTPS redirect;
    # it cannot start while something else holds the port
    if [ "$WEB_SERVER" = "nginx" ] && ! nginx_container_running && port_is_busy 80; then
        log_error "Port 80 is already in use by: $(port_holder 80)"
        echo -e "${GRAY}   Nginx listens on port 80 (certificate checks and the HTTP → HTTPS redirect)${NC}"
        echo -e "${GRAY}   and cannot start while another service holds it.${NC}"
        echo -e "${GRAY}   Stop or move that service (ss -ltnp 'sport = :80'), then run the installation again.${NC}"
        return 1
    fi

    # Collect configuration
    echo -e "${WHITE}📝 Configuration Setup${NC}"
    echo -e "${GRAY}$(printf '─%.0s' $(seq 1 30))${NC}"
    echo

    # Domain configuration
    local domain=""
    local skip_dns_check=false
    
    # Force mode - use provided domain
    if [ "$FORCE_MODE" = true ] && [ -n "$FORCE_DOMAIN" ]; then
        domain="$FORCE_DOMAIN"
        skip_dns_check=true
        log_info "Force mode: using domain $domain"
    else
        echo -e "${WHITE}🌐 Domain Configuration${NC}"
        echo -e "${GRAY}This domain should match your Xray Reality configuration (realitySettings.serverNames)${NC}"
        echo
    
        while [ -z "$domain" ]; do
            read -p "Enter your domain (e.g., reality.example.com): " domain
            if [ -z "$domain" ]; then
                log_error "Domain cannot be empty!"
                continue
            fi
            
            echo
            echo -e "${WHITE}🔍 DNS Validation Options:${NC}"
            echo -e "   ${WHITE}1)${NC} ${GRAY}Validate DNS configuration (recommended)${NC}"
            echo -e "   ${WHITE}2)${NC} ${GRAY}Skip DNS validation (for testing/development)${NC}"
            echo
            
            read -p "Select option [1-2]: " dns_choice
            
            case "$dns_choice" in
                1)
                    echo
                    if ! validate_domain_dns "$domain" "$NODE_IP"; then
                        echo
                        read -p "Try a different domain? [Y/n]: " -r try_again
                        if [[ ! $try_again =~ ^[Nn]$ ]]; then
                            domain=""
                            continue
                        else
                            return 1
                        fi
                    fi
                    ;;
                2)
                    log_warning "Skipping DNS validation..."
                    skip_dns_check=true
                    ;;
                *)
                    log_error "Invalid option!"
                    domain=""
                    continue
                    ;;
            esac
        done
    fi  # End of interactive domain input

    # Port configuration (skip for socket mode)
    local port="$DEFAULT_PORT"
    
    # Force mode - use provided port if specified
    if [ "$FORCE_MODE" = true ] && [ -n "$FORCE_PORT" ]; then
        port="$FORCE_PORT"
        log_info "Force mode: using port $port"
    fi
    
    if [ "$WEB_SERVER" = "nginx" ] && [ "$USE_SOCKET" = true ]; then
        # Socket mode - no port needed for Xray communication
        if [ "$FORCE_MODE" != true ]; then
            echo
            echo -e "${WHITE}🔌 Connection Mode: Unix Socket${NC}"
            echo -e "${GRAY}Socket path: $SOCKET_PATH${NC}"
            echo -e "${GRAY}No TCP port configuration needed for Xray communication${NC}"
        fi
    elif [ "$FORCE_MODE" != true ]; then
        echo
        echo -e "${WHITE}🔌 Port Configuration${NC}"
        echo -e "${GRAY}This port should match your Xray Reality configuration (realitySettings.dest)${NC}"
        echo
        
        read -p "Enter HTTPS port (default: $DEFAULT_PORT): " input_port
        if [ -n "$input_port" ]; then
            port="$input_port"
        fi
    fi

    # Validate port
    if ! [[ "$port" =~ ^[0-9]+$ ]] || [ "$port" -lt 1 ] || [ "$port" -gt 65535 ]; then
        log_error "Invalid port number!"
        return 1
    fi

    # Summary
    echo
    echo -e "${WHITE}📋 Installation Summary${NC}"
    echo -e "${GRAY}$(printf '─%.0s' $(seq 1 30))${NC}"
    printf "   ${WHITE}%-20s${NC} ${GRAY}%s${NC}\n" "Web Server:" "$server_display_name"
    printf "   ${WHITE}%-20s${NC} ${GRAY}%s${NC}\n" "Domain:" "$domain"
    
    if [ "$WEB_SERVER" = "nginx" ] && [ "$USE_SOCKET" = true ]; then
        printf "   ${WHITE}%-20s${NC} ${GRAY}%s${NC}\n" "Connection:" "Unix Socket"
        printf "   ${WHITE}%-20s${NC} ${GRAY}%s${NC}\n" "Socket Path:" "$SOCKET_PATH"
    else
        printf "   ${WHITE}%-20s${NC} ${GRAY}%s${NC}\n" "HTTPS Port:" "$port"
    fi
    
    printf "   ${WHITE}%-20s${NC} ${GRAY}%s${NC}\n" "Installation Path:" "$APP_DIR"
    printf "   ${WHITE}%-20s${NC} ${GRAY}%s${NC}\n" "HTML Path:" "$HTML_DIR"
    printf "   ${WHITE}%-20s${NC} ${GRAY}%s${NC}\n" "Server IP:" "$NODE_IP"
    
    if [ "$skip_dns_check" = true ]; then
        printf "   ${WHITE}%-20s${NC} ${YELLOW}%s${NC}\n" "DNS Validation:" "SKIPPED"
    else
        printf "   ${WHITE}%-20s${NC} ${GREEN}%s${NC}\n" "DNS Validation:" "PASSED"
    fi
    
    # Show manual SSL certificate info if provided
    if [ -n "$MANUAL_SSL_CERT" ] && [ -n "$MANUAL_SSL_KEY" ]; then
        printf "   ${WHITE}%-20s${NC} ${CYAN}%s${NC}\n" "SSL Certificate:" "Manual (wildcard)"
    fi
    
    echo

    # In force mode, skip confirmation
    if [ "$FORCE_MODE" != true ]; then
        read -p "Proceed with installation? [Y/n]: " -r confirm
        if [[ $confirm =~ ^[Nn]$ ]]; then
            echo -e "${GRAY}Installation cancelled${NC}"
            return 0
        fi
    else
        log_info "Force mode: proceeding with installation..."
    fi

    # Create directories
    echo
    echo -e "${WHITE}📁 Creating Directory Structure${NC}"
    echo -e "${GRAY}$(printf '─%.0s' $(seq 1 40))${NC}"
    
    create_dir_safe "$APP_DIR" || return 1
    create_dir_safe "$HTML_DIR" || return 1
    create_dir_safe "$APP_DIR/logs" || return 1
    
    log_success "Directories created"

    # Create configuration files based on selected web server
    echo
    echo -e "${WHITE}⚙️  Creating Configuration Files${NC}"
    echo -e "${GRAY}$(printf '─%.0s' $(seq 1 40))${NC}"

    if [ "$WEB_SERVER" = "nginx" ]; then
        create_nginx_config "$domain" "$port"
    else
        create_caddy_config "$domain" "$port"
    fi
    # Install random template instead of default HTML
    echo
    echo -e "${WHITE}🎨 Installing Template${NC}"
    echo -e "${GRAY}$(printf '─%.0s' $(seq 1 35))${NC}"
    
    # List of available templates
    local templates=("1" "2" "3" "4" "5" "6" "7" "8" "9" "10" "11")
    local template_names=("10gag" "Converter" "Convertit" "Downloader" "FileCloud" "Games-site" "ModManager" "SpeedTest" "YouTube" "503 Error v1" "503 Error v2")
    
    local selected_template=""
    local selected_name=""
    local installed_template=""
    
    # Check if template was specified via --template flag
    if [ -n "$FORCE_TEMPLATE" ]; then
        if [[ "$FORCE_TEMPLATE" =~ ^[1-9]$|^1[01]$ ]]; then
            selected_template="$FORCE_TEMPLATE"
            selected_name="${template_names[$((FORCE_TEMPLATE - 1))]}"
            log_info "Using specified template: $selected_name"
        else
            log_warning "Invalid template number ($FORCE_TEMPLATE), using random"
            local random_index=$((RANDOM % ${#templates[@]}))
            selected_template=${templates[$random_index]}
            selected_name=${template_names[$random_index]}
        fi
    else
        # Select random template
        local random_index=$((RANDOM % ${#templates[@]}))
        selected_template=${templates[$random_index]}
        selected_name=${template_names[$random_index]}
        echo -e "${CYAN}🎲 Selected template: ${selected_name}${NC}"
    fi
    echo
    
    if download_template "$selected_template"; then
        log_success "Template installed successfully"
        installed_template="$selected_name template"
    else
        log_warning "Failed to download template, creating fallback"
        create_default_html
        installed_template="Default template (fallback)"
    fi

    # Install management script
    install_management_script

    # Start services
    echo
    echo -e "${WHITE}🚀 Starting $server_display_name Services${NC}"
    echo -e "${GRAY}$(printf '─%.0s' $(seq 1 30))${NC}"
    
    cd "$APP_DIR"
    
    # Validate configuration based on web server type
    if [ "$WEB_SERVER" = "nginx" ]; then
        # Check SSL certificates exist
        if [ ! -f "$APP_DIR/ssl/fullchain.crt" ] || [ ! -f "$APP_DIR/ssl/private.key" ]; then
            log_error "SSL certificates not found!"
            echo -e "${YELLOW}   Missing files in: $APP_DIR/ssl/${NC}"
            echo -e "${GRAY}   Expected: fullchain.crt and private.key${NC}"
            echo
            show_acme_troubleshooting "$domain"
            echo -e "${CYAN}   After fixing the issue, run: $APP_NAME renew-ssl${NC}"
            return 1
        fi
        
        log_info "Validating Nginx configuration..."
        local nginx_validate_rc=0
        validate_nginx_config || nginx_validate_rc=$?
        if [ "$nginx_validate_rc" -eq 0 ]; then
            log_success "Nginx configuration is valid"
        elif [ "$nginx_validate_rc" -eq 2 ]; then
            log_warning "Pre-flight validation skipped (could not pull nginx:${NGINX_VERSION}); continuing — 'docker compose up' will report any real image error"
        else
            log_error "Invalid Nginx configuration"
            echo -e "${YELLOW}💡 Check configuration in: $APP_DIR/conf.d/${NC}"
            return 1
        fi
    else
        log_info "Validating Caddyfile..."
        if [ ! -f "$APP_DIR/Caddyfile" ]; then
            log_error "Caddyfile not found at $APP_DIR/Caddyfile"
            return 1
        fi

        local caddy_validate_rc=0
        validate_caddyfile || caddy_validate_rc=$?
        if [ "$caddy_validate_rc" -eq 0 ]; then
            log_success "Caddyfile is valid"
        elif [ "$caddy_validate_rc" -eq 2 ]; then
            log_warning "Pre-flight validation skipped (could not pull caddy:${CADDY_VERSION}); continuing — 'docker compose up' will report any real image error"
        else
            log_error "Invalid Caddyfile configuration"
            echo -e "${YELLOW}💡 Check syntax: $APP_NAME edit${NC}"
            return 1
        fi
    fi

    # Ensure the runtime image is available (Docker Hub rate-limit / RU-block
    # resilient) so `docker compose up` reuses a local image instead of pulling.
    ensure_runtime_image || log_warning "Could not pre-fetch image; 'docker compose up' will attempt its own pull"
    if docker compose up -d; then
        log_success "$server_display_name services started successfully"
    else
        log_error "Failed to start $server_display_name services"
        return 1
    fi

    # Certificate from standalone/TLS-ALPN: renew through the running Nginx
    # from now on and reload it after each renewal
    if [ "$WEB_SERVER" = "nginx" ] && [ -n "$ACME_ISSUED_METHOD" ]; then
        acme_finalize_nginx "$domain" false 5 || true
    fi

    # Configure remnanode/Xray socket access if needed
    if [ "$WEB_SERVER" = "nginx" ] && [ "$USE_SOCKET" = true ]; then
        configure_remnanode_socket
    fi

    # Installation complete
    echo
    echo -e "${GRAY}$(printf '─%.0s' $(seq 1 50))${NC}"
    echo -e "${WHITE}🎉 Installation Completed Successfully!${NC}"
    echo -e "${GRAY}$(printf '─%.0s' $(seq 1 50))${NC}"
    echo
    printf "   ${WHITE}%-20s${NC} ${GRAY}%s${NC}\n" "Web Server:" "$server_display_name"
    printf "   ${WHITE}%-20s${NC} ${GRAY}%s${NC}\n" "Domain:" "$domain"
    
    # Show connection mode info for Nginx
    if [ "$WEB_SERVER" = "nginx" ]; then
        if [ "$USE_SOCKET" = true ]; then
            printf "   ${WHITE}%-20s${NC} ${GRAY}%s${NC}\n" "Connection Mode:" "Unix Socket"
            printf "   ${WHITE}%-20s${NC} ${GRAY}%s${NC}\n" "Socket Path:" "$SOCKET_PATH"
        else
            printf "   ${WHITE}%-20s${NC} ${GRAY}%s${NC}\n" "Connection Mode:" "TCP Port"
            printf "   ${WHITE}%-20s${NC} ${GRAY}%s${NC}\n" "HTTPS Port:" "$port"
        fi
    else
        printf "   ${WHITE}%-20s${NC} ${GRAY}%s${NC}\n" "HTTPS Port:" "$port"
    fi
    
    printf "   ${WHITE}%-20s${NC} ${GRAY}%s${NC}\n" "Installation Path:" "$APP_DIR"
    printf "   ${WHITE}%-20s${NC} ${GRAY}%s${NC}\n" "HTML Content:" "$HTML_DIR"
    printf "   ${WHITE}%-20s${NC} ${GRAY}%s${NC}\n" "Installed Template:" "$installed_template"
    printf "   ${WHITE}%-20s${NC} ${GRAY}%s${NC}\n" "Management Command:" "$APP_NAME"
    echo
    echo -e "${WHITE}📋 Next Steps:${NC}"
    echo -e "${GRAY}   • Configure your Xray Reality with:${NC}"
    echo -e "${GRAY}     - serverNames: [\"$domain\"]${NC}"
    if [ "$WEB_SERVER" = "nginx" ]; then
        if [ "$USE_SOCKET" = true ]; then
            echo -e "${CYAN}     - target: \"$SOCKET_PATH\"${NC}"
        else
            echo -e "${CYAN}     - target: \"127.0.0.1:$port\"${NC}"
        fi
        echo -e "${CYAN}     - xver: 1${NC}"
    else
        # Caddy doesn't support proxy_protocol
        echo -e "${CYAN}     - target: \"127.0.0.1:$port\"${NC}"
        echo -e "${CYAN}     - xver: 0${NC}"
    fi
    echo -e "${GRAY}   • Change template: $APP_NAME template${NC}"
    echo -e "${GRAY}   • Customize HTML content in: $HTML_DIR${NC}"
    echo -e "${GRAY}   • Check status: $APP_NAME status${NC}"
    echo -e "${GRAY}   • View logs: $APP_NAME logs${NC}"
    echo -e "${GRAY}$(printf '─%.0s' $(seq 1 50))${NC}"
}

# Validate Nginx configuration
validate_nginx_config() {
    log_info "Validating Nginx configuration..."

    # Make the image available locally (mirror fallback) before validating.
    ensure_image "nginx:${NGINX_VERSION}" || true

    local out
    if out=$(docker run --rm \
        -v "$APP_DIR/nginx.conf:/etc/nginx/nginx.conf:ro" \
        -v "$APP_DIR/conf.d:/etc/nginx/conf.d:ro" \
        -v "$APP_DIR/ssl:/etc/nginx/ssl:ro" \
        nginx:${NGINX_VERSION} \
        nginx -t 2>&1); then
        return 0
    fi

    # A failed `docker run` due to a pull/registry problem is NOT a config error.
    if echo "$out" | grep -qiE 'pull rate limit|unauthenticated pull|toomanyrequests|error from registry|manifest unknown|manifest for .* not found|not found: manifest|no such host|connection refused|i/o timeout|timeout exceeded|cannot connect to the docker daemon|denied'; then
        echo -e "${YELLOW}⚠️  Could not validate: Docker failed to pull image nginx:${NGINX_VERSION}${NC}"
        echo -e "${GRAY}   This is NOT an nginx config error (Docker Hub rate limit / block).${NC}"
        return 2
    fi

    echo "$out" | tail -20
    return 1
}

validate_caddyfile() {
    echo -e "${BLUE}🔍 Validating Caddyfile...${NC}"

    # Make the image available locally (with mirror fallback) so the validation
    # `docker run` below reuses it instead of pulling from Docker Hub.
    ensure_image "caddy:${CADDY_VERSION}" || true

    # Загружаем переменные из .env файла для валидации
    if [ -f "$APP_DIR/.env" ]; then
        export $(grep -v '^#' "$APP_DIR/.env" | xargs)
    fi
    
    # Проверяем, что обязательные переменные установлены
    if [ -z "$SELF_STEAL_DOMAIN" ] || [ -z "$SELF_STEAL_PORT" ]; then
        echo -e "${YELLOW}⚠️ Environment variables not set, using defaults for validation${NC}"
        export SELF_STEAL_DOMAIN="example.com"
        export SELF_STEAL_PORT="9443"
    fi
    
    # Валидация с теми же volume что и в рабочем контейнере
    local ssl_volume=""
    if [ -d "$APP_DIR/ssl" ] && [ -f "$APP_DIR/ssl/fullchain.crt" ]; then
        ssl_volume="-v $APP_DIR/ssl:/etc/caddy/ssl:ro"
    fi

    # Use the SAME image as the runtime container (docker-compose), not a
    # separate "-alpine" tag — otherwise we pull a second image just to validate,
    # doubling Docker Hub pulls and making rate-limit failures more likely.
    local validate_output
    if validate_output=$(docker run --rm \
        -v "$APP_DIR/Caddyfile:/etc/caddy/Caddyfile:ro" \
        -v "/etc/letsencrypt:/etc/letsencrypt:ro" \
        -v "$APP_DIR/html:/var/www/html:ro" \
        $ssl_volume \
        -e "SELF_STEAL_DOMAIN=$SELF_STEAL_DOMAIN" \
        -e "SELF_STEAL_PORT=$SELF_STEAL_PORT" \
        caddy:${CADDY_VERSION} \
        caddy validate --config /etc/caddy/Caddyfile 2>&1); then
        echo -e "${GREEN}✅ Caddyfile is valid${NC}"
        return 0
    fi

    # A failed `docker run` (Docker Hub rate limit, no network, missing image,
    # daemon down) is NOT a Caddyfile error — don't mislabel it as invalid config.
    if echo "$validate_output" | grep -qiE 'pull rate limit|unauthenticated pull|toomanyrequests|error from registry|manifest unknown|manifest for .* not found|not found: manifest|no such host|connection refused|i/o timeout|timeout exceeded|cannot connect to the docker daemon|denied'; then
        echo -e "${YELLOW}⚠️  Could not validate: Docker failed to pull image caddy:${CADDY_VERSION}${NC}"
        echo -e "${GRAY}   This is NOT a Caddyfile syntax error.${NC}"
        echo -e "${GRAY}   Most likely a Docker Hub pull rate limit. Options:${NC}"
        echo -e "${GRAY}     • docker login                # raises the pull limit${NC}"
        echo -e "${GRAY}     • docker pull caddy:${CADDY_VERSION}   # warm the cache / retry${NC}"
        echo -e "${GRAY}     • or wait for the limit to reset (~6h)${NC}"
        return 2
    fi

    echo -e "${RED}❌ Invalid Caddyfile configuration${NC}"
    echo "$validate_output" | tail -20
    echo -e "${YELLOW}💡 Check syntax: $APP_NAME edit${NC}"
    return 1
}

show_current_template_info() {
    echo -e "${WHITE}📄 Current Template Information${NC}"
    echo -e "${GRAY}$(printf '─%.0s' $(seq 1 35))${NC}"
    echo
    
    if [ ! -d "$HTML_DIR" ] || [ ! "$(ls -A "$HTML_DIR" 2>/dev/null)" ]; then
        echo -e "${GRAY}   No template installed${NC}"
        return
    fi
    
    # Проверить наличие основных файлов
    if [ -f "$HTML_DIR/index.html" ]; then
        local title=$(grep -o '<title>[^<]*</title>' "$HTML_DIR/index.html" 2>/dev/null | sed 's/<title>\|<\/title>//g' | head -1)
        local meta_comment=$(grep -o '<!-- [a-f0-9]\{16\} -->' "$HTML_DIR/index.html" 2>/dev/null | head -1)
        local file_count=$(find "$HTML_DIR" -type f | wc -l)
        local total_size=$(du -sh "$HTML_DIR" 2>/dev/null | cut -f1)
        
        echo -e "${WHITE}   Title:${NC} ${GRAY}${title:-"Unknown"}${NC}"
        echo -e "${WHITE}   Files:${NC} ${GRAY}$file_count${NC}"
        echo -e "${WHITE}   Size:${NC} ${GRAY}$total_size${NC}"
        echo -e "${WHITE}   Path:${NC} ${GRAY}$HTML_DIR${NC}"
        
        if [ -n "$meta_comment" ]; then
            echo -e "${WHITE}   ID:${NC} ${GRAY}$meta_comment${NC}"
        fi
        
        # Показать последнее изменение
        local last_modified=$(stat -c %y "$HTML_DIR/index.html" 2>/dev/null | cut -d' ' -f1)
        if [ -n "$last_modified" ]; then
            echo -e "${WHITE}   Modified:${NC} ${GRAY}$last_modified${NC}"
        fi
    else
        echo -e "${GRAY}   Custom or unknown template${NC}"
        echo -e "${WHITE}   Path:${NC} ${GRAY}$HTML_DIR${NC}"
    fi
    echo
}

# ============================================
# Template Mutation (anti-fingerprint)
# ============================================
# Makes every install byte-unique and slightly different in appearance so the
# served decoy does NOT match the public sni-templates repo by hash/title/
# structure, and strips known provenance leaks. Safe for the minified
# React/Vite SPA shells most templates ship as: it never renames CSS classes
# or reorders DOM (that would break the bundles) — uniqueness comes from
# title/brand/meta/manifest changes, a per-install CSS hue rotation, byte
# noise, cache-busters and a freshly generated favicon.
randomize_template() {
    local dir="$1"
    [ -d "$dir" ] || return 0

    # --- helpers ---------------------------------------------------------
    _rt_hex() {  # _rt_hex N -> N random bytes as lowercase hex
        local n="${1:-4}"
        if command -v openssl >/dev/null 2>&1; then
            openssl rand -hex "$n" 2>/dev/null && return 0
        fi
        head -c "$n" /dev/urandom 2>/dev/null | od -An -tx1 2>/dev/null | tr -d ' \n' && return 0
        echo "$RANDOM$RANDOM$RANDOM"
    }
    _rt_pick() { local a=("$@"); echo "${a[RANDOM % ${#a[@]}]}"; }

    log_info "Mutating template for per-install uniqueness (anti-fingerprint)..."

    # --- 1. strip provenance / non-asset leaks --------------------------
    # README.md ships the SmallPoppa source URLs + wget instructions; .map
    # files leak original sources; markdown/license are never served content.
    find "$dir" -type f \( -iname '*.md' -o -iname '*.markdown' \
        -o -iname 'LICENSE' -o -iname 'LICENSE.*' -o -iname '*.map' \
        -o -iname '.gitignore' -o -iname '.gitattributes' \) -delete 2>/dev/null || true

    # --- 2. per-install identity ----------------------------------------
    local adjs=(Swift Bright Lumen Nimbus Vivid Prime Atlas Pulse Nova Quartz Onyx Vertex Cobalt Ember Drift Solace Zephyr Apex Halcyon Meridian Aero Cedar Indigo Mistral)
    local nouns=(Cloud Vault Hub Forge Works Studio Labs Stream Desk Space Grid Port Wave Loop Stack Nest Spark Core Pixel Harbor Bay Field Crest Point)
    local brand; brand="$(_rt_pick "${adjs[@]}") $(_rt_pick "${nouns[@]}")"
    local short="${brand%% *}"
    local tails=("$brand" "$brand — $(_rt_pick Home Dashboard Portal Online Service Cloud Center Access)" "$short · $(_rt_pick Files Media Tools Hub Suite)")
    local new_title; new_title="$(_rt_pick "${tails[@]}")"
    local descs=("Fast, simple and secure." "Your files, anywhere you go." "Built for speed and privacy." "Reliable service, every day." "Modern tools that just work." "Simple. Fast. Yours.")
    local new_desc; new_desc="$(_rt_pick "${descs[@]}")"

    # per-install color rotation: shift UI hue, counter-rotate media so photos
    # stay correct. One injected <style> recolors any template, SPA or static.
    local deg=$(( (RANDOM % 300) + 30 ))   # 30..329 degrees
    local sat=$(( (RANDOM % 30) + 90 ))    # 90..119 percent
    local cssv; cssv="$(_rt_hex 3)"

    # --- 3. mutate HTML files -------------------------------------------
    local f
    while IFS= read -r -d '' f; do
        sed -i "s#<title>[^<]*</title>#<title>${new_title}</title>#" "$f" 2>/dev/null || true
        sed -i "s#MyWebSite#${brand}#g; s#MySite#${short}#g" "$f" 2>/dev/null || true
        sed -i "s#\(name=[\"']description[\"'][^>]*content=\)[\"'][^\"']*[\"']#\1\"${new_desc}\"#Ig" "$f" 2>/dev/null || true
        # drop external Google Fonts (off-box fetch + breaks if blocked in RU); system fonts take over
        sed -i "/fonts\.googleapis\.com/d; /fonts\.gstatic\.com/d" "$f" 2>/dev/null || true
        # neutralize phone-home IP beacon -> same-origin 404 -> existing fallback text
        sed -i "s#https\?://api\.ipify\.org[^\"')]*#/_s/ip#g" "$f" 2>/dev/null || true
        # fix the broken default Vite favicon reference
        sed -i "s#/vite\.svg#/favicon.svg#g" "$f" 2>/dev/null || true
        # cache-buster on local css/js refs (changes hash + request pattern)
        sed -i -E "s#((href|src)=\"[^\"]*\.(css|js))(\?[^\"]*)?\"#\1?v=${cssv}\"#g" "$f" 2>/dev/null || true
        # per-install color shift + byte noise, injected into <head>
        sed -i "s#</head>#<style>html{filter:hue-rotate(${deg}deg) saturate(${sat}%)}img,picture,video,svg,canvas{filter:hue-rotate(-${deg}deg)}</style><!-- $(_rt_hex 6) --></head>#I" "$f" 2>/dev/null || true
    done < <(find "$dir" -type f -iname '*.html' -print0 2>/dev/null)

    # --- 4. mutate css/js: kill phone-home beacons + byte noise ---------
    # The api.ipify.org beacon lives inside the minified JS bundle, not the
    # HTML, so it must be neutralized here. Replaced with a same-origin path:
    # the SPA fallback returns index.html, JSON parse fails, and the template's
    # own .catch() shows its "IP unknown" text — no off-box request is made.
    while IFS= read -r -d '' f; do
        sed -i "s#https\?://api\.ipify\.org[^\"')]*#/_s/ip#g" "$f" 2>/dev/null || true
        printf '\n/* %s */\n' "$(_rt_hex 6)" >> "$f" 2>/dev/null || true
    done < <(find "$dir" -type f \( -iname '*.css' -o -iname '*.js' \) -print0 2>/dev/null)

    # --- 5. clean random favicon (also removes svgjs.dev generator marker) -
    local hue=$(( RANDOM % 360 ))
    cat > "$dir/favicon.svg" <<SVG 2>/dev/null || true
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64"><rect width="64" height="64" rx="14" fill="hsl(${hue},68%,50%)"/><circle cx="32" cy="32" r="13" fill="hsl($(( (hue + 45) % 360 )),72%,90%)"/></svg>
SVG

    # --- 6. fix placeholder manifest brand ------------------------------
    while IFS= read -r -d '' f; do
        sed -i "s#MyWebSite#${brand}#g; s#MySite#${short}#g" "$f" 2>/dev/null || true
    done < <(find "$dir" -type f \( -iname '*.webmanifest' -o -iname 'manifest.json' \) -print0 2>/dev/null)

    log_success "Template mutated — brand: ${brand}, hue +${deg}° (unique per install)"
    return 0
}

download_template() {
    local template_type="$1"
    local template_folder=""
    local template_name=""
    
    # Получаем данные из регистра
    if [[ -n "${TEMPLATE_FOLDERS[$template_type]:-}" ]]; then
        template_folder="${TEMPLATE_FOLDERS[$template_type]}"
        template_name="${TEMPLATE_NAMES[$template_type]}"
    else
        log_error "Unknown template type: $template_type"
        return 1
    fi
    
    echo -e "${WHITE}🎨 Downloading Template: $template_name${NC}"
    echo -e "${GRAY}$(printf '─%.0s' $(seq 1 50))${NC}"
    echo
    
    # Создаем директорию
    create_dir_safe "$HTML_DIR" || return 1
    rm -rf "${HTML_DIR:?}"/* 2>/dev/null || true
    cd "$HTML_DIR" || return 1
    
    # Пробуем разные методы загрузки
    if download_via_git "$template_folder"; then
        [ "${RANDOMIZE_TEMPLATE:-true}" = true ] && randomize_template "$HTML_DIR"
        setup_file_permissions
        return 0
    fi
    
    if download_via_api "$template_folder"; then
        [ "${RANDOMIZE_TEMPLATE:-true}" = true ] && randomize_template "$HTML_DIR"
        setup_file_permissions
        return 0
    fi
    
    if download_via_curl_fallback "$template_folder"; then
        [ "${RANDOMIZE_TEMPLATE:-true}" = true ] && randomize_template "$HTML_DIR"
        setup_file_permissions
        return 0
    fi
    
    log_error "Failed to download any files"
    log_warning "Creating fallback template..."
    create_fallback_html "$template_name"
    return 1
}

# Download via git sparse-checkout
download_via_git() {
    local template_folder="$1"
    
    if ! command -v git >/dev/null 2>&1; then
        return 1
    fi
    
    echo -e "${WHITE}📦 Using Git for download...${NC}"
    
    local temp_dir="/tmp/selfsteal-template-$$"
    create_dir_safe "$temp_dir" || return 1
    
    if ! git clone --filter=blob:none --sparse "https://github.com/DigneZzZ/remnawave-scripts.git" "$temp_dir" 2>/dev/null; then
        rm -rf "$temp_dir"
        return 1
    fi
    
    cd "$temp_dir" || { rm -rf "$temp_dir"; return 1; }
    git sparse-checkout set "sni-templates/$template_folder" 2>/dev/null
    
    local source_path="$temp_dir/sni-templates/$template_folder"
    if [ -d "$source_path" ] && cp -r "$source_path"/* "$HTML_DIR/" 2>/dev/null; then
        local files_copied
        files_copied=$(find "$HTML_DIR" -type f | wc -l)
        log_success "Template files copied: $files_copied files"
        rm -rf "$temp_dir"
        show_download_summary "$files_copied" "${TEMPLATE_NAMES[$1]:-Template}"
        return 0
    fi
    
    rm -rf "$temp_dir"
    return 1
}

# Download via GitHub API
download_via_api() {
    local template_folder="$1"
    
    if ! command -v wget >/dev/null 2>&1; then
        return 1
    fi
    
    echo -e "${WHITE}📦 Using wget for recursive download...${NC}"
    
    local api_url="https://api.github.com/repos/DigneZzZ/remnawave-scripts/git/trees/main?recursive=1"
    local tree_data
    tree_data=$(curl -s "$api_url" 2>/dev/null)
    
    if [ -z "$tree_data" ] || ! echo "$tree_data" | grep -q '"path"'; then
        return 1
    fi
    
    log_success "Repository structure retrieved"
    echo -e "${WHITE}📥 Downloading files...${NC}"
    
    local template_files
    template_files=$(echo "$tree_data" | grep -o '"path":[^,]*' | sed 's/"path":"//' | sed 's/"//' | grep "^sni-templates/$template_folder/")
    
    local files_downloaded=0
    
    if [ -n "$template_files" ]; then
        while IFS= read -r file_path; do
            [ -z "$file_path" ] && continue
            
            local relative_path="${file_path#sni-templates/$template_folder/}"
            local file_url="https://raw.githubusercontent.com/DigneZzZ/remnawave-scripts/main/$file_path"
            
            local file_dir
            file_dir=$(dirname "$relative_path")
            [ "$file_dir" != "." ] && create_dir_safe "$file_dir"
            
            if wget -q "$file_url" -O "$relative_path" 2>/dev/null; then
                echo -e "${GREEN}   ✅ $relative_path${NC}"
                ((files_downloaded++))
            fi
        done <<< "$template_files"
        
        if [ $files_downloaded -gt 0 ]; then
            show_download_summary "$files_downloaded" "${TEMPLATE_NAMES[$1]:-Template}"
            return 0
        fi
    fi
    
    return 1
}

# Fallback download via curl
download_via_curl_fallback() {
    local template_folder="$1"
    
    echo -e "${WHITE}📦 Using curl fallback method...${NC}"
    
    local base_url="https://raw.githubusercontent.com/DigneZzZ/remnawave-scripts/main/sni-templates/$template_folder"
    local common_files=("index.html" "favicon.ico" "favicon.svg" "site.webmanifest" "apple-touch-icon.png" "favicon-96x96.png")
    local asset_files=("assets/style.css" "assets/script.js" "assets/main.js")
    
    local files_downloaded=0
    
    echo -e "${WHITE}📥 Downloading common files...${NC}"
    
    for file in "${common_files[@]}"; do
        local url="$base_url/$file"
        if curl -fsSL "$url" -o "$file" 2>/dev/null; then
            echo -e "${GREEN}   ✅ $file${NC}"
            ((files_downloaded++))
        fi
    done
    
    create_dir_safe "assets"
    echo -e "${WHITE}📁 Downloading assets...${NC}"
    
    for file in "${asset_files[@]}"; do
        local url="$base_url/$file"
        local filename
        filename=$(basename "$file")
        if curl -fsSL "$url" -o "assets/$filename" 2>/dev/null; then
            echo -e "${GREEN}   ✅ assets/$filename${NC}"
            ((files_downloaded++))
        fi
    done
    
    if [ $files_downloaded -gt 0 ]; then
        show_download_summary "$files_downloaded" "${TEMPLATE_NAMES[$1]:-Template}"
        return 0
    fi
    
    return 1
}

# Функция для установки правильных прав доступа
setup_file_permissions() {
    echo -e "${WHITE}🔒 Setting up file permissions...${NC}"
    
    # Устанавливаем права на файлы
    chmod -R 644 "$HTML_DIR"/* 2>/dev/null || true
    
    # Устанавливаем права на директории
    find "$HTML_DIR" -type d -exec chmod 755 {} \; 2>/dev/null || true
    
    # Устанавливаем владельца (если возможно)
    chown -R www-data:www-data "$HTML_DIR" 2>/dev/null || true
    
    echo -e "${GREEN}✅ File permissions configured${NC}"
}

# Функция для показа итогов скачивания
show_download_summary() {
    local files_count="$1"
    local template_name="$2"
    
    echo
    echo -e "${WHITE}📊 Download Summary:${NC}"
    echo -e "${GRAY}$(printf '─%.0s' $(seq 1 25))${NC}"
    printf "   ${WHITE}%-20s${NC} ${GREEN}%d${NC}\n" "Files downloaded:" "$files_count"
    printf "   ${WHITE}%-20s${NC} ${GRAY}%s${NC}\n" "Template:" "$template_name"
    printf "   ${WHITE}%-20s${NC} ${GRAY}%s${NC}\n" "Location:" "$HTML_DIR"
    
    # Показать размер
    local total_size=$(du -sh "$HTML_DIR" 2>/dev/null | cut -f1 || echo "Unknown")
    printf "   ${WHITE}%-20s${NC} ${GRAY}%s${NC}\n" "Total size:" "$total_size"
    
    echo
    echo -e "${GREEN}✅ Template downloaded successfully${NC}"
}

# Fallback функция для создания базового HTML если скачивание не удалось
create_fallback_html() {
    local template_name="$1"
    
    cat > "index.html" << EOF
<!DOCTYPE html>
<html lang="en">
<head>
    <meta charset="UTF-8">
    <meta name="viewport" content="width=device-width, initial-scale=1.0">
    <title>$template_name</title>
    <style>
        * {
            margin: 0;
            padding: 0;
            box-sizing: border-box;
        }
        body {
            font-family: -apple-system, BlinkMacSystemFont, 'Segoe UI', Roboto, sans-serif;
            background: linear-gradient(135deg, #667eea 0%, #764ba2 100%);
            min-height: 100vh;
            display: flex;
            align-items: center;
            justify-content: center;
            color: white;
        }
        .container {
            text-align: center;
            max-width: 600px;
            padding: 2rem;
        }
        h1 {
            font-size: 3rem;
            margin-bottom: 1rem;
            text-shadow: 2px 2px 4px rgba(0,0,0,0.3);
        }
        p {
            font-size: 1.2rem;
            opacity: 0.9;
            margin-bottom: 2rem;
        }
        .status {
            background: rgba(255,255,255,0.1);
            padding: 1rem 2rem;
            border-radius: 10px;
            backdrop-filter: blur(10px);
        }
    </style>
</head>
<body>
    <div class="container">
        <h1>🚀 Service Ready</h1>
        <p>$template_name template is now active</p>
        <div class="status">
            <p>✅ System Online</p>
        </div>
    </div>
</body>
</html>
EOF
}

# Create default HTML content for initial installation
create_default_html() {
    echo -e "${WHITE}🌐 Creating Default Website${NC}"
    
    cat > "$HTML_DIR/index.html" << 'EOF'
<!DOCTYPE html>
<html lang="en">
<head>
    <meta charset="UTF-8">
    <meta name="viewport" content="width=device-width, initial-scale=1.0">
    <title>Welcome</title>
    <style>
        body {
            font-family: -apple-system, BlinkMacSystemFont, 'Segoe UI', Roboto, sans-serif;
            margin: 0;
            padding: 40px;
            background: linear-gradient(135deg, #667eea 0%, #764ba2 100%);
            min-height: 100vh;
            display: flex;
            align-items: center;
            justify-content: center;
        }
        .container {
            background: white;
            padding: 40px;
            border-radius: 10px;
            box-shadow: 0 10px 30px rgba(0,0,0,0.3);
            text-align: center;
            max-width: 500px;
        }
        h1 {
            color: #333;
            margin-bottom: 20px;
        }
        p {
            color: #666;
            line-height: 1.6;
            margin-bottom: 15px;
        }
        .status {
            display: inline-block;
            background: #4CAF50;
            color: white;
            padding: 5px 15px;
            border-radius: 20px;
            font-size: 14px;
            margin-top: 20px;
        }
        .info {
            background: #f8f9fa;
            padding: 20px;
            border-radius: 8px;
            margin-top: 20px;
            border-left: 4px solid #667eea;
        }
        .info h3 {
            color: #333;
            margin-bottom: 10px;
        }
        .command {
            background: #2d3748;
            color: #e2e8f0;
            padding: 10px;
            border-radius: 4px;
            font-family: monospace;
            margin: 10px 0;
        }
    </style>
</head>
<body>
    <div class="container">
        <h1>🌐 Caddy</h1>
        <p>Caddy server is running correctly and ready to serve your content.</p>
        <div class="status">✅ Service Active</div>
        <div class="info">
            <h3>🎨 Ready for Templates</h3>
            <p>Use the template manager to install website templates:</p>
            <div class="command"> template</div>
            
        </div>
    </div>
</body>
</html>
EOF

    # Create 404 page
    cat > "$HTML_DIR/404.html" << 'EOF'
<!DOCTYPE html>
<html lang="en">
<head>
    <meta charset="UTF-8">
    <meta name="viewport" content="width=device-width, initial-scale=1.0">
    <title>404 - Page Not Found</title>
    <style>
        body {
            font-family: -apple-system, BlinkMacSystemFont, 'Segoe UI', Roboto, sans-serif;
            margin: 0;
            padding: 40px;
            background: #f5f5f5;
            min-height: 100vh;
            display: flex;
            align-items: center;
            justify-content: center;
        }
        .container {
            background: white;
            padding: 40px;
            border-radius: 10px;
            box-shadow: 0 5px 15px rgba(0,0,0,0.1);
            text-align: center;
            max-width: 500px;
        }
        h1 {
            color: #e74c3c;
            font-size: 4rem;
            margin-bottom: 20px;
        }
        h2 {
            color: #333;
            margin-bottom: 15px;
        }
        p {
            color: #666;
            line-height: 1.6;
        }
    </style>
</head>
<body>
    <div class="container">
        <h1>404</h1>        <h2>Page Not Found</h2>
        <p>The page you are looking for does not exist.</p>
    </div>
</body>
</html>
EOF
    echo -e "${GREEN}✅ Default HTML content created${NC}"
}

# Function to show template options (dynamically generated from registry)
show_template_options() {
    echo -e "${WHITE}🎨 Website Template Options${NC}"
    echo -e "${GRAY}$(printf '─%.0s' $(seq 1 35))${NC}"
    echo
    echo -e "${WHITE}Select template type:${NC}"
    
    # Dynamically list templates from registry
    for i in $(seq 1 11); do
        local name="${TEMPLATE_NAMES[$i]:-}"
        if [ -n "$name" ]; then
            printf "   ${WHITE}%-3s${NC} ${CYAN}%s${NC}\n" "$i)" "$name"
        fi
    done
    
    echo
    echo -e "   ${WHITE}v)${NC} ${GRAY}📄 View Current Template${NC}"
    echo -e "   ${WHITE}k)${NC} ${GRAY}📝 Keep Current Template${NC}"
    echo -e "   ${WHITE}r)${NC} ${GRAY}🎲 Random Template${NC}"
    echo
    echo -e "   ${GRAY}0)${NC} ${GRAY}⬅️  Cancel${NC}"
    echo
}

# Apply template with optional restart
apply_template_and_restart() {
    local template_id="$1"
    local template_name="${TEMPLATE_NAMES[$template_id]:-Template}"
    
    echo
    if download_template "$template_id"; then
        log_success "$template_name downloaded successfully!"
        echo
        maybe_restart_webserver
    else
        log_error "Failed to download template: $template_name"
    fi
    read -p "Press Enter to continue..."
}

# Check if web server is running and offer restart
maybe_restart_webserver() {
    local running_services
    running_services=$(cd "$APP_DIR" && docker compose ps -q 2>/dev/null | wc -l || echo "0")
    
    local server_name
    if [ "$WEB_SERVER" = "nginx" ]; then
        server_name="Nginx"
    else
        server_name="Caddy"
    fi
    
    if [ "$running_services" -gt 0 ]; then
        read -p "Restart $server_name to apply changes? [Y/n]: " -r restart_server
        if [[ ! $restart_server =~ ^[Nn]$ ]]; then
            echo -e "${YELLOW}🔄 Restarting $server_name...${NC}"
            cd "$APP_DIR" && docker compose restart
            log_success "$server_name restarted"
        fi
    fi
}

# Template management command
template_command() {
    check_running_as_root
    
    if ! docker --version >/dev/null 2>&1; then
        log_error "Docker is not available"
        return 1
    fi

    if [ ! -d "$APP_DIR" ]; then
        log_error "Web server is not installed. Run '$APP_NAME install' first."
        return 1
    fi

    local server_name
    if [ "$WEB_SERVER" = "nginx" ]; then
        server_name="Nginx"
    else
        server_name="Caddy"
    fi

    local running_services
    running_services=$(cd "$APP_DIR" && docker compose ps -q 2>/dev/null | wc -l || echo "0")
    
    if [ "$running_services" -gt 0 ]; then
        log_warning "$server_name is currently running"
        echo -e "${GRAY}   Template changes will be applied immediately${NC}"
        echo
        read -p "Continue with template download? [Y/n]: " -r continue_template
        if [[ $continue_template =~ ^[Nn]$ ]]; then
            return 0
        fi
    fi
    
    while true; do
        clear
        show_template_options
        
        read -p "Select template option [0-11, v, k, r]: " choice
        
        case "$choice" in
            [1-9]|10|11)
                # Check if template exists in registry
                if [[ -n "${TEMPLATE_NAMES[$choice]:-}" ]]; then
                    apply_template_and_restart "$choice"
                else
                    log_error "Invalid template number!"
                    sleep 1
                fi
                ;;
            v|V)
                echo
                show_current_template_info
                read -p "Press Enter to continue..."
                ;;
            k|K)
                echo -e "${GRAY}Current template preserved${NC}"
                read -p "Press Enter to continue..."
                ;;
            r|R)
                # Random template
                local random_id=$((RANDOM % 11 + 1))
                echo -e "${CYAN}🎲 Randomly selected: ${TEMPLATE_NAMES[$random_id]}${NC}"
                apply_template_and_restart "$random_id"
                ;;
            0)
                return 0
                ;;
            *)
                log_error "Invalid option!"
                sleep 1
                ;;
        esac
    done
}




install_management_script() {
    log_info "Installing Management Script"
    
    local script_path=""
    local target_path="/usr/local/bin/$APP_NAME"
    
    # Проверим, не является ли источник тем же файлом, что и целевой
    if [ -f "$0" ] && [ "$0" != "bash" ] && [ "$0" != "@" ]; then
        local source_real_path
        local target_real_path
        source_real_path=$(realpath "$0" 2>/dev/null || readlink -f "$0" 2>/dev/null || echo "$0")
        target_real_path=$(realpath "$target_path" 2>/dev/null || readlink -f "$target_path" 2>/dev/null || echo "$target_path")
        
        if [ "$source_real_path" = "$target_real_path" ]; then
            log_success "Management script already installed: $target_path"
            return 0
        fi
        
        script_path="$0"
    else
        local temp_script="/tmp/selfsteal-install.sh"
        if curl -fsSL "$UPDATE_URL" -o "$temp_script" 2>/dev/null; then
            script_path="$temp_script"
            echo -e "${GRAY}📥 Downloaded script from remote source${NC}"
        else
            log_warning "Could not install management script automatically"
            echo -e "${GRAY}   You can download it manually from: $UPDATE_URL${NC}"
            return 1
        fi
    fi
    
    if [ -f "$script_path" ]; then
        if cp "$script_path" "$target_path" 2>/dev/null; then
            chmod +x "$target_path"
            log_success "Management script installed: $target_path"
        else
            log_warning "Management script installation skipped (already exists)"
        fi
        
        if [ "$script_path" = "/tmp/selfsteal-install.sh" ]; then
            rm -f "$script_path"
        fi
    else
        log_error "Failed to install management script"
        return 1
    fi
}
# Service management functions
up_command() {
    check_running_as_root
    
    if [ ! -f "$APP_DIR/docker-compose.yml" ]; then
        log_error "Web server is not installed. Run '$APP_NAME install' first."
        return 1
    fi
    
    local server_name
    if [ "$WEB_SERVER" = "nginx" ]; then
        server_name="Nginx"
    else
        server_name="Caddy"
    fi
    
    log_info "Starting $server_name Services"
    cd "$APP_DIR" || return 1

    ensure_runtime_image || log_warning "Could not pre-fetch image; 'docker compose up' will attempt its own pull"
    if docker compose up -d; then
        log_success "$server_name services started successfully"
    else
        log_error "Failed to start $server_name services"
        return 1
    fi
}

down_command() {
    check_running_as_root
    
    if [ ! -f "$APP_DIR/docker-compose.yml" ]; then
        log_warning "Web server is not installed"
        return 0
    fi
    
    local server_name
    if [ "$WEB_SERVER" = "nginx" ]; then
        server_name="Nginx"
    else
        server_name="Caddy"
    fi
    
    log_info "Stopping $server_name Services"
    cd "$APP_DIR" || return 1
    
    if docker compose down; then
        log_success "$server_name services stopped successfully"
    else
        log_error "Failed to stop $server_name services"
        return 1
    fi
}

restart_command() {
    check_running_as_root
    
    local server_name
    if [ "$WEB_SERVER" = "nginx" ]; then
        server_name="Nginx"
        read -p "Validate Nginx config before restart? [Y/n]: " -r validate_choice
        if [[ ! $validate_choice =~ ^[Nn]$ ]]; then
            local nginx_validate_rc=0
            validate_nginx_config || nginx_validate_rc=$?
            if [ "$nginx_validate_rc" -eq 1 ]; then
                return 1
            elif [ "$nginx_validate_rc" -eq 2 ]; then
                log_warning "Validation skipped (could not pull nginx:${NGINX_VERSION}); restarting anyway"
            fi
        fi
    else
        server_name="Caddy"
        read -p "Validate Caddyfile before restart? [Y/n]: " -r validate_choice
        if [[ ! $validate_choice =~ ^[Nn]$ ]]; then
            local caddy_validate_rc=0
            validate_caddyfile || caddy_validate_rc=$?
            if [ "$caddy_validate_rc" -eq 1 ]; then
                return 1
            elif [ "$caddy_validate_rc" -eq 2 ]; then
                log_warning "Validation skipped (could not pull caddy:${CADDY_VERSION}); restarting anyway"
            fi
        fi
    fi

    log_info "Restarting $server_name Services"
    down_command
    sleep 2
    up_command
}

status_command() {
    if [ ! -d "$APP_DIR" ]; then
        log_error "$WEB_SERVER not installed"
        return 1
    fi

    local server_name
    if [ "$WEB_SERVER" = "nginx" ]; then
        server_name="Nginx"
    else
        server_name="Caddy"
    fi

    echo -e "${WHITE}📊 $server_name Service Status${NC}"
    echo -e "${GRAY}$(printf '─%.0s' $(seq 1 30))${NC}"
    echo

    cd "$APP_DIR" || return 1
    
    # Получаем статус контейнера
    local container_status
    local running_count
    local total_count
    local actual_status
    
    container_status=$(docker compose ps --format "table {{.Name}}\t{{.State}}\t{{.Status}}" 2>/dev/null)
    running_count=$(docker compose ps -q --status running 2>/dev/null | wc -l)
    total_count=$(docker compose ps -q 2>/dev/null | wc -l)
    actual_status=$(docker compose ps --format "{{.State}}" 2>/dev/null | head -1)
    
    case "$actual_status" in
        "running")
            log_success "Status: Running"
            echo -e "${GREEN}✅ All services are running ($running_count/$total_count)${NC}"
            ;;
        "restarting")
            log_warning "Status: Restarting (Error)"
            log_error "Service is failing and restarting ($running_count/$total_count)"
            echo -e "${YELLOW}🔧 Action needed: Check logs for errors${NC}"
            ;;
        "")
            log_error "Status: Not running"
            echo -e "${RED}❌ No services found${NC}"
            ;;
        *)
            log_error "Status: $actual_status"
            echo -e "${RED}❌ Services not running ($running_count/$total_count)${NC}"
            ;;
    esac

    echo
    echo -e "${WHITE}📋 Container Details:${NC}"
    if [ -n "$container_status" ]; then
        echo "$container_status"
    else
        echo -e "${GRAY}No containers found${NC}"
    fi

    # Показать рекомендации при проблемах
    if [ "$actual_status" = "restarting" ]; then
        echo
        echo -e "${YELLOW}🔧 Troubleshooting:${NC}"
        echo -e "${GRAY}   1. Check logs: $APP_NAME logs${NC}"
        echo -e "${GRAY}   2. Validate config: $APP_NAME edit${NC}"
        echo -e "${GRAY}   3. Restart services: $APP_NAME restart${NC}"
    fi
    
    # Show configuration summary
    echo
    echo -e "${WHITE}⚙️  Configuration:${NC}"
    
    local domain=""
    local port=""
    local connection_mode=""
    
    if [ -f "$APP_DIR/.env" ]; then
        domain=$(grep "SELF_STEAL_DOMAIN=" "$APP_DIR/.env" 2>/dev/null | cut -d'=' -f2 || true)
        port=$(grep "SELF_STEAL_PORT=" "$APP_DIR/.env" 2>/dev/null | cut -d'=' -f2 || true)
        connection_mode=$(grep "Connection Mode:" "$APP_DIR/.env" 2>/dev/null | cut -d':' -f2 | tr -d ' ' || true)
    fi
    
    printf "   ${WHITE}%-15s${NC} ${GRAY}%s${NC}\n" "Web Server:" "$server_name"
    printf "   ${WHITE}%-15s${NC} ${GRAY}%s${NC}\n" "Domain:" "${domain:-N/A}"
    
    # Show connection mode for Nginx
    if [ "$WEB_SERVER" = "nginx" ]; then
        if [ "$connection_mode" = "socket" ] || [ -z "$connection_mode" ]; then
            printf "   ${WHITE}%-15s${NC} ${GRAY}%s${NC}\n" "Connection:" "Unix Socket"
            printf "   ${WHITE}%-15s${NC} ${CYAN}%s${NC}\n" "Xray target:" "$SOCKET_PATH"
        else
            printf "   ${WHITE}%-15s${NC} ${GRAY}%s${NC}\n" "Connection:" "TCP Port"
            printf "   ${WHITE}%-15s${NC} ${CYAN}%s${NC}\n" "Xray target:" "127.0.0.1:${port:-9443}"
        fi
    else
        printf "   ${WHITE}%-15s${NC} ${GRAY}%s${NC}\n" "HTTPS Port:" "${port:-9443}"
    fi
    printf "   ${WHITE}%-15s${NC} ${GRAY}%s${NC}\n" "HTML Path:" "$HTML_DIR"
    printf "   ${WHITE}%-15s${NC} ${GRAY}%s${NC}\n" "Script Version:" "v$SCRIPT_VERSION"
    
    # Certificate the server actually serves (Caddy keeps its ACME cert in the data volume)
    if [ -n "$domain" ] || [ -f "$APP_DIR/ssl/fullchain.crt" ]; then
        echo
        show_domain_certificate_info "$domain"
    fi
}

logs_command() {
    if [ ! -f "$APP_DIR/docker-compose.yml" ]; then
        log_error "$WEB_SERVER is not installed"
        return 1
    fi
    
    local server_name
    if [ "$WEB_SERVER" = "nginx" ]; then
        server_name="Nginx"
    else
        server_name="Caddy"
    fi
    
    echo -e "${WHITE}📝 $server_name Logs${NC}"
    echo -e "${GRAY}Press Ctrl+C to exit${NC}"
    echo
    
    cd "$APP_DIR" || return 1
    docker compose logs -f
}


# Clean logs function
# Renew SSL certificate command
renew_ssl_command() {
    check_running_as_root
    
    if [ ! -d "$APP_DIR" ]; then
        log_error "$WEB_SERVER is not installed"
        return 1
    fi
    
    # Caddy manages certificates itself; "renew" here means force a re-issue.
    # Use an OR-list so a non-zero return propagates cleanly instead of tripping
    # `set -e` and tearing down the caller (e.g. the interactive menu loop).
    if [ "$WEB_SERVER" != "nginx" ]; then
        local caddy_rc=0
        reissue_caddy_cert || caddy_rc=$?
        return $caddy_rc
    fi
    
    echo -e "${WHITE}🔐 SSL Certificate Renewal${NC}"
    echo -e "${GRAY}$(printf '─%.0s' $(seq 1 35))${NC}"
    echo

    # Domain from config: drives the hostname check and issuance below
    local domain
    domain=$(grep "SELF_STEAL_DOMAIN=" "$APP_DIR/.env" 2>/dev/null | cut -d'=' -f2 || true)

    # Show current certificate info
    if [ -f "$APP_DIR/ssl/fullchain.crt" ]; then
        show_ssl_certificate_info "$APP_DIR/ssl/fullchain.crt" "$domain"
        echo
    fi
    
    # Check if acme.sh is installed
    if ! check_acme_installed; then
        log_error "acme.sh is not installed"
        echo -e "${GRAY}   Certificate was likely generated as self-signed${NC}"
        echo
        
        # Offer to get a proper certificate
        read -p "Would you like to obtain a Let's Encrypt certificate now? [Y/n]: " -r get_cert
        if [[ ! $get_cert =~ ^[Nn]$ ]]; then
            if [ -z "$domain" ]; then
                log_error "Could not determine domain from configuration"
                return 1
            fi
            
            install_acme "$domain" || return 1
            # Nginx keeps running: with it up the webroot (HTTP-01) is used
            if issue_ssl_certificate "$domain" "$APP_DIR/ssl" "false" "true"; then
                setup_ssl_auto_renewal
                acme_finalize_nginx "$domain" || true
                nginx_apply_certificate
                echo
                log_success "SSL certificate has been updated!"
            else
                log_error "Failed to obtain certificate"
                show_acme_troubleshooting "$domain"
                return 1
            fi
        fi
        return 0
    fi
    
    if [ -z "$domain" ]; then
        log_error "Could not determine domain from configuration"
        return 1
    fi

    # Older installs: renewal wrapper, webroot renewals, reload hook (#59)
    acme_migrate_nginx_install false || true

    echo -e "${WHITE}Options:${NC}"
    echo -e "   ${WHITE}1)${NC} ${GRAY}Check and renew if needed (automatic)${NC}"
    echo -e "   ${WHITE}2)${NC} ${GRAY}Force renewal${NC}"
    echo -e "   ${WHITE}3)${NC} ${GRAY}Cancel${NC}"
    echo
    
    read -p "Select option [1-3]: " -r renew_choice
    
    case "$renew_choice" in
        1)
            echo
            if renew_ssl_certificates; then
                # Explicit request: a valid acme.sh certificate may replace a self-signed one
                acme_finalize_nginx "$domain" true 1 true || true
                nginx_apply_certificate
                echo
                show_ssl_certificate_info "$APP_DIR/ssl/fullchain.crt" "$domain"
            else
                return 1
            fi
            ;;
        2)
            echo
            log_warning "Forcing certificate renewal..."
            # No downtime: Nginx stays up and serves the HTTP-01 webroot
            if issue_ssl_certificate "$domain" "$APP_DIR/ssl" "false" "true"; then
                acme_finalize_nginx "$domain" || true
                nginx_apply_certificate
                echo
                show_ssl_certificate_info "$APP_DIR/ssl/fullchain.crt" "$domain"
            else
                log_error "Certificate renewal failed - Nginx keeps the current certificate"
                show_acme_troubleshooting "$domain"
                return 1
            fi
            ;;
        *)
            echo -e "${GRAY}Renewal cancelled${NC}"
            ;;
    esac
}

# Load the current certificate files: reload a running Nginx, start a stopped one
nginx_apply_certificate() {
    if nginx_container_running; then
        log_info "Reloading Nginx configuration..."
        docker exec "$CONTAINER_NAME" nginx -s reload >/dev/null 2>&1 || log_warning "Nginx reload failed: $APP_NAME restart"
    elif [ -f "$APP_DIR/docker-compose.yml" ]; then
        log_info "Starting Nginx..."
        (cd "$APP_DIR" && docker compose up -d) || log_warning "Could not start Nginx: $APP_NAME up"
    fi
}

# ============================================
# Caddy certificate force re-issue
# ============================================

# Resolve the actual Docker volume backing Caddy's /data (where ACME certs live).
# Primary: read it straight off the container's mount table — exact, and it
# survives `docker compose stop` (the container still exists, just stopped).
# Fallback: try the compose-prefixed name (project = APP_DIR basename) and the
# bare declared name.
get_caddy_data_volume() {
    local vol=""
    vol=$(docker inspect -f '{{ range .Mounts }}{{ if eq .Destination "/data" }}{{ .Name }}{{ end }}{{ end }}' "$CONTAINER_NAME" 2>/dev/null || true)
    if [ -n "$vol" ]; then
        echo "$vol"
        return 0
    fi

    local proj
    proj=$(basename "$APP_DIR")
    local cand
    for cand in "${proj}_${VOLUME_PREFIX}_data" "${VOLUME_PREFIX}_data"; do
        if docker volume inspect "$cand" >/dev/null 2>&1; then
            echo "$cand"
            return 0
        fi
    done
    return 1
}

# Read the leaf certificate Caddy currently has stored for $domain (PEM -> stdout).
# Empty output means "no managed certificate stored yet". The `*` is a CA dir
# (e.g. acme-v02.api.letsencrypt.org-directory) and is globbed inside the container.
read_caddy_stored_cert() {
    local vol="$1"
    local domain="$2"
    docker run --rm -v "$vol:/data:ro" "caddy:${CADDY_VERSION}" \
        sh -c "cat /data/caddy/certificates/*/${domain}/${domain}.crt 2>/dev/null" 2>/dev/null || true
}

# Run a throwaway shell command against Caddy's stopped data volume (read-write).
# Returns the docker exit code; callers decide how to react.
caddy_data_exec() {
    local vol="$1"
    local cmd="$2"
    docker run --rm -v "$vol:/data" "caddy:${CADDY_VERSION}" sh -c "$cmd" >/dev/null 2>&1
}

# Force Caddy to discard its stored certificate and obtain a brand-new one.
# This is the recovery path for a bad / self-signed / stuck certificate.
reissue_caddy_cert() {
    check_running_as_root

    if [ ! -f "$APP_DIR/docker-compose.yml" ]; then
        log_error "Caddy is not installed. Run '$APP_NAME install' first."
        return 1
    fi

    echo -e "${WHITE}🔐 Force Re-issue Caddy SSL Certificate${NC}"
    echo -e "${GRAY}$(printf '─%.0s' $(seq 1 40))${NC}"
    echo

    # Manual-SSL installs (--ssl-cert/--ssl-key) have no ACME cert to re-issue.
    if caddy_uses_manual_ssl; then
        log_warning "This installation uses a manual SSL certificate (--ssl-cert/--ssl-key)."
        echo -e "${GRAY}   There is no ACME certificate to re-issue.${NC}"
        echo -e "${GRAY}   To replace it, copy new files into ${APP_DIR}/ssl/ and run:${NC}"
        echo -e "${CYAN}     $APP_NAME restart${NC}"
        return 0
    fi

    # Domain from config
    local domain
    domain=$(grep "SELF_STEAL_DOMAIN=" "$APP_DIR/.env" 2>/dev/null | cut -d'=' -f2 || true)
    if [ -z "$domain" ]; then
        log_error "Could not determine domain from $APP_DIR/.env"
        return 1
    fi
    printf "   ${WHITE}%-13s${NC} ${GRAY}%s${NC}\n" "Domain:" "$domain"

    # The Caddy image is needed for the wipe + verify helper containers.
    if ! ensure_image "caddy:${CADDY_VERSION}"; then
        log_error "Caddy image caddy:${CADDY_VERSION} is not available; cannot continue."
        return 1
    fi

    # Resolve the data volume BEFORE stopping (we read it off the container).
    local data_vol
    if ! data_vol=$(get_caddy_data_volume); then
        log_error "Could not locate Caddy's data volume."
        echo -e "${GRAY}   Try: docker volume ls | grep caddy${NC}"
        return 1
    fi
    printf "   ${WHITE}%-13s${NC} ${GRAY}%s${NC}\n" "Data volume:" "$data_vol"
    echo

    # Rate-limit guardrail.
    echo -e "${YELLOW}⚠️  This deletes the stored certificate and asks the CA for a fresh one.${NC}"
    echo -e "${GRAY}   Let's Encrypt limits duplicate certificates to ~5 per domain per week.${NC}"
    echo -e "${GRAY}   Use it to recover from a bad/self-signed cert — not on a schedule.${NC}"
    echo
    if [ "$FORCE_MODE" != true ]; then
        # Tolerate EOF / non-TTY stdin (cron, `curl | bash`, redirected input):
        # a failed read must not trip `set -e`; treat it as "no" and cancel cleanly.
        local confirm=""
        if ! read -r -p "$(echo -e "${WHITE}Proceed with force re-issue? [y/N]:${NC} ")" confirm; then
            confirm=""
        fi
        if [[ ! $confirm =~ ^[Yy]$ ]]; then
            echo -e "${GRAY}Cancelled (run with -f to re-issue non-interactively).${NC}"
            return 0
        fi
        echo
    fi

    # 1) Stop Caddy so the volume is free. Keep the container (stop, not down) so
    #    the volume mapping persists; fall back to down if stop is unavailable.
    log_info "Stopping Caddy..."
    cd "$APP_DIR" || return 1
    docker compose stop >/dev/null 2>&1 || docker compose down >/dev/null 2>&1 || true

    # 2) Record the current certificate's serial so we can tell a genuinely new
    #    cert from the old one later (a re-issue always gets a fresh serial).
    local old_serial=""
    local old_pem
    old_pem=$(read_caddy_stored_cert "$data_vol" "$domain")
    if [ -n "$old_pem" ]; then
        old_serial=$(echo "$old_pem" | openssl x509 -serial -noout 2>/dev/null | sed 's/serial=//' || true)
    fi

    # 3) Back up the current certificate, then wipe certs + stale issuance locks.
    #    The backup lets us roll back if issuance fails (rate limit, port 80 down)
    #    so the site is never left without a usable certificate. The ACME account
    #    (/data/caddy/acme) and local CA (/data/caddy/pki) are kept intact.
    log_info "Removing stored certificate data..."
    caddy_data_exec "$data_vol" 'rm -rf /data/caddy/certificates.bak; if [ -d /data/caddy/certificates ]; then cp -a /data/caddy/certificates /data/caddy/certificates.bak; fi' || true
    if caddy_data_exec "$data_vol" 'rm -rf /data/caddy/certificates /data/caddy/locks'; then
        log_success "Stored certificate cleared"
    else
        # If we can't actually clear the old cert, the re-issue cannot happen and
        # we must not later mistake the surviving cert for a fresh one. Abort,
        # drop the (still-intact) backup, and bring Caddy back up as it was.
        log_error "Could not clear stored certificate data; aborting to avoid an inconsistent state."
        caddy_data_exec "$data_vol" 'rm -rf /data/caddy/certificates.bak' || true
        docker compose up -d >/dev/null 2>&1 || true
        return 1
    fi

    # 4) Start Caddy — it obtains a fresh certificate on boot for named sites.
    log_info "Starting Caddy..."
    if ! docker compose up -d >/dev/null 2>&1; then
        log_error "Failed to start Caddy"
        log_warning "Restoring previous certificate..."
        docker compose stop >/dev/null 2>&1 || docker compose down >/dev/null 2>&1 || true
        caddy_data_exec "$data_vol" 'rm -rf /data/caddy/certificates; if [ -d /data/caddy/certificates.bak ]; then mv /data/caddy/certificates.bak /data/caddy/certificates; fi' || true
        docker compose up -d >/dev/null 2>&1 || true
        return 1
    fi

    # 5) Wait for a genuinely new certificate to land in storage. "New" means a
    #    publicly-trusted issuer (not Caddy's local CA) AND a serial different
    #    from the one we recorded before the wipe — so a stale leftover cert can
    #    never be misreported as a fresh re-issue.
    echo
    log_info "Waiting for Caddy to obtain a new certificate (up to 90s)..."
    local waited=0 step=3 pem="" issuer="" serial="" got=false
    while [ "$waited" -lt 90 ]; do
        sleep "$step"
        waited=$((waited + step))
        pem=$(read_caddy_stored_cert "$data_vol" "$domain")
        if [ -n "$pem" ]; then
            issuer=$(echo "$pem" | openssl x509 -issuer -noout 2>/dev/null | sed 's/issuer=//' || true)
            serial=$(echo "$pem" | openssl x509 -serial -noout 2>/dev/null | sed 's/serial=//' || true)
            if [ -n "$issuer" ] && ! echo "$issuer" | grep -qi "Caddy Local Authority" \
               && [ -n "$serial" ] && [ "$serial" != "$old_serial" ]; then
                got=true
                break
            fi
        fi
        printf "   ${GRAY}... still waiting (%ss)${NC}\r" "$waited"
    done
    echo

    if [ "$got" = true ]; then
        local start expiry
        start=$(echo "$pem" | openssl x509 -startdate -noout 2>/dev/null | sed 's/notBefore=//' || true)
        expiry=$(echo "$pem" | openssl x509 -enddate -noout 2>/dev/null | sed 's/notAfter=//' || true)
        # Issuance succeeded — drop the rollback backup.
        caddy_data_exec "$data_vol" 'rm -rf /data/caddy/certificates.bak' || true
        log_success "New certificate issued"
        printf "   ${WHITE}%-13s${NC} ${GRAY}%s${NC}\n" "Issuer:" "$issuer"
        printf "   ${WHITE}%-13s${NC} ${GRAY}%s${NC}\n" "Valid From:" "$start"
        printf "   ${WHITE}%-13s${NC} ${GRAY}%s${NC}\n" "Valid Until:" "$expiry"
        echo
        echo -e "${GREEN}✅ Done — Caddy is serving a fresh certificate.${NC}"
        return 0
    fi

    # No publicly-trusted certificate within the window — roll back to the old one
    # so the site keeps a working certificate instead of none.
    log_warning "No publicly-trusted certificate yet."
    if [ -n "$issuer" ]; then
        echo -e "${GRAY}   Current issuer: $issuer${NC}"
    fi
    if caddy_data_exec "$data_vol" '[ -d /data/caddy/certificates.bak ]'; then
        log_info "Restoring the previous certificate to avoid downtime..."
        docker compose stop >/dev/null 2>&1 || docker compose down >/dev/null 2>&1 || true
        caddy_data_exec "$data_vol" 'rm -rf /data/caddy/certificates; mv /data/caddy/certificates.bak /data/caddy/certificates' || true
        docker compose up -d >/dev/null 2>&1 || true
        log_success "Previous certificate restored — Caddy will keep retrying issuance in the background"
    fi
    echo -e "${GRAY}   Common causes of failed issuance:${NC}"
    echo -e "${GRAY}     • Port 80 not reachable from the internet (HTTP-01 challenge)${NC}"
    echo -e "${GRAY}     • DNS for $domain not pointing at this server${NC}"
    echo -e "${GRAY}     • Hit the CA rate limit (wait, then retry)${NC}"
    echo -e "${GRAY}   Watch progress: ${CYAN}$APP_NAME logs${NC}"
    return 1
}

# Public entry point for the `reissue-cert` command: dispatch by web server.
# OR-lists keep a non-zero return from tripping `set -e` mid-function so the
# real exit code propagates to the caller.
reissue_cert_command() {
    local rc=0
    if [ "$WEB_SERVER" = "nginx" ]; then
        # Nginx uses acme.sh; renew_ssl_command already exposes a force path.
        renew_ssl_command || rc=$?
    else
        reissue_caddy_cert || rc=$?
    fi
    return $rc
}

clean_logs_command() {
    check_running_as_root
    
    if [ ! -d "$APP_DIR" ]; then
        log_error "$WEB_SERVER is not installed"
        return 1
    fi
    
    local server_name
    if [ "$WEB_SERVER" = "nginx" ]; then
        server_name="Nginx"
    else
        server_name="Caddy"
    fi
    
    echo -e "${WHITE}🧹 Cleaning $server_name Logs${NC}"
    echo -e "${GRAY}$(printf '─%.0s' $(seq 1 25))${NC}"
    echo
    
    # Show current log sizes
    echo -e "${WHITE}📊 Current log sizes:${NC}"
    
    # Docker logs
    local docker_logs_size
    docker_logs_size=$(docker logs "$CONTAINER_NAME" 2>&1 | wc -c 2>/dev/null || echo "0")
    docker_logs_size=$((docker_logs_size / 1024))
    echo -e "${GRAY}   Docker logs: ${WHITE}${docker_logs_size}KB${NC}"
    
    # Server access logs
    local server_logs_path="$APP_DIR/logs"
    if [ -d "$server_logs_path" ]; then
        local server_logs_size
        server_logs_size=$(du -sk "$server_logs_path" 2>/dev/null | cut -f1 || echo "0")
        echo -e "${GRAY}   $server_name logs: ${WHITE}${server_logs_size}KB${NC}"
    fi
    
    echo
    read -p "Clean all logs? [y/N]: " -r clean_choice
    
    if [[ $clean_choice =~ ^[Yy]$ ]]; then
        log_info "Cleaning logs..."
        
        # Clean Docker logs by recreating container
        if docker ps -q -f "name=$CONTAINER_NAME" >/dev/null 2>&1; then
            echo -e "${GRAY}   Stopping $server_name...${NC}"
            cd "$APP_DIR" && docker compose stop
            
            echo -e "${GRAY}   Removing container to clear logs...${NC}"
            docker rm "$CONTAINER_NAME" 2>/dev/null || true
            
            echo -e "${GRAY}   Starting $server_name...${NC}"
            cd "$APP_DIR" && docker compose up -d
        fi
        
        # Clean server internal logs
        if [ -d "$server_logs_path" ]; then
            echo -e "${GRAY}   Cleaning $server_name access logs...${NC}"
            rm -rf "${server_logs_path:?}"/* 2>/dev/null || true
        fi
        
        log_success "Logs cleaned successfully"
    else
        echo -e "${GRAY}Log cleanup cancelled${NC}"
    fi
}

# Show log sizes function
logs_size_command() {
    check_running_as_root
    
    if [ ! -d "$APP_DIR" ]; then
        log_error "$WEB_SERVER is not installed"
        return 1
    fi
    
    local server_name
    if [ "$WEB_SERVER" = "nginx" ]; then
        server_name="Nginx"
    else
        server_name="Caddy"
    fi
    
    echo -e "${WHITE}📊 $server_name Log Sizes${NC}"
    echo -e "${GRAY}$(printf '─%.0s' $(seq 1 25))${NC}"
    echo
    
    # Docker logs
    local docker_logs_size
    if docker ps -q -f "name=$CONTAINER_NAME" >/dev/null 2>&1; then
        docker_logs_size=$(docker logs "$CONTAINER_NAME" 2>&1 | wc -c 2>/dev/null || echo "0")
        docker_logs_size=$((docker_logs_size / 1024))
        echo -e "${WHITE}📋 Docker logs:${NC} ${GRAY}${docker_logs_size}KB${NC}"
    else
        echo -e "${WHITE}📋 Docker logs:${NC} ${GRAY}Container not running${NC}"
    fi
    
    # Logs directory
    if [ -d "$APP_DIR/logs" ]; then
        local logs_dir_size
        logs_dir_size=$(du -sk "$APP_DIR/logs" 2>/dev/null | cut -f1 || echo "0")
        echo -e "${WHITE}📁 Logs directory:${NC} ${GRAY}${logs_dir_size}KB${NC}"
        
        # List individual log files
        local log_files
        log_files=$(find "$APP_DIR/logs" -name "*.log*" -type f 2>/dev/null)
        if [ -n "$log_files" ]; then
            echo -e "${GRAY}   Log files:${NC}"
            while IFS= read -r log_file; do
                local file_size
                file_size=$(du -k "$log_file" 2>/dev/null | cut -f1 || echo "0")
                local file_name
                file_name=$(basename "$log_file")
                echo -e "${GRAY}   - $file_name: ${file_size}KB${NC}"
            done <<< "$log_files"
        fi
    fi
    
    echo
    echo -e "${GRAY}💡 Tip: Use '$APP_NAME clean-logs' to clean all logs${NC}"
    echo
}

stop_services() {
    if [ -f "$APP_DIR/docker-compose.yml" ]; then
        cd "$APP_DIR" || return
        docker compose down 2>/dev/null || true
    fi
}

uninstall_command() {
    check_running_as_root
    
    local server_name
    if [ "$WEB_SERVER" = "nginx" ]; then
        server_name="Nginx"
    else
        server_name="Caddy"
    fi
    
    echo -e "${WHITE}🗑️  $server_name Uninstallation${NC}"
    echo -e "${GRAY}$(printf '─%.0s' $(seq 1 30))${NC}"
    echo
    
    if [ ! -d "$APP_DIR" ]; then
        log_warning "$server_name is not installed"
        return 0
    fi
    
    log_warning "This will completely remove $server_name and all data!"
    echo
    read -p "Are you sure you want to continue? [y/N]: " -r confirm
    
    if [[ ! $confirm =~ ^[Yy]$ ]]; then
        echo -e "${GRAY}Uninstallation cancelled${NC}"
        return 0
    fi
    
    echo
    log_info "Stopping services..."
    stop_services
    
    if [ "$WEB_SERVER" = "nginx" ]; then
        # The renewal wrapper lives in APP_DIR: drop its cron line (only that one)
        remove_acme_renew_cron "$APP_DIR/acme-renew.sh"
        if check_acme_installed; then
            "$ACME_HOME/acme.sh" --install-cronjob >/dev/null 2>&1 || true
        fi
    fi

    log_info "Removing files..."
    rm -rf "${APP_DIR:?}"
    
    log_info "Removing management script..."
    rm -f "/usr/local/bin/$APP_NAME"
    
    log_success "$server_name uninstalled successfully"
    echo
    echo -e "${GRAY}Note: HTML content in $HTML_DIR was preserved${NC}"
}

edit_command() {
    check_running_as_root
    
    if [ ! -d "$APP_DIR" ]; then
        log_error "$WEB_SERVER is not installed"
        return 1
    fi
    
    local server_name
    if [ "$WEB_SERVER" = "nginx" ]; then
        server_name="Nginx"
    else
        server_name="Caddy"
    fi
    
    echo -e "${WHITE}📝 Edit $server_name Configuration Files${NC}"
    echo -e "${GRAY}$(printf '─%.0s' $(seq 1 30))${NC}"
    echo
    
    echo -e "${WHITE}Select file to edit:${NC}"
    echo -e "   ${WHITE}1)${NC} ${GRAY}.env file (domain and port settings)${NC}"
    if [ "$WEB_SERVER" = "nginx" ]; then
        echo -e "   ${WHITE}2)${NC} ${GRAY}nginx.conf (main Nginx configuration)${NC}"
        echo -e "   ${WHITE}3)${NC} ${GRAY}selfsteal.conf (site configuration)${NC}"
        echo -e "   ${WHITE}4)${NC} ${GRAY}docker-compose.yml (Docker configuration)${NC}"
    else
        echo -e "   ${WHITE}2)${NC} ${GRAY}Caddyfile (Caddy configuration)${NC}"
        echo -e "   ${WHITE}3)${NC} ${GRAY}docker-compose.yml (Docker configuration)${NC}"
    fi
    echo -e "   ${WHITE}0)${NC} ${GRAY}Cancel${NC}"
    echo
    
    if [ "$WEB_SERVER" = "nginx" ]; then
        read -p "Select option [0-4]: " choice
        
        case "$choice" in
            1)
                ${EDITOR:-nano} "$APP_DIR/.env"
                log_warning "Restart $server_name to apply changes: $APP_NAME restart"
                ;;
            2)
                ${EDITOR:-nano} "$APP_DIR/nginx.conf"
                read -p "Validate Nginx config after editing? [Y/n]: " -r validate_choice
                if [[ ! $validate_choice =~ ^[Nn]$ ]]; then
                    validate_nginx_config || true
                fi
                log_warning "Restart $server_name to apply changes: $APP_NAME restart"
                ;;
            3)
                ${EDITOR:-nano} "$APP_DIR/conf.d/selfsteal.conf"
                read -p "Validate Nginx config after editing? [Y/n]: " -r validate_choice
                if [[ ! $validate_choice =~ ^[Nn]$ ]]; then
                    validate_nginx_config || true
                fi
                log_warning "Restart $server_name to apply changes: $APP_NAME restart"
                ;;
            4)
                ${EDITOR:-nano} "$APP_DIR/docker-compose.yml"
                log_warning "Restart $server_name to apply changes: $APP_NAME restart"
                ;;
            0)
                echo -e "${GRAY}Cancelled${NC}"
                ;;
            *)
                log_error "Invalid option"
                ;;
        esac
    else
        read -p "Select option [0-3]: " choice
        
        case "$choice" in
            1)
                ${EDITOR:-nano} "$APP_DIR/.env"
                log_warning "Restart $server_name to apply changes: $APP_NAME restart"
                ;;
            2)
                ${EDITOR:-nano} "$APP_DIR/Caddyfile"
                read -p "Validate Caddyfile after editing? [Y/n]: " -r validate_choice
                if [[ ! $validate_choice =~ ^[Nn]$ ]]; then
                    validate_caddyfile || true
                fi
                log_warning "Restart $server_name to apply changes: $APP_NAME restart"
                ;;
            3)
                ${EDITOR:-nano} "$APP_DIR/docker-compose.yml"
                log_warning "Restart $server_name to apply changes: $APP_NAME restart"
                ;;
            0)
                echo -e "${GRAY}Cancelled${NC}"
                ;;
            *)
                log_error "Invalid option"
                ;;
        esac
    fi
}




show_help() {
    local server_name
    if [ "$WEB_SERVER" = "nginx" ]; then
        server_name="Nginx"
    else
        server_name="Caddy"
    fi
    
    echo -e "${WHITE}$server_name for Reality Selfsteal Management Script v$SCRIPT_VERSION${NC}"
    echo
    echo -e "${WHITE}Usage:${NC}"
    echo -e "  ${CYAN}$APP_NAME${NC} [${GRAY}command${NC}] [${GRAY}options${NC}]"
    echo
    echo -e "${WHITE}Server Options:${NC}"
    printf "   ${CYAN}%-22s${NC} %s\n" "--nginx" "Use Nginx as web server"
    echo -e "   ${GRAY}Without --caddy/--nginx, install asks which one to use${NC}"
    printf "   ${CYAN}%-22s${NC} %s\n" "--caddy" "Use Caddy as web server (default without a TTY or with --force)"
    echo
    echo -e "${WHITE}Caddy Options:${NC}"
    printf "   ${CYAN}%-22s${NC} %s\n" "--h3, --quic" "Enable HTTP/3 (QUIC) — OFF by default"
    printf "   ${CYAN}%-22s${NC} %s\n" "--no-randomize" "Don't mutate templates on install"
    echo
    echo -e "${WHITE}Nginx Options:${NC}"
    printf "   ${CYAN}%-22s${NC} %s\n" "--socket" "Use Unix socket (default)"
    printf "   ${CYAN}%-22s${NC} %s\n" "--tcp" "Use TCP port instead of socket"
    printf "   ${CYAN}%-22s${NC} %s\n" "--acme-port <port>" "Port for the TLS-ALPN fallback (default 8443; HTTP-01 on 80 is tried first)"
    echo
    echo -e "${WHITE}Force Install Options:${NC}"
    printf "   ${CYAN}%-22s${NC} %s\n" "--force, -f" "Skip DNS validation and prompts"
    printf "   ${CYAN}%-22s${NC} %s\n" "--domain <domain>" "Domain for installation"
    printf "   ${CYAN}%-22s${NC} %s\n" "--port <port>" "HTTPS port (default: 9443)"
    printf "   ${CYAN}%-22s${NC} %s\n" "--template <1-11>" "Template number to install"
    echo
    echo -e "${WHITE}Manual SSL Certificate:${NC}"
    printf "   ${CYAN}%-22s${NC} %s\n" "--ssl-cert <path>" "Path to fullchain certificate"
    printf "   ${CYAN}%-22s${NC} %s\n" "--ssl-key <path>" "Path to private key"
    echo
    echo -e "${WHITE}Commands:${NC}"
    printf "   ${CYAN}%-12s${NC} %s\n" "install" "🚀 Install $server_name for Reality masking"
    printf "   ${CYAN}%-12s${NC} %s\n" "up" "▶️  Start $server_name services"
    printf "   ${CYAN}%-12s${NC} %s\n" "down" "⏹️  Stop $server_name services"
    printf "   ${CYAN}%-12s${NC} %s\n" "restart" "🔄 Restart $server_name services"
    printf "   ${CYAN}%-12s${NC} %s\n" "status" "📊 Show service status"
    printf "   ${CYAN}%-12s${NC} %s\n" "logs" "📝 Show service logs"
    printf "   ${CYAN}%-12s${NC} %s\n" "logs-size" "📊 Show log sizes"
    printf "   ${CYAN}%-12s${NC} %s\n" "clean-logs" "🧹 Clean all logs"
    printf "   ${CYAN}%-12s${NC} %s\n" "edit" "✏️  Edit configuration files"
    printf "   ${CYAN}%-12s${NC} %s\n" "uninstall" "🗑️  Remove installation"
    printf "   ${CYAN}%-12s${NC} %s\n" "template" "🎨 Manage website templates"
    printf "   ${CYAN}%-12s${NC} %s\n" "renew-ssl" "🔐 Renew/re-issue SSL certificate"
    printf "   ${CYAN}%-12s${NC} %s\n" "reissue-cert" "🔐 Force a fresh SSL certificate now (Caddy)"
    printf "   ${CYAN}%-12s${NC} %s\n" "menu" "📋 Show interactive menu"
    printf "   ${CYAN}%-12s${NC} %s\n" "update" "🔄 Check for script updates and report the NGINX version"
    echo
    echo -e "${WHITE}One-liner Install Examples:${NC}"
    echo -e "  ${GRAY}# Interactive: asks Caddy or Nginx${NC}"
    echo -e "  ${CYAN}$APP_NAME install${NC}"
    echo
    echo -e "  ${GRAY}# Nginx with auto ACME (interactive)${NC}"
    echo -e "  ${CYAN}$APP_NAME --nginx install${NC}"
    echo
    echo -e "  ${GRAY}# Force install with domain (skip prompts)${NC}"
    echo -e "  ${CYAN}$APP_NAME --nginx --force --domain reality.example.com install${NC}"
    echo
    echo -e "  ${GRAY}# Force install with custom port and template${NC}"
    echo -e "  ${CYAN}$APP_NAME --nginx --force --domain reality.example.com --port 8443 --template 5 install${NC}"
    echo
    echo -e "  ${GRAY}# Install with manual wildcard certificate${NC}"
    echo -e "  ${CYAN}$APP_NAME --nginx --force --domain reality.example.com \\${NC}"
    echo -e "  ${CYAN}    --ssl-cert /path/to/fullchain.crt --ssl-key /path/to/private.key install${NC}"
    echo
    echo -e "${WHITE}Force a fresh Caddy certificate (one command):${NC}"
    echo -e "  ${GRAY}# Interactive (asks to confirm — protects against CA rate limits)${NC}"
    echo -e "  ${CYAN}$APP_NAME reissue-cert${NC}"
    echo -e "  ${GRAY}# Non-interactive (skip the prompt)${NC}"
    echo -e "  ${CYAN}$APP_NAME reissue-cert -f${NC}"
    echo
    echo -e "${WHITE}Xray Reality Configuration:${NC}"
    echo -e "  ${GRAY}Socket mode (default):  \"target\": \"/dev/shm/nginx.sock\", \"xver\": 1${NC}"
    echo -e "  ${GRAY}TCP mode:               \"target\": \"127.0.0.1:9443\", \"xver\": 1${NC}"
    echo
    echo -e "${WHITE}For more information, visit:${NC}"
    echo -e "  ${BLUE}https://github.com/DigneZzZ/remnawave-scripts${NC}"
    echo
    echo -e "${GRAY}Project: gig.ovh | Author: DigneZzZ${NC}"
}

check_for_updates() {
    echo -e "${WHITE}🔍 Checking for updates...${NC}"
    
    # Check if curl is available
    if ! command -v curl >/dev/null 2>&1; then
        echo -e "${YELLOW}⚠️  curl not available, cannot check for updates${NC}"
        return 1
    fi
    
    # Get latest version from GitHub script
    echo -e "${WHITE}📝 Fetching latest script version...${NC}"
    local remote_script_version
    remote_script_version=$(curl -s "$UPDATE_URL" 2>/dev/null | grep "^SCRIPT_VERSION=" | cut -d'"' -f2)
    
    if [ -z "$remote_script_version" ]; then
        echo -e "${YELLOW}⚠️  Unable to fetch latest version${NC}"
        return 1
    fi
    
    echo -e "${WHITE}📝 Current version: ${GRAY}v$SCRIPT_VERSION${NC}"
    echo -e "${WHITE}📦 Latest version:  ${GRAY}v$remote_script_version${NC}"
    echo
    
    # Compare versions
    if [ "$SCRIPT_VERSION" = "$remote_script_version" ]; then
        echo -e "${GREEN}✅ You are running the latest version${NC}"
        return 0
    else
        echo -e "${YELLOW}🔄 A new version is available!${NC}"
        echo
        
        # Try to get changelog/release info if available
        echo -e "${WHITE}What's new in v$remote_script_version:${NC}"
        echo -e "${GRAY}• Bug fixes and improvements${NC}"
        echo -e "${GRAY}• Enhanced stability${NC}"
        echo -e "${GRAY}• Updated features${NC}"
        
        echo
        read -p "Would you like to update now? [Y/n]: " -r update_choice
        
        if [[ ! $update_choice =~ ^[Nn]$ ]]; then
            update_script
        else
            echo -e "${GRAY}Update skipped${NC}"
        fi
    fi
}

# Update script function
update_script() {
    echo -e "${WHITE}🔄 Updating script...${NC}"
    
    # Create backup
    local backup_file="/tmp/caddy-selfsteal-backup-$(date +%Y%m%d_%H%M%S).sh"
    if cp "$0" "$backup_file" 2>/dev/null; then
        echo -e "${GRAY}💾 Backup created: $backup_file${NC}"
    fi
    
    # Download new version
    local temp_file="/tmp/caddy-selfsteal-update-$$.sh"
    
    if curl -fsSL "$UPDATE_URL" -o "$temp_file" 2>/dev/null; then
        # Verify downloaded file
        if [ -s "$temp_file" ] && head -1 "$temp_file" | grep -q "#!/"; then
            # Get new version from downloaded script
            local new_version=$(grep "^SCRIPT_VERSION=" "$temp_file" | cut -d'"' -f2)
            
            # Check if running as root for system-wide update
            if [ "$EUID" -eq 0 ]; then
                # Update system installation
                if [ -f "/usr/local/bin/$APP_NAME" ]; then
                    cp "$temp_file" "/usr/local/bin/$APP_NAME"
                    chmod +x "/usr/local/bin/$APP_NAME"
                    echo -e "${GREEN}✅ System script updated successfully${NC}"
                fi
                
                # Update current script if different location
                if [ "$0" != "/usr/local/bin/$APP_NAME" ]; then
                    cp "$temp_file" "$0"
                    chmod +x "$0"
                    echo -e "${GREEN}✅ Current script updated successfully${NC}"
                fi
            else
                # User-level update
                cp "$temp_file" "$0"
                chmod +x "$0"
                echo -e "${GREEN}✅ Script updated successfully${NC}"
                echo -e "${YELLOW}💡 Run with sudo to update system-wide installation${NC}"
            fi
            
            rm -f "$temp_file"
            
            echo
            echo -e "${WHITE}🎉 Update completed!${NC}"
            echo -e "${WHITE}📝 Updated to version: ${GRAY}v$new_version${NC}"
            echo -e "${GRAY}Please restart the script to use the new version${NC}"
            echo
            
            read -p "Restart script now? [Y/n]: " -r restart_choice
            if [[ ! $restart_choice =~ ^[Nn]$ ]]; then
                echo -e "${GRAY}Restarting...${NC}"
                exec "$0" "$@"
            fi
        else
            echo -e "${RED}❌ Downloaded file appears to be corrupted${NC}"
            rm -f "$temp_file"
            return 1
        fi
    else
        echo -e "${RED}❌ Failed to download update${NC}"
        rm -f "$temp_file"
        return 1
    fi
}

# Auto-update check (silent)
check_for_updates_silent() {
    # Simple silent check for updates
    if command -v curl >/dev/null 2>&1; then
        local remote_script_version
        remote_script_version=$(timeout 5 curl -s "$UPDATE_URL" 2>/dev/null | grep "^SCRIPT_VERSION=" | cut -d'"' -f2 2>/dev/null)
        
        if [ -n "$remote_script_version" ] && [ "$SCRIPT_VERSION" != "$remote_script_version" ]; then
            echo -e "${YELLOW}💡 Update available: v$remote_script_version (current: v$SCRIPT_VERSION)${NC}"
            echo -e "${GRAY}   Run '$APP_NAME update' to update${NC}"
            echo
        fi
    fi 2>/dev/null || true  # Suppress any errors completely
}

# Manual update command
update_command() {
    check_running_as_root
    report_nginx_version
    acme_migrate_nginx_install true || true
    check_for_updates
}

# Guide and instructions command
guide_command() {
    clear
    echo -e "${WHITE}📖 Selfsteal Setup Guide${NC}"
    echo -e "${GRAY}$(printf '─%.0s' $(seq 1 50))${NC}"
    echo

    # Get current configuration
    local domain=""
    local port=""
    local connection_mode=""
    local xray_target=""
    
    if [ -f "$APP_DIR/.env" ]; then
        domain=$(grep "SELF_STEAL_DOMAIN=" "$APP_DIR/.env" 2>/dev/null | cut -d'=' -f2 || true)
        port=$(grep "SELF_STEAL_PORT=" "$APP_DIR/.env" 2>/dev/null | cut -d'=' -f2 || true)
        connection_mode=$(grep "Connection Mode:" "$APP_DIR/.env" 2>/dev/null | cut -d':' -f2 | tr -d ' ' || true)
    fi
    
    # Determine xray_target based on web server and connection mode
    local xver_value=0
    if [ "$WEB_SERVER" = "nginx" ]; then
        xver_value=1
        if [ "$connection_mode" = "socket" ] || [ -z "$connection_mode" ]; then
            xray_target="$SOCKET_PATH"
        else
            xray_target="127.0.0.1:${port:-9443}"
        fi
    else
        xver_value=0
        xray_target="127.0.0.1:${port:-9443}"
    fi

    local server_name
    if [ "$WEB_SERVER" = "nginx" ]; then
        server_name="Nginx"
    else
        server_name="Caddy"
    fi

    echo -e "${BLUE}🎯 What is Selfsteal?${NC}"
    echo -e "${GRAY}Selfsteal is a $server_name-based front-end for Xray Reality protocol that provides:"
    echo -e "${GRAY}• Traffic masking with legitimate-looking websites"
    echo -e "${GRAY}• SSL/TLS termination and certificate management"
    echo -e "${GRAY}• Multiple website templates for better camouflage"
    echo -e "${GRAY}• Easy integration with Xray Reality servers${NC}"
    echo

    echo -e "${BLUE}🔧 How it works:${NC}"
    if [ "$WEB_SERVER" = "nginx" ]; then
        if [ "$connection_mode" != "tcp" ]; then
            echo -e "${GRAY}1. Nginx listens on Unix Socket ($SOCKET_PATH)"
        else
            echo -e "${GRAY}1. Nginx runs on internal port (127.0.0.1:${port:-9443})"
        fi
        echo -e "${GRAY}2. Xray Reality forwards traffic via proxy_protocol (xver: 1)"
    else
        echo -e "${GRAY}1. $server_name runs on internal port (127.0.0.1:${port:-9443})"
        echo -e "${GRAY}2. Xray Reality forwards traffic directly (xver: 0)"
    fi
    echo -e "${GRAY}3. Regular users see a normal website"
    echo -e "${GRAY}4. VPN clients connect through Reality protocol${NC}"
    echo

    if [ -n "$domain" ]; then
        echo -e "${GREEN}✅ Your Current Configuration:${NC}"
        echo -e "${WHITE}   Web Server:${NC} ${CYAN}$server_name${NC}"
        echo -e "${WHITE}   Domain:${NC} ${CYAN}$domain${NC}"
        if [ "$WEB_SERVER" = "nginx" ] && [ "$connection_mode" != "tcp" ]; then
            echo -e "${WHITE}   Connection:${NC} ${CYAN}Unix Socket${NC}"
            echo -e "${WHITE}   Xray target:${NC} ${CYAN}$SOCKET_PATH${NC}"
        else
            echo -e "${WHITE}   Connection:${NC} ${CYAN}TCP Port${NC}"
            echo -e "${WHITE}   Xray target:${NC} ${CYAN}127.0.0.1:$port${NC}"
        fi
        echo
    else
        echo -e "${YELLOW}⚠️  Selfsteal not configured yet. Run installation first!${NC}"
        echo
    fi

    echo -e "${BLUE}📋 Xray Reality Configuration Example:${NC}"
    echo -e "${GRAY}Copy this template and customize it for your Xray server:${NC}"
    echo

    # Try to get X25519 private key from remnanode container
    local private_key=""
    local key_generated=false
    
    # Try docker exec if remnanode is running
    if docker ps -q -f "name=remnanode" 2>/dev/null | grep -q .; then
        local xray_output
        xray_output=$(docker exec remnanode xray x25519 2>/dev/null) || true
        if [ -n "$xray_output" ]; then
            private_key=$(echo "$xray_output" | grep "PrivateKey:" | awk '{print $2}' || true)
            if [ -n "$private_key" ]; then
                key_generated=true
            fi
        fi
    fi
    
    # Use placeholder if remnanode not available
    if [ "$key_generated" = false ]; then
        private_key="YOUR_PRIVATE_KEY_HERE"
        echo -e "${YELLOW}💡 Remnanode not running. Generate keys with:${NC}"
        echo -e "${GRAY}   docker exec remnanode xray x25519${NC}"
        echo
    fi

    echo -e "${WHITE}{
    \"inbounds\": [
        {
            \"tag\": \"VLESS_REALITY_SELFSTEAL\",
            \"port\": 443,
            \"protocol\": \"vless\",
            \"settings\": {
                \"clients\": [],
                \"decryption\": \"none\"
            },
            \"sniffing\": {
                \"enabled\": true,
                \"destOverride\": [\"http\", \"tls\", \"quic\"]
            },
            \"streamSettings\": {
                \"network\": \"raw\",
                \"security\": \"reality\",
                \"realitySettings\": {
                    \"show\": false,
                    \"xver\": $xver_value,
                    \"target\": \"${xray_target}\",
                    \"spiderX\": \"/\",
                    \"shortIds\": [\"\"],
                    \"privateKey\": \"$private_key\",
                    \"serverNames\": [\"${domain:-reality.example.com}\"]
                }
            }
        }
    ]
}${NC}"

    echo
    echo -e "${YELLOW}🔑 Replace the following values:${NC}"
    echo -e "${GRAY}• ${WHITE}clients[]${GRAY} - Add your client configurations with UUIDs${NC}"
    echo -e "${GRAY}• ${WHITE}shortIds${GRAY} - Add your Reality short IDs${NC}"
    if [ "$key_generated" = false ]; then
        echo -e "${GRAY}• ${WHITE}privateKey${GRAY} - Generate with: ${WHITE}docker exec remnanode xray x25519${NC}"
    fi
    if [ -z "$domain" ]; then
        echo -e "${GRAY}• ${WHITE}serverNames${GRAY} - Your actual domain${NC}"
    fi
    echo
    
    echo -e "${CYAN}📌 Important parameters:${NC}"
    if [ "$WEB_SERVER" = "nginx" ]; then
        echo -e "${WHITE}   xver: 1${NC} - proxy_protocol version (Nginx requires xver: 1)"
    else
        echo -e "${WHITE}   xver: 0${NC} - no proxy_protocol (Caddy requires xver: 0)"
    fi
    echo -e "${WHITE}   target: ${xray_target}${NC}"
    echo

    if [ "$key_generated" = false ]; then
        echo -e "${BLUE}🔐 Generate Reality Keys${NC}"
        echo -e "${GRAY}Run: ${WHITE}docker exec remnanode xray x25519${NC}"
        echo -e "${GRAY}Use ${WHITE}PrivateKey${GRAY} in server config, ${WHITE}Password${GRAY} (public key) in client config${NC}"
        echo
    fi

    echo -e "${BLUE}📱 Client Configuration Tips:${NC}"
    echo -e "${GRAY}For client apps (v2rayN, v2rayNG, etc.):${NC}"
    echo -e "${WHITE}• Protocol:${NC} VLESS"
    echo -e "${WHITE}• Security:${NC} Reality"
    echo -e "${WHITE}• Server:${NC} ${domain:-your-domain.com}"
    echo -e "${WHITE}• Port:${NC} 443"
    echo -e "${WHITE}• Flow:${NC} xtls-rprx-vision"
    echo -e "${WHITE}• SNI:${NC} ${domain:-your-domain.com}"
    echo

    echo -e "${BLUE}🔍 Testing Your Setup:${NC}"
    echo -e "${GRAY}1. Check if $server_name is running:${NC}"
    echo -e "${CYAN}   selfsteal status${NC}"
    echo
    echo -e "${GRAY}2. Verify website loads in browser:${NC}"
    echo -e "${CYAN}   https://${domain:-your-domain.com}${NC}"
    echo
    echo -e "${GRAY}3. Test Xray Reality connection:${NC}"
    echo -e "${CYAN}   Use your VPN client with the configuration above${NC}"
    echo

    echo -e "${BLUE}🛠️  Troubleshooting:${NC}"
    echo -e "${GRAY}• ${WHITE}Connection refused:${GRAY} Check if $server_name is running (selfsteal status)${NC}"
    echo -e "${GRAY}• ${WHITE}SSL certificate errors:${GRAY} Verify DNS points to your server${NC}"
    if [ "$WEB_SERVER" = "nginx" ] && [ "$connection_mode" != "tcp" ]; then
        echo -e "${GRAY}• ${WHITE}Reality not working:${GRAY} Check socket exists: ls -la $SOCKET_PATH${NC}"
    else
        echo -e "${GRAY}• ${WHITE}Reality not working:${GRAY} Check port ${port:-9443} is listening${NC}"
    fi
    echo -e "${GRAY}• ${WHITE}Website not loading:${GRAY} Try changing templates (selfsteal template)${NC}"
    echo

    echo -e "${GREEN}💡 Pro Tips:${NC}"
    echo -e "${GRAY}• Use different website templates to avoid detection${NC}"
    echo -e "${GRAY}• Keep your domain's DNS properly configured${NC}"
    echo -e "${GRAY}• Monitor logs regularly for any issues${NC}"
    echo -e "${GRAY}• Update both web server and Xray regularly${NC}"
    echo


    echo -e "${YELLOW}📚 Additional Resources:${NC}"
    echo -e "${GRAY}• Xray Documentation: ${CYAN}https://xtls.github.io/${NC}"
    echo -e "${GRAY}• Reality Protocol Guide: ${CYAN}https://github.com/XTLS/REALITY${NC}"
    echo
}

main_menu() {
    # Auto-check for updates on first run
    check_for_updates_silent
    # Older Nginx installs: renewal wrapper, webroot renewals, reload hook (#59)
    acme_migrate_nginx_install true || true
    
    local server_name

    while true; do
        # Re-evaluated each pass: install from the menu may switch WEB_SERVER.
        if [ "$WEB_SERVER" = "nginx" ]; then
            server_name="Nginx"
        else
            server_name="Caddy"
        fi
        # Fresh host, no flag: the installer will ask, so name both.
        if [ "$WEB_SERVER_EXPLICIT" != true ] && [ ! -f "$APP_DIR/docker-compose.yml" ]; then
            server_name="Caddy / Nginx"
        fi

        clear
        echo -e "${WHITE}🔗 $server_name for Reality Selfsteal${NC}"
        echo -e "${GRAY}Management System v$SCRIPT_VERSION${NC}"
        echo -e "${CYAN}Project: gig.ovh | Author: DigneZzZ${NC}"
        echo -e "${GRAY}$(printf '─%.0s' $(seq 1 40))${NC}"
        echo


        local menu_status="Not installed"
        local status_color="$GRAY"
        local domain=""
        local port=""
        
        if [ -d "$APP_DIR" ]; then
            if [ -f "$APP_DIR/.env" ]; then
                domain=$(grep "SELF_STEAL_DOMAIN=" "$APP_DIR/.env" 2>/dev/null | cut -d'=' -f2)
                port=$(grep "SELF_STEAL_PORT=" "$APP_DIR/.env" 2>/dev/null | cut -d'=' -f2)
            fi
            
            cd "$APP_DIR"
            local container_state=$(docker compose ps --format "{{.State}}" 2>/dev/null | head -1)
            
            case "$container_state" in
                "running")
                    menu_status="Running"
                    status_color="$GREEN"
                    ;;
                "restarting")
                    menu_status="Error (Restarting)"
                    status_color="$YELLOW"
                    ;;
                "exited"|"stopped")
                    menu_status="Stopped"
                    status_color="$RED"
                    ;;
                "paused")
                    menu_status="Paused"
                    status_color="$YELLOW"
                    ;;
                *)
                    if [ -f "$APP_DIR/docker-compose.yml" ]; then
                        menu_status="Not running"
                        status_color="$RED"
                    else
                        menu_status="Not installed"
                        status_color="$GRAY"
                    fi
                    ;;
            esac
        fi
        
        case "$menu_status" in
            "Running")
                echo -e "${status_color}✅ Status: $menu_status${NC}"
                ;;
            "Error (Restarting)")
                echo -e "${status_color}⚠️  Status: $menu_status${NC}"
                ;;
            "Stopped"|"Not running")
                echo -e "${status_color}❌ Status: $menu_status${NC}"
                ;;
            "Paused")
                echo -e "${status_color}⏸️  Status: $menu_status${NC}"
                ;;
            *)
                echo -e "${status_color}📦 Status: $menu_status${NC}"
                ;;
        esac
        
        printf "   ${WHITE}%-10s${NC} ${GRAY}%s${NC}\n" "Server:" "$server_name"
        report_nginx_version
        if [ -n "$domain" ]; then
            printf "   ${WHITE}%-10s${NC} ${GRAY}%s${NC}\n" "Domain:" "$domain"
        fi
        if [ -n "$port" ]; then
            printf "   ${WHITE}%-10s${NC} ${GRAY}%s${NC}\n" "Port:" "$port"
        fi
        # Certificate for the configured domain: issued? for this host? trusted? expiring?
        local ssl_ok=true
        if [ -n "$domain" ] && [ "$menu_status" != "Not installed" ]; then
            print_menu_ssl_line "$domain" || ssl_ok=false
        fi

        if [ "$menu_status" = "Error (Restarting)" ]; then
            echo
            echo -e "${YELLOW}⚠️  Service is experiencing issues!${NC}"
            echo -e "${GRAY}   Recommended: Check logs (option 7) or restart services (option 4)${NC}"
        fi
        
        echo
        echo -e "${WHITE}📋 Available Operations:${NC}"
        echo

        echo -e "${WHITE}🔧 Service Management:${NC}"
        echo -e "   ${WHITE}1)${NC} 🚀 Install $server_name"
        echo -e "   ${WHITE}2)${NC} ▶️  Start services"
        echo -e "   ${WHITE}3)${NC} ⏹️  Stop services"
        echo -e "   ${WHITE}4)${NC} 🔄 Restart services"
        echo -e "   ${WHITE}5)${NC} 📊 Service status"
        echo

        echo -e "${WHITE}🎨 Website Management:${NC}"
        echo -e "   ${WHITE}6)${NC} 🎨 Website templates"
        echo -e "   ${WHITE}7)${NC} 📖 Setup guide & examples"
        echo

        echo -e "${WHITE}📝 Logs & Monitoring:${NC}"
        echo -e "   ${WHITE}8)${NC} 📝 View logs"
        echo -e "   ${WHITE}9)${NC} 📊 Log sizes"
        echo -e "   ${WHITE}10)${NC} 🧹 Clean logs"
        echo -e "   ${WHITE}11)${NC} ✏️  Edit configuration"
        
        # SSL: Nginx renews via acme.sh; Caddy force re-issues its managed cert
        if [ "$WEB_SERVER" = "nginx" ]; then
            echo -e "   ${WHITE}12)${NC} 🔐 Renew SSL certificate"
        else
            echo -e "   ${WHITE}12)${NC} 🔐 Force re-issue SSL certificate"
        fi
        echo

        echo -e "${WHITE}🗑️  Maintenance:${NC}"
        echo -e "   ${WHITE}13)${NC} 🗑️  Uninstall $server_name"
        echo -e "   ${WHITE}14)${NC} 🔄 Check for updates"
        echo
        echo -e "   ${GRAY}0)${NC} ⬅️  Exit"
        echo
        case "$menu_status" in
            "Not installed")
                echo -e "${BLUE}💡 Tip: Start with option 1 to install $server_name${NC}"
                ;;
            "Stopped"|"Not running")
                echo -e "${BLUE}💡 Tip: Use option 2 to start services${NC}"
                ;;
            "Error (Restarting)")
                echo -e "${BLUE}💡 Tip: Check logs (8) to diagnose issues${NC}"
                ;;
            "Running")
                if [ "$ssl_ok" = false ]; then
                    echo -e "${BLUE}💡 Tip: Certificate needs attention — option 5 for details, option 12 to renew/re-issue${NC}"
                else
                    echo -e "${BLUE}💡 Tip: Use option 6 to customize website templates${NC}"
                fi
                ;;
        esac

        read -p "$(echo -e "${WHITE}Select option [0-14]:${NC} ")" choice

        case "$choice" in
            1) install_command; read -p "Press Enter to continue..." ;;
            2) up_command; read -p "Press Enter to continue..." ;;
            3) down_command; read -p "Press Enter to continue..." ;;
            4) restart_command; read -p "Press Enter to continue..." ;;
            5) status_command; read -p "Press Enter to continue..." ;;
            6) template_command ;;
            7) guide_command; read -p "Press Enter to continue..." ;;
            8) logs_command; read -p "Press Enter to continue..." ;;
            9) logs_size_command; read -p "Press Enter to continue..." ;;
            10) clean_logs_command; read -p "Press Enter to continue..." ;;
            11) edit_command; read -p "Press Enter to continue..." ;;
            12)
                # `|| true`: a failed re-issue (rate limit, port 80, DNS) must
                # not let `set -e` kill the menu loop — keep showing the menu.
                renew_ssl_command || true
                read -p "Press Enter to continue..."
                ;;
            13) uninstall_command; read -p "Press Enter to continue..." ;;
            14) update_command; read -p "Press Enter to continue..." ;;
            0) clear; exit 0 ;;
            *) 
                echo -e "${RED}❌ Invalid option!${NC}"
                sleep 1
                ;;
        esac
    done
}

# Auto-detect existing installation if server wasn't specified via command line
# This allows running commands on existing installation without --nginx/--caddy flag
if [ "$COMMAND" != "install" ] && [ "$WEB_SERVER_EXPLICIT" = false ]; then
    detect_existing_installation
fi

# Main execution
case "$COMMAND" in
    install) install_command ;;
    up) up_command ;;
    down) down_command ;;
    restart) restart_command ;;
    status) status_command ;;
    logs) logs_command ;;
    logs-size) logs_size_command ;;
    clean-logs) clean_logs_command ;;
    edit) edit_command ;;
    uninstall) uninstall_command ;;
    template) template_command ;;
    renew-ssl) renew_ssl_command ;;
    reissue-cert|reissue|recert) reissue_cert_command ;;
    guide) guide_command ;;
    menu) main_menu ;;
    update) update_command ;;
    check-update) update_command ;;
    help) show_help ;;
    --version|-v) echo "Selfsteal Management Script v$SCRIPT_VERSION" ;;
    --help|-h) show_help ;;
    "") 
        # For menu mode without explicit server, try to detect existing installation
        if [ "$WEB_SERVER_EXPLICIT" = false ]; then
            detect_existing_installation
        fi
        main_menu 
        ;;
    *) 
        echo -e "${RED}❌ Unknown command: $COMMAND${NC}"
        echo "Use '$APP_NAME --help' for usage information."
        exit 1
        ;;
esac
