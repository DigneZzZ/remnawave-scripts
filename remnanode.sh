#!/usr/bin/env bash
# Version: 4.6.3
set -e
SCRIPT_VERSION="4.6.3"

# Original invocation, captured before any shifting, so a self-update can
# re-exec the new script with exactly the command the user typed.
SCRIPT_ORIGINAL_ARGS=("$@")

# Handle @ prefix for consistency with other scripts
if [ $# -gt 0 ] && [ "$1" = "@" ]; then
    shift
fi

# Parse command line arguments
COMMAND=""
if [ $# -gt 0 ]; then
    COMMAND="$1"
    shift
fi

# ============================================
# Script delivery
#
# raw.githubusercontent.com is unreachable on a good share of the networks these
# servers live on (blocked, DNS-poisoned or rate-limited), so every download
# walks a mirror list and takes the first source that returns something which
# actually parses as this script. jsDelivr serves the same git ref from several
# independent CDNs; it is only a fallback because a branch ref can be cached
# there for up to ~12h, while raw.githubusercontent is always current.
# ============================================
SCRIPT_REPO="DigneZzZ/remnawave-scripts"
SCRIPT_REF="main"
SCRIPT_FILE="remnanode.sh"
SCRIPT_URL="https://raw.githubusercontent.com/${SCRIPT_REPO}/${SCRIPT_REF}/${SCRIPT_FILE}"
SCRIPT_URL_OVERRIDDEN="false"   # set by --source
SCRIPT_SOURCE_USED=""           # mirror the last successful download came from

# ============================================
# Force mode variables (for non-interactive installation)
# --force skips ALL prompts EXCEPT secret-key input
# ============================================
FORCE_MODE="false"
FORCE_SECRET_KEY=""       # If empty in force mode → will ask interactively
FORCE_NODE_PORT=""        # If empty in force mode → uses default 3000
FORCE_XTLS_PORT=""        # If empty in force mode → uses default 61000
FORCE_INSTALL_XRAY=""     # If empty in force mode → skip xray installation

# ============================================
# Image tag override (--tag)
# Installs a specific remnawave/node version instead of `latest`, e.g.
# `--tag 2.8.0` to stay on the 2.x line while the panel is not updated yet.
# Only exact versions exist upstream (no floating `2`/`3` tag).
# ============================================
NODE_IMAGE_TAG=""

# ============================================
# Auto-restart variables
# ============================================
AUTORESTART_SUBCOMMAND=""
AUTORESTART_HOUR=""
AUTORESTART_MINUTE=""
AUTORESTART_SCHEDULE=""

# Per-command options (up/restart: -n/--no-logs, logs: -n/--no-follow) are
# collected here and forwarded to the command; `<cmd> --help` is deferred until
# the functions below are defined.
COMMAND_ARGS=()
SHOW_COMMAND_HELP="false"

while [[ $# -gt 0 ]]; do
    key="$1"
    
    case $key in
        --force|-f)
            if [[ "$COMMAND" == "install" ]]; then
                FORCE_MODE="true"
            else
                echo "Error: --force parameter is only allowed with 'install' command."
                exit 1
            fi
            shift
        ;;
        --secret-key|--secret|--key)
            if [[ "$COMMAND" == "install" ]]; then
                if [[ -n "$2" && ! "$2" =~ ^-- ]]; then
                    FORCE_SECRET_KEY="$2"
                    shift 2
                else
                    # Try to extract value from --secret-key=VALUE format
                    if [[ "$1" =~ ^--[^=]+=(.+)$ ]]; then
                        FORCE_SECRET_KEY="${BASH_REMATCH[1]}"
                        shift
                    else
                        echo "Error: --secret-key requires a value."
                        exit 1
                    fi
                fi
            else
                echo "Error: --secret-key parameter is only allowed with 'install' command."
                exit 1
            fi
        ;;
        --secret-key=*|--secret=*|--key=*)
            if [[ "$COMMAND" == "install" ]]; then
                FORCE_SECRET_KEY="${1#*=}"
                shift
            else
                echo "Error: --secret-key parameter is only allowed with 'install' command."
                exit 1
            fi
        ;;
        --port)
            if [[ "$COMMAND" == "install" ]]; then
                FORCE_NODE_PORT="$2"
                shift 2
            else
                echo "Error: --port parameter is only allowed with 'install' command."
                exit 1
            fi
        ;;
        --port=*)
            if [[ "$COMMAND" == "install" ]]; then
                FORCE_NODE_PORT="${1#*=}"
                shift
            else
                echo "Error: --port parameter is only allowed with 'install' command."
                exit 1
            fi
        ;;
        --xtls-port)
            if [[ "$COMMAND" == "install" ]]; then
                FORCE_XTLS_PORT="$2"
                shift 2
            else
                echo "Error: --xtls-port parameter is only allowed with 'install' command."
                exit 1
            fi
        ;;
        --xtls-port=*)
            if [[ "$COMMAND" == "install" ]]; then
                FORCE_XTLS_PORT="${1#*=}"
                shift
            else
                echo "Error: --xtls-port parameter is only allowed with 'install' command."
                exit 1
            fi
        ;;
        --xray)
            if [[ "$COMMAND" == "install" ]]; then
                FORCE_INSTALL_XRAY="true"
            else
                echo "Error: --xray parameter is only allowed with 'install' command."
                exit 1
            fi
            shift
        ;;
        --no-xray)
            if [[ "$COMMAND" == "install" ]]; then
                FORCE_INSTALL_XRAY="false"
            else
                echo "Error: --no-xray parameter is only allowed with 'install' command."
                exit 1
            fi
            shift
        ;;
        --name)
            if [[ "$COMMAND" == "install" || "$COMMAND" == "install-script" ]]; then
                APP_NAME="$2"
                shift # past argument
            else
                echo "Error: --name parameter is only allowed with 'install' or 'install-script' commands."
                exit 1
            fi
            shift # past value
        ;;
        --dev)
            if [[ "$COMMAND" == "install" ]]; then
                USE_DEV_BRANCH="true"
            else
                echo "Error: --dev parameter is only allowed with 'install' command."
                exit 1
            fi
            shift # past argument
        ;;
        --tag|--version|--node-version)
            if [[ "$COMMAND" == "install" || "$COMMAND" == "update" ]]; then
                if [[ -n "$2" && ! "$2" =~ ^-- ]]; then
                    NODE_IMAGE_TAG="$2"
                    shift 2
                else
                    echo "Error: --tag requires a value (e.g. --tag 3.4.1)."
                    exit 1
                fi
            else
                echo "Error: --tag parameter is only allowed with 'install' or 'update' commands."
                exit 1
            fi
        ;;
        --tag=*|--version=*|--node-version=*)
            if [[ "$COMMAND" == "install" || "$COMMAND" == "update" ]]; then
                NODE_IMAGE_TAG="${1#*=}"
                if [ -z "$NODE_IMAGE_TAG" ]; then
                    echo "Error: --tag requires a value (e.g. --tag=3.4.1)."
                    exit 1
                fi
                shift
            else
                echo "Error: --tag parameter is only allowed with 'install' or 'update' commands."
                exit 1
            fi
        ;;
        --source)
            if [[ "$COMMAND" == "install-script" ]]; then
                if [[ -n "$2" && "$2" =~ remnanode\.sh$ ]]; then
                    SCRIPT_URL="$2"
                    SCRIPT_URL_OVERRIDDEN="true"
                    shift 2
                else
                    echo "Error: --source parameter must be a URL to a remnanode.sh file."
                    exit 1
                fi
            else
                echo "Error: --source parameter is only allowed with 'install-script' command."
                exit 1
            fi
        ;;
        --help|-h)
            SHOW_COMMAND_HELP="true"
            shift
        ;;
        -n|--no-logs|--no-follow)
            if [[ "$COMMAND" == "up" || "$COMMAND" == "restart" || "$COMMAND" == "logs" ]]; then
                COMMAND_ARGS+=("$1")
            else
                echo "Error: $1 is only allowed with 'up', 'restart' or 'logs' commands."
                exit 1
            fi
            shift
        ;;
        enable|disable|status|test)
            if [[ "$COMMAND" == "auto-restart" ]]; then
                AUTORESTART_SUBCOMMAND="$1"
            else
                echo "Unknown argument: $key"
                exit 1
            fi
            shift
        ;;
        --hour=*)
            if [[ "$COMMAND" == "auto-restart" ]]; then
                AUTORESTART_HOUR="${1#*=}"
            else
                echo "Error: --hour parameter is only allowed with 'auto-restart' command."
                exit 1
            fi
            shift
        ;;
        --hour)
            if [[ "$COMMAND" == "auto-restart" ]]; then
                AUTORESTART_HOUR="$2"
                shift 2
            else
                echo "Error: --hour parameter is only allowed with 'auto-restart' command."
                exit 1
            fi
        ;;
        --minute=*)
            if [[ "$COMMAND" == "auto-restart" ]]; then
                AUTORESTART_MINUTE="${1#*=}"
            else
                echo "Error: --minute parameter is only allowed with 'auto-restart' command."
                exit 1
            fi
            shift
        ;;
        --minute)
            if [[ "$COMMAND" == "auto-restart" ]]; then
                AUTORESTART_MINUTE="$2"
                shift 2
            else
                echo "Error: --minute parameter is only allowed with 'auto-restart' command."
                exit 1
            fi
        ;;
        --schedule=*)
            if [[ "$COMMAND" == "auto-restart" ]]; then
                AUTORESTART_SCHEDULE="${1#*=}"
            else
                echo "Error: --schedule parameter is only allowed with 'auto-restart' command."
                exit 1
            fi
            shift
        ;;
        --schedule)
            if [[ "$COMMAND" == "auto-restart" ]]; then
                AUTORESTART_SCHEDULE="$2"
                shift 2
            else
                echo "Error: --schedule parameter is only allowed with 'auto-restart' command."
                exit 1
            fi
        ;;
        *)
            echo "Unknown argument: $key"
            exit 1
        ;;
    esac
done

# The public IP is resolved lazily by resolve_node_ip, only by the commands
# that display it: a lookup at startup made every command wait on (or, under
# set -e, die silently with) an unreachable ifconfig.io.
NODE_IP=""

if [[ "$COMMAND" == "install" || "$COMMAND" == "install-script" ]] && [ -z "$APP_NAME" ]; then
    APP_NAME="remnanode"
fi
# Set script name if APP_NAME is not set
if [ -z "$APP_NAME" ]; then
    SCRIPT_NAME=$(basename "$0")
    APP_NAME="${SCRIPT_NAME%.*}"
fi

INSTALL_DIR="/opt"
APP_DIR="$INSTALL_DIR/$APP_NAME"
DATA_DIR="/var/lib/$APP_NAME"
LOG_DIR="/var/log/$APP_NAME"
COMPOSE_FILE="$APP_DIR/docker-compose.yml"
ENV_FILE="$APP_DIR/.env"
XRAY_FILE="$DATA_DIR/xray"
GEOIP_FILE="$DATA_DIR/geoip.dat"
GEOSITE_FILE="$DATA_DIR/geosite.dat"

# Default internal port (XTLS_API only, other internal ports now use unix sockets)
# Legacy: remnawave/node dropped XTLS_API_PORT from its config schema in 2.8.0 and
# replaced it with XTLS_API_SOCKET_PATH (an abstract unix socket generated at
# container start by /etc/s6-overlay/scripts/init-env.sh). The value is still
# written to .env for anyone pinned to <= 2.7.x, but it must never block an install.
DEFAULT_XTLS_API_PORT=61000

# --- Node <-> panel version coupling -----------------------------------------
# node 3.3.0 .. 3.3.2 install an SNICallback that rejects every TLS handshake
# whose SNI != deriveSni(caCert, jwtPublicKey) (node: src/main.ts ->
# makeSniVerifier, plus requestCert/rejectUnauthorized). The matching
# client-side helper exists in the panel only from backend 3.3.0 on
# (src/common/utils/certs/generate-servername.util.ts, used by axios.service.ts).
#
#   node 3.3.x     +  panel <  3.3.0  ->  every request dies with "unknown sni"
#   node <  3.3.0  +  panel >= 3.3.0  ->  fine (old node ignores the servername)
#
# node 3.4.0 put that whole path behind a new SNI_VERIFICATION env var which
# defaults to "false" (node commit 84a79955), so from 3.4.0 on the listener is
# back to the plain key/cert/ca of the 3.2.x line and talks to any panel again.
# The gate below therefore only covers the 3.3.x window.
NODE_SNI_MIN_VERSION="3.3.0"    # first node release that enforces the derived SNI
NODE_SNI_OPTIONAL_VERSION="3.4.0"  # first node release where it is opt-in (off by default)
PANEL_COMPAT_ACK_FILE="$APP_DIR/.panel-compat-ack"

# Deprecated ports (removed in v2.5.0+ of remnawave/node)
# SUPERVISORD_PORT and INTERNAL_REST_PORT are no longer needed
# They now use unix sockets: /run/supervisord.sock and /run/remnawave-internal.sock

# Color definitions
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
PURPLE='\033[0;35m'
CYAN='\033[0;36m'
WHITE='\033[1;37m'
GRAY='\033[0;37m'
NC='\033[0m' # No Color

colorized_echo() {
    local color=$1
    local text=$2
    local style=${3:-0}  # Default style is normal

    case $color in
        "red") printf "\e[${style};91m${text}\e[0m\n" ;;
        "green") printf "\e[${style};92m${text}\e[0m\n" ;;
        "yellow") printf "\e[${style};93m${text}\e[0m\n" ;;
        "blue") printf "\e[${style};94m${text}\e[0m\n" ;;
        "magenta") printf "\e[${style};95m${text}\e[0m\n" ;;
        "cyan") printf "\e[${style};96m${text}\e[0m\n" ;;
        *) echo "${text}" ;;
    esac
}

# Resolve the public IP once, on demand. Bounded by --max-time and never fatal
# under set -e: a dead lookup service shows "unknown" instead of hanging or
# killing the command. Anything that does not look like an address (an HTML
# error page, a captive portal) is discarded.
resolve_node_ip() {
    [ -n "$NODE_IP" ] && return 0
    local family candidate
    for family in -4 -6; do
        candidate=$(curl -s "$family" --connect-timeout 3 --max-time 5 ifconfig.io 2>/dev/null || true)
        candidate=$(printf '%s' "$candidate" | tr -d '[:space:]')
        if [[ "$candidate" =~ ^[0-9A-Fa-f.:]+$ ]] && [[ "$candidate" == *[.:]* ]]; then
            NODE_IP="$candidate"
            return 0
        fi
    done
    NODE_IP="unknown"
    return 0
}

# .env holds SECRET_KEY: create it (and its backups) owner-only before any
# content is written, and tighten files left world-readable by older versions.
prepare_secret_file() {
    ( umask 077; : > "$1" ) && chmod 600 "$1"
}

secure_env_files() {
    local f
    for f in "$ENV_FILE" "$ENV_FILE".backup.*; do
        [ -f "$f" ] && chmod 600 "$f" 2>/dev/null
    done
    return 0
}

check_running_as_root() {
    if [ "$(id -u)" != "0" ]; then
        colorized_echo red "This command must be run as root."
        exit 1
    fi
}


check_system_requirements() {
    local errors=0
    
    # Проверяем свободное место (минимум 1GB)
    local available_space=$(df / | awk 'NR==2 {print $4}')
    if [ "$available_space" -lt 1048576 ]; then  # 1GB в KB
        colorized_echo red "Error: Insufficient disk space. At least 1GB required."
        errors=$((errors + 1))
    fi
    
    # Проверяем RAM (минимум 512MB)
    local available_ram=$(free -m | awk 'NR==2{print $7}')
    if [ "$available_ram" -lt 256 ]; then
        colorized_echo yellow "Warning: Low available RAM (${available_ram}MB). Performance may be affected."
    fi
    
    # Проверяем архитектуру
    if ! identify_the_operating_system_and_architecture 2>/dev/null; then
        colorized_echo red "Error: Unsupported system architecture."
        errors=$((errors + 1))
    fi
    
    return $errors
}

detect_os() {
    if [ -f /etc/lsb-release ]; then
        OS=$(lsb_release -si)
    elif [ -f /etc/os-release ]; then
        OS=$(awk -F= '/^NAME/{print $2}' /etc/os-release | tr -d '"')
        if [[ "$OS" == "Amazon Linux" ]]; then
            OS="Amazon"
        fi
    elif [ -f /etc/redhat-release ]; then
        OS=$(cat /etc/redhat-release | awk '{print $1}')
    elif [ -f /etc/arch-release ]; then
        OS="Arch"
    else
        colorized_echo red "Unsupported operating system"
        exit 1
    fi
}

detect_and_update_package_manager() {
    colorized_echo blue "Updating package manager"
    if [[ "$OS" == "Ubuntu"* ]] || [[ "$OS" == "Debian"* ]]; then
        PKG_MANAGER="apt-get"
        $PKG_MANAGER update -qq >/dev/null 2>&1
    elif [[ "$OS" == "CentOS"* ]] || [[ "$OS" == "AlmaLinux"* ]] || [[ "$OS" == "Amazon"* ]]; then
        PKG_MANAGER="yum"
        $PKG_MANAGER update -y -q >/dev/null 2>&1
        if [[ "$OS" != "Amazon" ]]; then
            $PKG_MANAGER install -y -q epel-release >/dev/null 2>&1
        fi
    elif [[ "$OS" == "Fedora"* ]]; then
        PKG_MANAGER="dnf"
        $PKG_MANAGER update -q -y >/dev/null 2>&1
    elif [[ "$OS" == "Arch"* ]]; then
        PKG_MANAGER="pacman"
        $PKG_MANAGER -Sy --noconfirm --quiet >/dev/null 2>&1
    elif [[ "$OS" == "openSUSE"* ]]; then
        PKG_MANAGER="zypper"
        $PKG_MANAGER refresh --quiet >/dev/null 2>&1
    else
        colorized_echo red "Unsupported operating system"
        exit 1
    fi
}

detect_compose() {
    if docker compose >/dev/null 2>&1; then
        COMPOSE='docker compose'
    elif docker-compose >/dev/null 2>&1; then
        COMPOSE='docker-compose'
    else
        if [[ "$OS" == "Amazon"* ]]; then
            colorized_echo blue "Docker Compose plugin not found. Attempting manual installation..."
            mkdir -p /usr/libexec/docker/cli-plugins
            curl -SL "https://github.com/docker/compose/releases/latest/download/docker-compose-$(uname -s)-$(uname -m)" -o /usr/libexec/docker/cli-plugins/docker-compose >/dev/null 2>&1
            chmod +x /usr/libexec/docker/cli-plugins/docker-compose
            if docker compose >/dev/null 2>&1; then
                COMPOSE='docker compose'
                colorized_echo green "Docker Compose plugin installed successfully"
            else
                colorized_echo red "Failed to install Docker Compose plugin. Please check your setup."
                exit 1
            fi
        else
            colorized_echo red "docker compose not found"
            exit 1
        fi
    fi
}

install_package() {
    if [ -z "$PKG_MANAGER" ]; then
        detect_and_update_package_manager
    fi

    PACKAGE=$1
    colorized_echo blue "Installing $PACKAGE"
    if [[ "$OS" == "Ubuntu"* ]] || [[ "$OS" == "Debian"* ]]; then
        $PKG_MANAGER -y -qq install "$PACKAGE" >/dev/null 2>&1
    elif [[ "$OS" == "CentOS"* ]] || [[ "$OS" == "AlmaLinux"* ]] || [[ "$OS" == "Amazon"* ]]; then
        $PKG_MANAGER install -y -q "$PACKAGE" >/dev/null 2>&1
    elif [[ "$OS" == "Fedora"* ]]; then
        $PKG_MANAGER install -y -q "$PACKAGE" >/dev/null 2>&1
    elif [[ "$OS" == "Arch"* ]]; then
        $PKG_MANAGER -S --noconfirm --quiet "$PACKAGE" >/dev/null 2>&1
    elif [[ "$OS" == "openSUSE"* ]]; then
        $PKG_MANAGER --quiet install -y "$PACKAGE" >/dev/null 2>&1
    else
        colorized_echo red "Unsupported operating system"
        exit 1
    fi
}

install_docker() {
    colorized_echo blue "Installing Docker"
    if [[ "$OS" == "Amazon"* ]]; then
        amazon-linux-extras enable docker >/dev/null 2>&1
        yum install -y docker >/dev/null 2>&1
        systemctl start docker
        systemctl enable docker
        colorized_echo green "Docker installed successfully on Amazon Linux"
    else
        curl -fsSL https://get.docker.com | sh
        colorized_echo green "Docker installed successfully"
    fi
}

install_remnanode_script() {
    colorized_echo blue "Installing remnanode script v$SCRIPT_VERSION"
    TARGET_PATH="/usr/local/bin/$APP_NAME"

    [ -d /usr/local/bin ] || mkdir -p /usr/local/bin

    # Download to a temp file and validate before touching $TARGET_PATH: a
    # half-transferred file or a captive-portal page must never replace a
    # working CLI. Falls through the mirror list (GitHub raw, then jsDelivr).
    local tmp
    tmp=$(mktemp "${TMPDIR:-/tmp}/${APP_NAME}.inst.XXXXXX") || {
        colorized_echo red "Failed to create temporary file"
        exit 1
    }

    if ! fetch_script_file "$tmp"; then
        rm -f "$tmp"
        colorized_echo yellow "⚠️  Could not download the script from any mirror"
        # Fall back to the copy we are executing right now — it is by definition
        # a valid script of this exact version.
        if [ -f "${BASH_SOURCE[0]}" ] && install -m 755 "${BASH_SOURCE[0]}" "$TARGET_PATH" 2>/dev/null; then
            colorized_echo green "Remnanode script v$SCRIPT_VERSION installed from the local copy at $TARGET_PATH"
            return 0
        fi
        colorized_echo red "Failed to install remnanode script at $TARGET_PATH"
        exit 1
    fi

    if ! install -m 755 "$tmp" "$TARGET_PATH"; then
        rm -f "$tmp"
        colorized_echo red "Failed to install remnanode script at $TARGET_PATH"
        exit 1
    fi
    rm -f "$tmp"
    colorized_echo blue "Fetched remnanode script from $SCRIPT_SOURCE_USED"

    # Получаем версию установленного скрипта
    local installed_version=$(grep "^SCRIPT_VERSION=" "$TARGET_PATH" 2>/dev/null | head -1 | cut -d'"' -f2)
    if [ -n "$installed_version" ]; then
        colorized_echo green "Remnanode script v$installed_version installed successfully at $TARGET_PATH"
    else
        colorized_echo green "Remnanode script installed successfully at $TARGET_PATH"
    fi
}

# Улучшенная функция проверки доступности портов
validate_port() {
    local port="$1"
    
    # Проверяем диапазон портов
    if [[ ! "$port" =~ ^[0-9]+$ ]] || [ "$port" -lt 1 ] || [ "$port" -gt 65535 ]; then
        return 1
    fi
    
    # Проверяем, что порт не зарезервирован системой
    if [ "$port" -lt 1024 ] && [ "$(id -u)" != "0" ]; then
        colorized_echo yellow "Warning: Port $port requires root privileges"
    fi
    
    return 0
}

# Улучшенная функция получения занятых портов с fallback
get_occupied_ports() {
    local ports=""
    
    if command -v ss &>/dev/null; then
        ports=$(ss -tuln 2>/dev/null | awk 'NR>1 {print $5}' | grep -Eo '[0-9]+$' | sort -n | uniq)
    elif command -v netstat &>/dev/null; then
        ports=$(netstat -tuln 2>/dev/null | awk 'NR>2 {print $4}' | grep -Eo '[0-9]+$' | sort -n | uniq)
    else
        colorized_echo yellow "Neither ss nor netstat found. Installing net-tools..."
        detect_os
        if install_package net-tools; then
            if command -v netstat &>/dev/null; then
                ports=$(netstat -tuln 2>/dev/null | awk 'NR>2 {print $4}' | grep -Eo '[0-9]+$' | sort -n | uniq)
            fi
        else
            colorized_echo yellow "Could not install net-tools. Skipping port conflict check."
            return 1
        fi
    fi
    
    OCCUPIED_PORTS="$ports"
    return 0
}
is_port_occupied() {
    if echo "$OCCUPIED_PORTS" | grep -q -w "$1"; then
        return 0
    else
        return 1
    fi
}

# ============================================
# DEPRECATED: Port group functions removed in v4.0.0
# Node v2.5.0+ uses unix sockets for internal communication
# Only XTLS_API_PORT is still configurable
# ============================================

install_latest_xray_core() {
    identify_the_operating_system_and_architecture
    mkdir -p "$DATA_DIR"
    
    # Fetch the newest release INCLUDING pre-releases.
    # GitHub's /releases/latest endpoint returns only the newest *stable* release, but
    # the current node build requires the pre-release Xray-core. The /releases list is
    # ordered newest-first and includes pre-releases, so we take its first entry.
    local release_json
    release_json=$(curl -s "https://api.github.com/repos/XTLS/Xray-core/releases?per_page=1") || true
    latest_release=$(echo "$release_json" | grep -oP '"tag_name":\s*"\K(.*?)(?=")' | head -n1) || true
    local is_prerelease
    is_prerelease=$(echo "$release_json" | grep -oP '"prerelease":\s*\K(true|false)' | head -n1) || true

    if [ -z "$latest_release" ]; then
        colorized_echo red "Failed to fetch latest Xray-core version."
        exit 1
    fi

    if [ "$is_prerelease" = "true" ]; then
        colorized_echo yellow "⚠️  Newest Xray-core is a pre-release: ${latest_release}"
    fi
    
    if ! dpkg -s unzip >/dev/null 2>&1; then
        colorized_echo blue "Installing unzip..."
        detect_os
        install_package unzip
    fi

    if ! install_xray_release "$latest_release"; then
        colorized_echo red "Error: Failed to install Xray-core ${latest_release}."
        exit 1
    fi
}

# ============================================
# Safe Xray-core replacement
#
# The release archive is downloaded into a private temp dir (explicit output
# path, so a stale zip in $DATA_DIR can never be extracted instead), checked
# against the SHA2-256 line of the release's .dgst file, extracted there and
# test-run. Only a binary that runs replaces $XRAY_FILE; the previous one is
# kept as xray.bak and restored if the swapped-in binary does not start.
# On any failure the live files are left untouched and 1 is returned.
# ============================================
file_sha256() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | awk '{print $1}'
    else
        shasum -a 256 "$1" | awk '{print $1}'
    fi
}

# Put xray.bak back (or remove a binary that had no predecessor).
restore_xray_backup() {
    if [ -f "$XRAY_FILE.bak" ]; then
        cp -p "$XRAY_FILE.bak" "$XRAY_FILE.new" && mv -f "$XRAY_FILE.new" "$XRAY_FILE"
    else
        rm -f "$XRAY_FILE"
    fi
}

# Body of install_xray_release; runs in a `|| rc=$?` context, so every step
# checks its own status instead of relying on set -e.
stage_and_swap_xray() {
    local version="$1" work="$2"
    local zip_name="Xray-linux-${ARCH}.zip"
    local url="https://github.com/XTLS/Xray-core/releases/download/${version}/${zip_name}"
    local zip="$work/$zip_name" extract="$work/extract"
    local expected="" actual new_version had_previous=false

    colorized_echo blue "📥 Downloading Xray-core ${version}..."
    if ! curl -fsSL --retry 2 --connect-timeout 15 --max-time 600 -o "$zip" "$url"; then
        colorized_echo red "❌ Download failed: $url"
        return 1
    fi

    if curl -fsSL --retry 2 --connect-timeout 15 --max-time 60 -o "$zip.dgst" "$url.dgst" 2>/dev/null; then
        expected=$(sed -n 's/^SHA2-256=[[:space:]]*\([0-9A-Fa-f]\{64\}\).*/\1/p' "$zip.dgst" | head -n1 | tr 'A-F' 'a-f')
        # The .dgst exists but has no usable SHA2-256 line: fail closed rather
        # than silently skipping verification. (A missing .dgst — 404 — only warns.)
        if [ -z "$expected" ]; then
            colorized_echo red "❌ $zip_name.dgst was downloaded but contains no SHA2-256 checksum; not installing."
            return 1
        fi
    fi
    if [ -n "$expected" ]; then
        actual=$(file_sha256 "$zip" | tr 'A-F' 'a-f')
        if [ "$actual" != "$expected" ]; then
            colorized_echo red "❌ SHA-256 mismatch for $zip_name — the download is corrupted or was tampered with."
            colorized_echo red "   expected: $expected"
            colorized_echo red "   actual:   ${actual:-<none>}"
            return 1
        fi
        colorized_echo green "✅ SHA-256 checksum verified"
    else
        colorized_echo yellow "⚠️  No checksum (.dgst) available for this release — integrity not verified"
    fi

    mkdir -p "$extract"
    if ! unzip -q -o "$zip" -d "$extract" >/dev/null 2>&1 || [ ! -f "$extract/xray" ]; then
        colorized_echo red "❌ Failed to extract xray from $zip_name"
        return 1
    fi
    chmod +x "$extract/xray"

    # Check the binary's own exit status, not that of a pipeline after it.
    if ! new_version=$("$extract/xray" version 2>/dev/null); then
        colorized_echo red "❌ The downloaded Xray-core does not run on this system; the current one is kept."
        return 1
    fi
    new_version=$(printf '%s\n' "$new_version" | head -n1 | awk '{print $2}')

    mkdir -p "$DATA_DIR" || return 1
    if [ -f "$XRAY_FILE" ]; then
        had_previous=true
        # Reinstalling the same version must not overwrite the last known-good
        # different build in xray.bak with an identical copy.
        local current_version=""
        current_version=$("$XRAY_FILE" version 2>/dev/null | head -n1 | awk '{print $2}') || current_version=""
        if [ -f "$XRAY_FILE.bak" ] && [ -n "$new_version" ] && [ "$current_version" = "$new_version" ]; then
            colorized_echo gray "   Same version already installed; keeping the existing $XRAY_FILE.bak"
        else
            cp -p "$XRAY_FILE" "$XRAY_FILE.bak" || return 1
        fi
    else
        rm -f "$XRAY_FILE.bak"
    fi

    # Stage next to the target so the final mv is an atomic rename.
    if ! { cp "$extract/xray" "$XRAY_FILE.new" && chmod 755 "$XRAY_FILE.new" && mv -f "$XRAY_FILE.new" "$XRAY_FILE"; }; then
        rm -f "$XRAY_FILE.new"
        colorized_echo red "❌ Failed to install $XRAY_FILE"
        restore_xray_backup
        return 1
    fi
    if ! "$XRAY_FILE" version >/dev/null 2>&1; then
        colorized_echo red "❌ Installed Xray-core failed to start; restoring the previous binary."
        restore_xray_backup
        return 1
    fi

    local geo target
    for geo in geoip.dat geosite.dat; do
        [ -f "$extract/$geo" ] || continue
        target="$DATA_DIR/$geo"
        if ! { cp "$extract/$geo" "$target.new" && mv -f "$target.new" "$target"; }; then
            rm -f "$target.new"
            colorized_echo yellow "⚠️  Could not update $target"
        fi
    done

    XRAY_INSTALLED_VERSION="$new_version"
    colorized_echo green "✅ Xray-core ${new_version:-$version} installed at $XRAY_FILE"
    if [ "$had_previous" = true ]; then
        colorized_echo gray "   Previous binary kept at $XRAY_FILE.bak"
    fi
    return 0
}

install_xray_release() {
    local version="$1" work rc=0
    XRAY_INSTALLED_VERSION=""
    work=$(mktemp -d "${TMPDIR:-/tmp}/remnanode-xray.XXXXXX") || return 1
    # Keep whatever INT/TERM traps the caller had and put them back afterwards.
    local saved_traps
    saved_traps=$(trap -p INT TERM)
    # shellcheck disable=SC2064  # expand $work now: it is local to this call
    trap "rm -rf '$work'; exit 130" INT TERM
    stage_and_swap_xray "$version" "$work" || rc=$?
    trap - INT TERM
    [ -n "$saved_traps" ] && eval "$saved_traps"
    rm -rf "$work"
    return "$rc"
}

setup_log_rotation() {
    check_running_as_root

    # Check if the log directory exists
    if [ ! -d "$LOG_DIR" ]; then
        colorized_echo blue "Creating directory $LOG_DIR"
        mkdir -p "$LOG_DIR"
    else
        colorized_echo green "Directory $LOG_DIR already exists"
    fi

    # Migration: move existing log files from old location (/var/lib -> /var/log)
    local OLD_LOG_DIR="/var/lib/$APP_NAME"
    if ls "$OLD_LOG_DIR"/*.log 1>/dev/null 2>&1; then
        mv "$OLD_LOG_DIR"/*.log "$LOG_DIR/"
        colorized_echo blue "Migrated log files from $OLD_LOG_DIR to $LOG_DIR"
    fi

    # Check if logrotate is installed
    if ! command -v logrotate &> /dev/null; then
        colorized_echo blue "Installing logrotate"
        detect_os
        install_package logrotate
    else
        colorized_echo green "Logrotate is already installed"
    fi

    # Check if logrotate config already exists
    LOGROTATE_CONFIG="/etc/logrotate.d/remnanode"

    # Migration: update old logrotate config path (/var/lib -> /var/log)
    if [ -f "$LOGROTATE_CONFIG" ] && grep -q "$OLD_LOG_DIR" "$LOGROTATE_CONFIG"; then
        sed -i "s|$OLD_LOG_DIR|$LOG_DIR|g" "$LOGROTATE_CONFIG"
        colorized_echo blue "Migrated logrotate config: $OLD_LOG_DIR -> $LOG_DIR"
    fi

    if [ -f "$LOGROTATE_CONFIG" ]; then
        colorized_echo yellow "Logrotate configuration already exists at $LOGROTATE_CONFIG"
        read -p "Do you want to overwrite it? (y/n): " -r overwrite
        if [[ ! $overwrite =~ ^[Yy]$ ]]; then
            colorized_echo yellow "Keeping existing logrotate configuration"
            return
        fi
    fi

    # Create logrotate configuration
    colorized_echo blue "Creating logrotate configuration at $LOGROTATE_CONFIG"
    cat > "$LOGROTATE_CONFIG" <<EOL
$LOG_DIR/*.log {
    size 50M
    rotate 5
    compress
    missingok
    notifempty
    copytruncate
}
EOL

    chmod 644 "$LOGROTATE_CONFIG"
    
    # Test logrotate configuration
    colorized_echo blue "Testing logrotate configuration"
    if logrotate -d "$LOGROTATE_CONFIG" &> /dev/null; then
        colorized_echo green "Logrotate configuration test successful"
        
        # Ask if user wants to run logrotate now
        read -p "Do you want to run logrotate now? (y/n): " -r run_now
        if [[ $run_now =~ ^[Yy]$ ]]; then
            colorized_echo blue "Running logrotate"
            if logrotate -vf "$LOGROTATE_CONFIG"; then
                colorized_echo green "Logrotate executed successfully"
            else
                colorized_echo red "Error running logrotate"
            fi
        fi
    else
        colorized_echo red "Logrotate configuration test failed"
        logrotate -d "$LOGROTATE_CONFIG"
    fi
    
    # Update docker-compose.yml to mount logs directory
    if [ -f "$COMPOSE_FILE" ]; then
        colorized_echo blue "Updating docker-compose.yml to mount logs directory"
        

        colorized_echo blue "Creating backup of docker-compose.yml..."
        backup_file=$(create_backup "$COMPOSE_FILE")
        if [ $? -eq 0 ]; then
            colorized_echo green "Backup created: $backup_file"
        else
            colorized_echo red "Failed to create backup"
            return
        fi

        # Migration: /var/lib/$APP_NAME -> /var/log/$APP_NAME for log volumes
        # Migrate active volume line
        if grep -q "$OLD_LOG_DIR:$OLD_LOG_DIR" "$COMPOSE_FILE" 2>/dev/null; then
            sed -i "s|$OLD_LOG_DIR:$OLD_LOG_DIR|$LOG_DIR:$LOG_DIR|g" "$COMPOSE_FILE"
            colorized_echo blue "Migrated volume: $OLD_LOG_DIR -> $LOG_DIR"
        fi

        # Migrate commented volume line (handles "# - path" and "#   - path")
        if grep -q "#.*- $OLD_LOG_DIR:$OLD_LOG_DIR" "$COMPOSE_FILE" 2>/dev/null; then
            sed -i "s|#\(.*- \)$OLD_LOG_DIR:$OLD_LOG_DIR|#\1$LOG_DIR:$LOG_DIR|g" "$COMPOSE_FILE"
            colorized_echo blue "Migrated commented volume: $OLD_LOG_DIR -> $LOG_DIR"
        fi

        # Add the logs mount to the remnawave/node service only (an existing
        # one is replaced, not duplicated; a "# volumes:" key is uncommented).
        local logs_add logs_drop
        logs_add=$(mktemp) && logs_drop=$(mktemp) || { colorized_echo red "mktemp failed"; return; }
        echo "$LOG_DIR:$LOG_DIR" > "$logs_add"
        echo "$LOG_DIR:$LOG_DIR" > "$logs_drop"
        if node_compose_edit_volumes "$COMPOSE_FILE" "$logs_add" "$logs_drop"; then
            colorized_echo green "Logs volume mounted in the node service"
        else
            colorized_echo red "No service with the remnawave/node image found in $COMPOSE_FILE"
            rm -f "$logs_add" "$logs_drop"
            return
        fi
        rm -f "$logs_add" "$logs_drop"

        colorized_echo blue "Validating docker-compose.yml..."
        if validate_compose_file "$COMPOSE_FILE"; then
            colorized_echo green "Docker-compose.yml validation successful"
            cleanup_old_backups "$COMPOSE_FILE"

            if is_remnanode_up; then
                read -p "Do you want to restart RemnaNode to apply changes? (y/n): " -r restart_now
                if [[ $restart_now =~ ^[Yy]$ ]]; then
                    colorized_echo blue "Restarting RemnaNode"
                    restart_command -n
                    colorized_echo green "RemnaNode restarted successfully"
                else
                    colorized_echo yellow "Remember to restart RemnaNode to apply changes"
                fi
            fi
        else
            colorized_echo red "Docker-compose.yml validation failed! Restoring backup..."
            if restore_backup "$backup_file" "$COMPOSE_FILE"; then
                colorized_echo green "Backup restored successfully"
            else
                colorized_echo red "Failed to restore backup!"
            fi
            return
        fi
    else
        colorized_echo yellow "Docker Compose file not found. Log directory will be mounted on next installation."
    fi
    
    colorized_echo green "Log rotation setup completed successfully"
    echo
    echo -e "\033[38;5;250mUsage in Xray config:\033[0m"
    echo -e "\033[38;5;8m┌──────────────────────────────────────────────────┐\033[0m"
    echo -e "\033[38;5;8m│\033[0m  \033[38;5;213m\"log\"\033[0m: {                                       \033[38;5;8m│\033[0m"
    echo -e "\033[38;5;8m│\033[0m      \033[38;5;213m\"error\"\033[0m: \033[38;5;113m\"$LOG_DIR/error.log\"\033[0m,      \033[38;5;8m│\033[0m"
    echo -e "\033[38;5;8m│\033[0m      \033[38;5;213m\"access\"\033[0m: \033[38;5;113m\"$LOG_DIR/access.log\"\033[0m,    \033[38;5;8m│\033[0m"
    echo -e "\033[38;5;8m│\033[0m      \033[38;5;213m\"loglevel\"\033[0m: \033[38;5;113m\"warning\"\033[0m                    \033[38;5;8m│\033[0m"
    echo -e "\033[38;5;8m│\033[0m  }                                              \033[38;5;8m│\033[0m"
    echo -e "\033[38;5;8m└──────────────────────────────────────────────────┘\033[0m"
    echo -e "\033[38;5;250mAdd this to your Xray config in the panel to enable logging.\033[0m"
}

# ============================================
# Selfsteal Socket Integration
# ============================================

# Socket path for nginx-selfsteal
SELFSTEAL_SOCKET="/dev/shm/nginx.sock"

# Check if selfsteal socket exists
check_selfsteal_socket() {
    if [ -S "$SELFSTEAL_SOCKET" ]; then
        return 0
    fi
    return 1
}

# Enable /dev/shm volume in docker-compose.yml
enable_shm_volume() {
    local compose_file="$1"
    
    if [ ! -f "$compose_file" ]; then
        return 1
    fi
    
    # Check if already uncommented
    if grep -qE "^[[:space:]]*-[[:space:]]*/dev/shm:/dev/shm" "$compose_file"; then
        colorized_echo green "✅ /dev/shm volume is already enabled"
        return 0
    fi
    
    # Check if commented and uncomment
    if grep -qE "^[[:space:]]*#.*-[[:space:]]*/dev/shm:/dev/shm" "$compose_file"; then
        colorized_echo blue "Enabling /dev/shm volume for selfsteal socket access..."
        
        # First, check if 'volumes:' is also commented and uncomment it
        if grep -qE "^[[:space:]]*#[[:space:]]*volumes:" "$compose_file"; then
            sed -i 's|^[[:space:]]*#[[:space:]]*\(volumes:\)|    \1|' "$compose_file"
        fi
        
        # Then uncomment the /dev/shm line
        sed -i 's|^[[:space:]]*#[[:space:]]*\(-[[:space:]]*/dev/shm:/dev/shm.*\)|      \1|' "$compose_file"
        
        if docker compose -f "$compose_file" config >/dev/null 2>&1; then
            colorized_echo green "✅ /dev/shm volume enabled successfully"
            return 0
        else
            colorized_echo red "Failed to validate docker-compose.yml after modification"
            return 1
        fi
    fi
    
    colorized_echo yellow "⚠️  /dev/shm volume line not found in docker-compose.yml"
    return 1
}

# Configure selfsteal socket access after installation
configure_selfsteal_integration() {
    echo
    colorized_echo cyan "🔍 Checking for Selfsteal (nginx/caddy) installation..."
    
    if check_selfsteal_socket; then
        colorized_echo green "✅ Detected selfsteal socket at $SELFSTEAL_SOCKET"
        colorized_echo blue "   Enabling socket access for remnanode container..."
        
        if enable_shm_volume "$COMPOSE_FILE"; then
            colorized_echo green "✅ Remnanode configured for selfsteal socket access"
            echo
            colorized_echo cyan "📋 Xray Reality Configuration:"
            colorized_echo white "   \"target\": \"$SELFSTEAL_SOCKET\","
            colorized_echo white "   \"xver\": 1"
        fi
    else
        colorized_echo gray "   No selfsteal socket detected"
        colorized_echo gray "   If you install selfsteal later with --nginx, run:"
        colorized_echo white "   remnanode enable-socket"
    fi
}

# Command to enable socket access manually
enable_socket_command() {
    echo
    colorized_echo cyan "🔌 Selfsteal Socket Configuration"
    echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 50))\033[0m"
    
    if [ ! -f "$COMPOSE_FILE" ]; then
        colorized_echo red "❌ docker-compose.yml not found at $COMPOSE_FILE"
        colorized_echo gray "   Please install remnanode first: remnanode install"
        exit 1
    fi
    
    # Check if socket exists
    if check_selfsteal_socket; then
        colorized_echo green "✅ Selfsteal socket detected at $SELFSTEAL_SOCKET"
    else
        colorized_echo yellow "⚠️  Selfsteal socket not found at $SELFSTEAL_SOCKET"
        colorized_echo gray "   Make sure selfsteal with --nginx is installed and running"
        echo
        read -p "Continue anyway? [y/N]: " -r confirm
        if [[ ! $confirm =~ ^[Yy]$ ]]; then
            colorized_echo gray "Cancelled"
            exit 0
        fi
    fi
    
    echo
    if enable_shm_volume "$COMPOSE_FILE"; then
        echo
        colorized_echo blue "🔄 Restarting remnanode container..."
        
        cd "$APP_DIR"
        if docker compose down && docker compose up -d; then
            colorized_echo green "✅ Remnanode restarted with socket access"
            
            # Verify
            sleep 2
            if docker exec "$APP_NAME" ls -la /dev/shm/nginx.sock >/dev/null 2>&1; then
                colorized_echo green "✅ Verified: Container can access $SELFSTEAL_SOCKET"
            else
                colorized_echo yellow "⚠️  Socket not accessible yet (selfsteal may not be running)"
            fi
        else
            colorized_echo red "❌ Failed to restart remnanode"
        fi
        
        echo
        colorized_echo cyan "📋 Xray Reality Configuration:"
        colorized_echo white "   \"target\": \"$SELFSTEAL_SOCKET\","
        colorized_echo white "   \"xver\": 1"
    else
        colorized_echo red "❌ Failed to enable socket access"
    fi
}

# Compare two dotted versions. Returns 0 when $1 >= $2.
# Non-numeric tags (latest, dev, ...) are handled by the callers, not here.
version_gte() {
    [ "$1" = "$2" ] && return 0
    [ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -1)" = "$2" ]
}

# ===== Script self-delivery =================================================

# Mirrors, most authoritative first. A --source override wins outright.
script_mirror_urls() {
    if [ "$SCRIPT_URL_OVERRIDDEN" = "true" ]; then
        printf '%s\n' "$SCRIPT_URL"
        return 0
    fi
    printf '%s\n' \
        "https://raw.githubusercontent.com/${SCRIPT_REPO}/${SCRIPT_REF}/${SCRIPT_FILE}" \
        "https://cdn.jsdelivr.net/gh/${SCRIPT_REPO}@${SCRIPT_REF}/${SCRIPT_FILE}" \
        "https://fastly.jsdelivr.net/gh/${SCRIPT_REPO}@${SCRIPT_REF}/${SCRIPT_FILE}" \
        "https://gcore.jsdelivr.net/gh/${SCRIPT_REPO}@${SCRIPT_REF}/${SCRIPT_FILE}" \
        "https://testingcf.jsdelivr.net/gh/${SCRIPT_REPO}@${SCRIPT_REF}/${SCRIPT_FILE}"
}

# A downloaded file is only accepted as "our script" if it carries a shebang,
# a version line, a plausible size, and — decisively — parses as bash. That
# rejects captive-portal pages, CDN error bodies and truncated transfers, all
# of which would otherwise be installed over a working script.
script_download_is_valid() {
    local file="$1"

    [ -s "$file" ] || return 1
    head -n1 "$file" | grep -q '^#!' || return 1
    grep -q "^SCRIPT_VERSION=" "$file" || return 1
    [ "$(wc -c < "$file" 2>/dev/null || echo 0)" -ge 20000 ] || return 1
    bash -n "$file" >/dev/null 2>&1 || return 1

    return 0
}

# Download the script into $1, trying every mirror. Sets SCRIPT_SOURCE_USED.
fetch_script_file() {
    local out="$1"
    local url

    while IFS= read -r url; do
        [ -n "$url" ] || continue
        if curl -fsSL --connect-timeout 7 --max-time 90 --retry 1 --retry-delay 1 \
                "$url" -o "$out" 2>/dev/null && script_download_is_valid "$out"; then
            SCRIPT_SOURCE_USED="$url"
            return 0
        fi
        rm -f "$out" 2>/dev/null || true
    done < <(script_mirror_urls)

    return 1
}

# Version string of a downloaded script file.
script_file_version() {
    grep "^SCRIPT_VERSION=" "$1" 2>/dev/null | head -1 | cut -d'"' -f2
}

# Latest published version, or empty when every mirror is unreachable.
get_remote_script_version() {
    local tmp ver
    tmp=$(mktemp "${TMPDIR:-/tmp}/${APP_NAME}.ver.XXXXXX") || return 1
    if fetch_script_file "$tmp"; then
        ver=$(script_file_version "$tmp")
        rm -f "$tmp"
        printf '%s' "$ver"
        return 0
    fi
    rm -f "$tmp"
    return 1
}

# Install the running script fresh from the mirrors and hand control over to it
# with the user's original arguments. Never asks: an outdated script cannot be
# trusted to run the current migrations, so staying on it is not an option.
#
# REMNANODE_SELFUPDATE_DONE guards against a re-exec loop if the installed copy
# still reports an old version (different install path, read-only /usr/local/bin).
ensure_latest_script() {
    local target_path="/usr/local/bin/$APP_NAME"

    [ "${REMNANODE_SELFUPDATE_DONE:-0}" = "1" ] && return 0
    [ "$SCRIPT_URL_OVERRIDDEN" = "true" ] && return 0

    local tmp
    tmp=$(mktemp "${TMPDIR:-/tmp}/${APP_NAME}.upd.XXXXXX") || return 0

    if ! fetch_script_file "$tmp"; then
        rm -f "$tmp"
        colorized_echo yellow "⚠️  Could not reach any script mirror — continuing with v$SCRIPT_VERSION"
        return 0
    fi

    local remote_version
    remote_version=$(script_file_version "$tmp")

    if [ -z "$remote_version" ] || ! version_gte "$remote_version" "$SCRIPT_VERSION" || \
       [ "$remote_version" = "$SCRIPT_VERSION" ]; then
        rm -f "$tmp"
        colorized_echo green "✅ Script is up to date (v$SCRIPT_VERSION)"
        return 0
    fi

    colorized_echo yellow "🔄 Script update: v$SCRIPT_VERSION → v$remote_version (applying automatically)"
    colorized_echo gray   "   Source: $SCRIPT_SOURCE_USED"

    if [ ! -d /usr/local/bin ]; then
        mkdir -p /usr/local/bin 2>/dev/null || true
    fi

    if ! install -m 755 "$tmp" "$target_path" 2>/dev/null; then
        rm -f "$tmp"
        colorized_echo yellow "⚠️  Could not write $target_path — continuing with v$SCRIPT_VERSION"
        return 0
    fi
    rm -f "$tmp"

    local installed_version
    installed_version=$(grep "^SCRIPT_VERSION=" "$target_path" 2>/dev/null | head -1 | cut -d'"' -f2)
    if [ "$installed_version" != "$remote_version" ]; then
        colorized_echo yellow "⚠️  Update verification failed (expected v$remote_version, got v${installed_version:-unknown})"
        return 0
    fi

    colorized_echo green "✅ Updated to v$installed_version — continuing"
    echo

    export REMNANODE_SELFUPDATE_DONE=1
    exec "$target_path" "${SCRIPT_ORIGINAL_ARGS[@]}"
}

# True when the requested tag lands inside the SNI-gated node window
# (>= 3.3.0 and < 3.4.0). Floating tags (latest / dev) resolve to the newest
# release, which is past that window and ships SNI_VERIFICATION=false.
node_tag_needs_sni_panel() {
    local tag="$1"

    case "$tag" in
        latest|dev|"") return 1 ;;
    esac

    # Strip a leading "v" and anything after the patch (e.g. 3.3.0-rc1)
    local ver="${tag#v}"
    ver="${ver%%-*}"

    if [[ "$ver" =~ ^[0-9]+(\.[0-9]+){0,2}$ ]]; then
        # Pad to major.minor.patch so "3.4" is not sorted below "3.4.0"
        while [ "$(printf '%s' "$ver" | tr -cd '.' | wc -c)" -lt 2 ]; do
            ver="${ver}.0"
        done
        version_gte "$ver" "$NODE_SNI_MIN_VERSION" || return 1
        version_gte "$ver" "$NODE_SNI_OPTIONAL_VERSION" && return 1
        return 0
    fi

    # Unrecognised tag → nothing points at the narrow 3.3.x window, don't nag
    return 1
}

# One-time confirmation that the panel is already on 3.3.0+ before moving the
# node onto the SNI-gated 3.3.x line. Once acknowledged we never ask again.
# Returns 0 to proceed, 1 to abort.
confirm_panel_supports_sni() {
    local tag="$1"
    local context="${2:-install}"

    node_tag_needs_sni_panel "$tag" || return 0
    [ -f "$PANEL_COMPAT_ACK_FILE" ] && return 0

    if [ "$FORCE_MODE" == "true" ]; then
        colorized_echo yellow "⚠️  node 3.3.x requires Remnawave panel >= $NODE_SNI_MIN_VERSION (--force: not asking)"
        mark_panel_compat_ack
        return 0
    fi

    if [ ! -t 0 ]; then
        colorized_echo yellow "⚠️  node 3.3.x requires Remnawave panel >= $NODE_SNI_MIN_VERSION (non-interactive: not asking)"
        mark_panel_compat_ack
        return 0
    fi

    echo
    colorized_echo yellow "==================================================="
    colorized_echo yellow "⚠️  Panel version requirement"
    colorized_echo yellow "==================================================="
    colorized_echo white  "   The node line 3.3.0 .. 3.3.2 only accepts connections from a"
    colorized_echo white  "   panel running $NODE_SNI_MIN_VERSION or newer."
    echo
    colorized_echo gray   "   Those releases reject the TLS handshake unless the panel presents"
    colorized_echo gray   "   a derived SNI. On an older panel the node will simply show up as"
    colorized_echo gray   "   offline ('unknown sni' in the node logs)."
    echo
    colorized_echo gray   "   node $NODE_SNI_OPTIONAL_VERSION+ made that check opt-in (SNI_VERIFICATION, off by"
    colorized_echo gray   "   default), so on an older panel take a tag outside the 3.3.x window:"
    colorized_echo green  "      sudo $APP_NAME $context            # latest (3.4+, no SNI gate)"
    colorized_echo green  "      sudo $APP_NAME $context --tag 3.2.2"
    echo
    read -p "   Is your panel already on $NODE_SNI_MIN_VERSION or newer? [y/N]: " -r panel_ok
    echo

    if [[ ! "$panel_ok" =~ ^[Yy]$ ]]; then
        colorized_echo red "❌ Cancelled — upgrade the panel first, or pick a tag outside 3.3.x"
        return 1
    fi

    mark_panel_compat_ack
    return 0
}

# Record that the panel-compat question has been settled, so neither `update`
# nor `up` asks (or holds back the pull) again.
mark_panel_compat_ack() {
    mkdir -p "$APP_DIR" 2>/dev/null || true
    {
        echo "# The Remnawave panel is on $NODE_SNI_MIN_VERSION+ (operator-confirmed, or"
        echo "# accepted implicitly via --force / a non-interactive run)."
        echo "# node 3.3.0 .. 3.3.2 enforce a derived-SNI TLS handshake; from"
        echo "# $NODE_SNI_OPTIONAL_VERSION on it is opt-in via SNI_VERIFICATION (default false)."
        echo "acknowledged_at=$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
    } > "$PANEL_COMPAT_ACK_FILE" 2>/dev/null || true
}

# Newest published node tags, best-effort (Docker Hub needs no auth and mirrors
# the same tags as GHCR). Used to make a wrong --tag actionable.
list_available_node_tags() {
    curl -s --max-time 10 "https://hub.docker.com/v2/repositories/remnawave/node/tags?page_size=25" 2>/dev/null \
        | grep -oE '"name":"[^"]+"' | cut -d'"' -f4
}

# Check that an image tag actually exists before writing it into docker-compose.
# A typo would otherwise only surface as a confusing pull failure later.
# NOTE: remnawave/node publishes ONLY exact versions (3.0.0, 2.8.0, ...) plus
# latest/dev — there is no floating major tag like ":2", unlike the backend.
# `docker manifest inspect` needs no pull; if the registry itself is unreachable
# we do not block the install — the pull will report the real problem.
verify_node_tag_exists() {
    local registry="$1"
    local tag="$2"

    if docker manifest inspect "${registry}:${tag}" >/dev/null 2>&1; then
        return 0
    fi

    # Distinguish "tag missing" from "cannot check at all"
    if ! docker manifest inspect "${registry}:latest" >/dev/null 2>&1; then
        colorized_echo yellow "⚠️  Could not verify tag '${tag}' (registry unreachable) — continuing"
        return 0
    fi

    # Registry is reachable → the tag is genuinely absent. Help the user out.
    local tags
    tags=$(list_available_node_tags)
    if [ -n "$tags" ]; then
        # A bare major like "2" is the most likely mistake — suggest its newest release
        if [[ "$tag" =~ ^[0-9]+$ ]]; then
            local newest
            newest=$(echo "$tags" | grep -E "^${tag}\.[0-9]+\.[0-9]+$" | head -1)
            if [ -n "$newest" ]; then
                colorized_echo yellow "   Note: remnawave/node has no floating '${tag}' tag — use the exact version."
                colorized_echo green  "   Did you mean:  --tag ${newest}"
            fi
        fi
        colorized_echo yellow "   Available tags: $(echo "$tags" | head -8 | tr '\n' ' ')"
    fi
    return 1
}

install_remnanode() {

    if ! check_system_requirements; then
        colorized_echo red "System requirements check failed. Installation aborted."
        exit 1
    fi

    colorized_echo blue "Creating directory $APP_DIR"
    mkdir -p "$APP_DIR"

    colorized_echo blue "Creating directory $DATA_DIR"
    mkdir -p "$DATA_DIR"

    # Get SECRET_KEY (from command line or interactive input)
    if [ -n "$FORCE_SECRET_KEY" ]; then
        SECRET_KEY_VALUE="$FORCE_SECRET_KEY"
        colorized_echo green "✅ Using SECRET_KEY from command line"
    else
        colorized_echo blue "Please paste the content of the SECRET_KEY from Remnawave-Panel, press ENTER on a new line when finished: "
        SECRET_KEY_VALUE=""
        while IFS= read -r line; do
            if [[ -z $line ]]; then
                break
            fi
            SECRET_KEY_VALUE="$SECRET_KEY_VALUE$line"
        done
    fi

    # Validate SECRET_KEY
    if [ -z "$SECRET_KEY_VALUE" ]; then
        colorized_echo red "❌ SECRET_KEY is required!"
        exit 1
    fi

    get_occupied_ports
    
    # Get NODE_PORT (from command line or interactive input)
    if [ -n "$FORCE_NODE_PORT" ]; then
        NODE_PORT="$FORCE_NODE_PORT"
        if ! validate_port "$NODE_PORT"; then
            colorized_echo red "❌ Invalid NODE_PORT: $NODE_PORT"
            exit 1
        fi
        if is_port_occupied "$NODE_PORT"; then
            colorized_echo red "❌ NODE_PORT $NODE_PORT is already in use!"
            exit 1
        fi
        colorized_echo green "✅ Using NODE_PORT: $NODE_PORT"
    elif [ "$FORCE_MODE" == "true" ]; then
        # Force mode without explicit port: use default 3000
        NODE_PORT=3000
        if is_port_occupied "$NODE_PORT"; then
            colorized_echo red "❌ Default NODE_PORT $NODE_PORT is already in use!"
            colorized_echo yellow "   Use --port=PORT to specify a different port"
            exit 1
        fi
        colorized_echo green "✅ Using default NODE_PORT: $NODE_PORT"
    else
        while true; do
            read -p "Enter the NODE_PORT (default 3000): " -r NODE_PORT
            NODE_PORT=${NODE_PORT:-3000}
            
            if validate_port "$NODE_PORT"; then
                if is_port_occupied "$NODE_PORT"; then
                    colorized_echo red "Port $NODE_PORT is already in use. Please enter another port."
                    colorized_echo blue "Occupied ports: $(echo $OCCUPIED_PORTS | tr '\n' ' ')"
                else
                    break
                fi
            else
                colorized_echo red "Invalid port. Please enter a port between 1 and 65535."
            fi
        done
    fi

    # ============================================
    # Internal ports (legacy XTLS_API_PORT only)
    #
    # remnawave/node removed XTLS_API_PORT from its config schema in 2.8.0 and
    # replaced it with XTLS_API_SOCKET_PATH, an abstract unix socket generated
    # inside the container by /etc/s6-overlay/scripts/init-env.sh. Nothing binds
    # 61000 on a modern node, so this value must never block or interrupt an
    # install — it is kept in .env purely for installs pinned to <= 2.7.x.
    # ============================================

    if [ -n "$FORCE_XTLS_PORT" ]; then
        XTLS_API_PORT="$FORCE_XTLS_PORT"
        if ! validate_port "$XTLS_API_PORT"; then
            colorized_echo red "❌ Invalid XTLS_API_PORT: $XTLS_API_PORT"
            exit 1
        fi
        if is_port_occupied "$XTLS_API_PORT"; then
            colorized_echo yellow "⚠️  XTLS_API_PORT $XTLS_API_PORT is in use (harmless on node 2.8.0+, which ignores it)"
        fi
        colorized_echo green "✅ Using XTLS_API_PORT: $XTLS_API_PORT"
    else
        XTLS_API_PORT=$DEFAULT_XTLS_API_PORT
        # Pick the next free port instead of aborting: on node 2.8.0+ the value is
        # unused anyway, and on <= 2.7.x a free port is what we want regardless.
        if is_port_occupied "$XTLS_API_PORT"; then
            local candidate=$XTLS_API_PORT
            local attempts=0
            while [ $attempts -lt 50 ] && is_port_occupied "$candidate"; do
                candidate=$((candidate + 1))
                attempts=$((attempts + 1))
            done
            if [ $attempts -lt 50 ]; then
                colorized_echo yellow "⚠️  Default XTLS_API_PORT $XTLS_API_PORT is in use → using $candidate"
                XTLS_API_PORT=$candidate
            else
                colorized_echo yellow "⚠️  Could not find a free port near $XTLS_API_PORT — keeping $XTLS_API_PORT (unused on node 2.8.0+)"
            fi
        fi
        colorized_echo gray "ℹ️  XTLS_API_PORT: $XTLS_API_PORT (legacy, ignored by node 2.8.0+; override with --xtls-port)"
    fi
    echo

    # Install Xray-core only when explicitly requested via --xray.
    # We no longer prompt for it during installation: the "latest" stable Xray-core
    # is currently incompatible with the newest node (only the pre-release build works),
    # so installing the stable release here would be useless.
    INSTALL_XRAY=false
    if [ "$FORCE_INSTALL_XRAY" == "true" ]; then
        colorized_echo green "✅ Installing Xray-core (--xray flag)"
        INSTALL_XRAY=true
        install_latest_xray_core
    else
        colorized_echo gray "ℹ️  Skipping Xray-core installation (use --xray flag, or run 'core-update' later to install)"
        INSTALL_XRAY=false
    fi

    colorized_echo blue "Generating .env file"
    prepare_secret_file "$ENV_FILE"
    cat > "$ENV_FILE" <<EOL
### NODE ###
NODE_PORT=$NODE_PORT

### XRAY ###
SECRET_KEY=$SECRET_KEY_VALUE

### Legacy: removed from the node config schema in 2.8.0 (replaced by an
### internally generated XTLS_API_SOCKET_PATH). Kept for installs pinned to <= 2.7.x.
XTLS_API_PORT=$XTLS_API_PORT

### node 3.4.0+: verify that the panel presents the derived SNI on every TLS
### handshake. Off by default upstream; turn it on only when the panel is on
### 3.3.0 or newer, otherwise the node stops accepting connections.
#SNI_VERIFICATION=true
EOL
    colorized_echo green "Environment file saved in $ENV_FILE"

    # Determine image based on --dev / --tag flags
    IMAGE_TAG="latest"
    IMAGE_REGISTRY="ghcr.io/remnawave/node"
    if [ "$USE_DEV_BRANCH" == "true" ]; then
        IMAGE_TAG="dev"
        IMAGE_REGISTRY="remnawave/node"
    fi

    # --tag wins over --dev: an explicit version is never a guess
    if [ -n "$NODE_IMAGE_TAG" ]; then
        if [ "$USE_DEV_BRANCH" == "true" ]; then
            colorized_echo yellow "⚠️  Both --dev and --tag given — using --tag $NODE_IMAGE_TAG"
            IMAGE_REGISTRY="ghcr.io/remnawave/node"
        fi
        IMAGE_TAG="$NODE_IMAGE_TAG"
        if ! verify_node_tag_exists "$IMAGE_REGISTRY" "$IMAGE_TAG"; then
            colorized_echo red "Image ${IMAGE_REGISTRY}:${IMAGE_TAG} was not found in the registry."
            colorized_echo yellow "   Check available tags: https://github.com/remnawave/node/pkgs/container/node"
            exit 1
        fi
        colorized_echo green "✅ Pinned node image: ${IMAGE_REGISTRY}:${IMAGE_TAG}"
    fi

    # node 3.3.x only talks to panel 3.3.0+ (derived-SNI TLS gate) — confirm once
    if ! confirm_panel_supports_sni "$IMAGE_TAG" "install"; then
        exit 1
    fi

    colorized_echo blue "Generating docker-compose.yml file"
    
    # Create docker-compose.yml with commented volumes section
    cat > "$COMPOSE_FILE" <<EOL
services:
  remnanode:
    container_name: $APP_NAME
    hostname: $APP_NAME
    image: ${IMAGE_REGISTRY}:${IMAGE_TAG}
    env_file:
      - .env
    network_mode: host
    restart: always
    cap_add:
      - NET_ADMIN
    ulimits:
      nofile:
        soft: 1048576
        hard: 1048576
EOL

    # Add volumes section (commented by default)
    if [ "$INSTALL_XRAY" == "true" ]; then
        # If Xray is installed, add uncommented volumes section
        cat >> "$COMPOSE_FILE" <<EOL
    volumes:
      - $XRAY_FILE:/usr/local/bin/xray
EOL
        
        # Add geo files if they exist
        if [ -f "$GEOIP_FILE" ]; then
            echo "      - $GEOIP_FILE:/usr/local/share/xray/geoip.dat" >> "$COMPOSE_FILE"
        fi
        if [ -f "$GEOSITE_FILE" ]; then
            echo "      - $GEOSITE_FILE:/usr/local/share/xray/geosite.dat" >> "$COMPOSE_FILE"
        fi
        
        cat >> "$COMPOSE_FILE" <<EOL
      # - $LOG_DIR:$LOG_DIR
      # - /dev/shm:/dev/shm  # Uncomment for selfsteal socket access
EOL
    else
        # If Xray is not installed, add commented volumes section
        # Use same indentation format as when Xray is installed for consistency
        cat >> "$COMPOSE_FILE" <<EOL
    # volumes:
      # - $XRAY_FILE:/usr/local/bin/xray
      # - $GEOIP_FILE:/usr/local/share/xray/geoip.dat
      # - $GEOSITE_FILE:/usr/local/share/xray/geosite.dat
      # - $LOG_DIR:$LOG_DIR
      # - /dev/shm:/dev/shm  # Uncomment for selfsteal socket access
EOL
    fi

    colorized_echo green "Docker Compose file saved in $COMPOSE_FILE"
}

uninstall_remnanode_script() {
    if [ -f "/usr/local/bin/$APP_NAME" ]; then
        colorized_echo yellow "Removing remnanode script"
        rm "/usr/local/bin/$APP_NAME"
    fi
}

uninstall_remnanode() {
    if [ -d "$APP_DIR" ]; then
        colorized_echo yellow "Removing directory: $APP_DIR"
        rm -r "$APP_DIR"
    fi
}

# Remove the host-side files this script created for the install: the
# auto-restart cron job and its logrotate config, and the log logrotate config
# when it is the one written for this install's $LOG_DIR.
uninstall_remnanode_host_files() {
    local f
    for f in "/etc/cron.d/${APP_NAME}-autorestart" "/etc/logrotate.d/${APP_NAME}-autorestart"; do
        if [ -f "$f" ]; then
            colorized_echo yellow "Removing $f"
            rm -f "$f"
        fi
    done
    f="/etc/logrotate.d/remnanode"
    if [ -f "$f" ] && grep -qF "$LOG_DIR/*.log" "$f"; then
        colorized_echo yellow "Removing $f"
        rm -f "$f"
    fi
    return 0
}

uninstall_remnanode_docker_images() {
    images=$(docker images | grep remnawave/node | awk '{print $3}')
    if [ -n "$images" ]; then
        colorized_echo yellow "Removing Docker images of remnanode"
        for image in $images; do
            if docker rmi "$image" >/dev/null 2>&1; then
                colorized_echo yellow "Image $image removed"
            fi
        done
    fi
}

uninstall_remnanode_data_files() {
    if [ -d "$DATA_DIR" ]; then
        colorized_echo yellow "Removing directory: $DATA_DIR"
        rm -r "$DATA_DIR"
    fi
}

# Force IPv4 for outbound connections by configuring /etc/gai.conf
# This fixes Docker pull failures on servers with broken IPv6 connectivity
enable_ipv4_preference() {
    local gai_conf="/etc/gai.conf"
    local ipv4_rule="precedence ::ffff:0:0/96  100"

    # Already configured
    if grep -q "^precedence ::ffff:0:0/96" "$gai_conf" 2>/dev/null; then
        return 0
    fi

    colorized_echo yellow "🔧 Enabling IPv4 preference for network connections..."

    if [ -f "$gai_conf" ]; then
        # Uncomment existing rule if present
        if grep -q "^#precedence ::ffff:0:0/96" "$gai_conf"; then
            sed -i 's/^#precedence ::ffff:0:0\/96.*/precedence ::ffff:0:0\/96  100/' "$gai_conf"
            colorized_echo green "✅ IPv4 preference enabled (uncommented existing rule in $gai_conf)"
            return 0
        fi
    fi

    # Append rule
    echo "$ipv4_rule" >> "$gai_conf"
    colorized_echo green "✅ IPv4 preference enabled (added rule to $gai_conf)"
}

# Pull docker images with retry logic to handle transient network failures
# (IPv6 connection resets, ghcr.io timeouts, etc.)
# On IPv6 failures, automatically switches to IPv4 preference before retrying
docker_pull_with_retry() {
    local max_retries=3
    local retry_delay=5
    local attempt=1
    local pull_output=""
    local ipv4_forced=false

    while [ $attempt -le $max_retries ]; do
        pull_output=$($COMPOSE -f $COMPOSE_FILE -p "$APP_NAME" pull 2>&1) && {
            echo "$pull_output"
            return 0
        }

        echo "$pull_output"

        # Detect IPv6 connection failures and switch to IPv4
        if [ "$ipv4_forced" = false ] && echo "$pull_output" | grep -qE '\[([0-9a-f]{0,4}:){2,}[0-9a-f]{0,4}\]'; then
            colorized_echo yellow "⚠️  IPv6 connection failure detected (attempt $attempt/$max_retries)"
            enable_ipv4_preference
            ipv4_forced=true
            colorized_echo blue "🔄 Retrying with IPv4 in ${retry_delay}s..."
            sleep $retry_delay
            retry_delay=$((retry_delay * 2))
        elif [ $attempt -lt $max_retries ]; then
            colorized_echo yellow "⚠️  Image pull failed (attempt $attempt/$max_retries). Retrying in ${retry_delay}s..."
            sleep $retry_delay
            retry_delay=$((retry_delay * 2))
        else
            colorized_echo red "❌ Image pull failed after $max_retries attempts."
            colorized_echo yellow "   This is usually caused by a network issue."
            colorized_echo yellow "   You can try again later with: sudo $APP_NAME up"
            return 1
        fi

        attempt=$((attempt + 1))
    done

    # Reached when the last attempt failed on the IPv6 branch: the loop's own
    # status is 0, so the failure has to be reported explicitly.
    colorized_echo red "❌ Image pull failed after $max_retries attempts."
    return 1
}

# True when the image docker-compose.yml points at is already in the local store.
image_present_locally() {
    [ -f "$COMPOSE_FILE" ] || return 1

    local image
    image=$(grep -E "^[[:space:]]*image:[[:space:]]*[^[:space:]]*remnawave/node:" "$COMPOSE_FILE" 2>/dev/null \
            | head -1 | sed 's/.*image:[[:space:]]*//' | tr -d "\"'" | xargs)
    [ -n "$image" ] || return 1

    [ -n "$(docker images "$image" --format '{{.ID}}' 2>/dev/null | head -1)" ]
}

up_remnanode() {
    # Run migration for deprecated ports before starting (silent mode)
    migrate_deprecated_ports 2>/dev/null || true

    # Run migration for cap_add NET_ADMIN (silent mode)
    migrate_cap_add 2>/dev/null || true

    # Run migration for log volumes /var/lib -> /var/log (silent mode)
    migrate_log_volumes 2>/dev/null || true

    # `up` and `restart` are lifecycle commands, not upgrades. Pulling here would
    # silently move anyone on a floating tag onto a newer node release just for
    # restarting a container — a release that may need a newer panel (as 3.3.x
    # did with its derived-SNI gate). Whoever wants a new image runs `update`.
    #
    # The one exception is a first start with nothing in the local image store:
    # there is no version to preserve, and pulling explicitly keeps the retry
    # logic that a bare `compose up` does not have.
    if ! image_present_locally; then
        colorized_echo blue "Image not present locally — downloading it"
        docker_pull_with_retry
    fi

    $COMPOSE -f $COMPOSE_FILE -p "$APP_NAME" up -d --remove-orphans
}

down_remnanode() {
    $COMPOSE -f $COMPOSE_FILE -p "$APP_NAME" down
}

show_remnanode_logs() {
    $COMPOSE -f $COMPOSE_FILE -p "$APP_NAME" logs
}

follow_remnanode_logs() {
    $COMPOSE -f $COMPOSE_FILE -p "$APP_NAME" logs -f
}

update_remnanode_script() {
    local target_path="/usr/local/bin/$APP_NAME"

    # Получаем текущую версию перед обновлением
    local old_version="unknown"
    if [ -f "$target_path" ]; then
        old_version=$(grep "^SCRIPT_VERSION=" "$target_path" 2>/dev/null | head -1 | cut -d'"' -f2)
        [ -z "$old_version" ] && old_version="unknown"
    fi

    colorized_echo blue "Updating remnanode script (current: v$old_version)"

    # Скачиваем во временный файл, а не через `curl | install /dev/stdin`:
    # на минимальных системах /dev/stdin недоступен и install падает с
    # "No such file or directory", curl получает ошибку 23, а файл остаётся
    # старым — из-за чего вызывающий код зацикливался на обновлении.
    # fetch_script_file обходит все зеркала и валидирует результат (shebang,
    # версия, размер, `bash -n`), так что подменить рабочий CLI мусором нельзя.
    local tmp_file
    tmp_file=$(mktemp "${TMPDIR:-/tmp}/${APP_NAME}.XXXXXX") || {
        colorized_echo red "Failed to create temporary file"
        return 1
    }

    if ! fetch_script_file "$tmp_file"; then
        colorized_echo red "Failed to download a valid script from any mirror"
        rm -f "$tmp_file"
        return 1
    fi

    local new_version
    new_version=$(script_file_version "$tmp_file")
    colorized_echo blue "Fetched from $SCRIPT_SOURCE_USED"

    # Устанавливаем из обычного файла (без /dev/stdin)
    if ! install -m 755 "$tmp_file" "$target_path"; then
        colorized_echo red "Failed to install updated script to $target_path"
        rm -f "$tmp_file"
        return 1
    fi
    rm -f "$tmp_file"

    # Проверяем, что версия на диске действительно сменилась
    local installed_version
    installed_version=$(grep "^SCRIPT_VERSION=" "$target_path" 2>/dev/null | head -1 | cut -d'"' -f2)
    if [ "$installed_version" != "$new_version" ]; then
        colorized_echo red "Script update verification failed (expected v$new_version, got v${installed_version:-unknown})"
        return 1
    fi

    colorized_echo green "Remnanode script updated successfully: v$old_version → v$installed_version"
    return 0
}

update_remnanode() {
    docker_pull_with_retry
}

is_remnanode_installed() {
    if [ -d "$APP_DIR" ]; then
        return 0
    else
        return 1
    fi
}

# Containers exist (running or exited). down, uninstall and logs use this:
# they are as useful for a crashed node as for a running one.
remnanode_has_containers() {
    is_remnanode_installed || return 1
    detect_compose
    [ -n "$($COMPOSE -f "$COMPOSE_FILE" ps -q -a 2>/dev/null)" ]
}

is_remnanode_up() {
    if ! is_remnanode_installed; then
        return 1
    fi
    
    detect_compose
    # `ps -q -a` also lists exited containers, so a crashed node looked "up".
    # Only a container whose state is actually running counts.
    local id
    for id in $($COMPOSE -f "$COMPOSE_FILE" ps -q -a 2>/dev/null); do
        if [ "$(docker inspect -f '{{.State.Running}}' "$id" 2>/dev/null)" = "true" ]; then
            return 0
        fi
    done
    return 1
}

# Read the installed node, independently of the built-in or mounted Xray.
get_remnanode_version() {
    # Older images ship package.json. Bundled images only ship dist/main.js,
    # with the node version embedded in the startup banner by DefinePlugin.
    # Do not execute the bundle: starting a second node would have side effects.
    # Failure stays silent so callers add their fallback exactly once.
    docker exec "$APP_NAME" node -e '
        const fs = require("fs");
        const valid = value => typeof value === "string" &&
            /^[0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?$/.test(value);
        let version;
        try {
            version = JSON.parse(fs.readFileSync("package.json", "utf8")).version;
        } catch {}
        if (!valid(version)) {
            try {
                const bundle = fs.readFileSync("dist/main.js", "utf8");
                const match = bundle.match(/Remnawave Node v(?:["\x27`]\s*(?:\.concat\(\s*|\+\s*)["\x27`])?([0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?)/);
                version = match && match[1];
            } catch {}
        }
        if (!valid(version)) process.exit(1);
        process.stdout.write(version + "\n");
    ' 2>/dev/null
}

# Функция для получения версии Xray из контейнера
get_container_xray_version() {
    local container_name="$APP_NAME"
    
    # Проверяем что контейнер запущен
    if ! docker exec "$container_name" echo "test" >/dev/null 2>&1; then
        echo "unknown"
        return 1
    fi
    
    # Получаем версию xray из контейнера
    local version_output=$(docker exec "$container_name" xray version 2>/dev/null | head -1)
    
    if [ -z "$version_output" ]; then
        # Пробуем через полный путь
        version_output=$(docker exec "$container_name" /usr/local/bin/xray version 2>/dev/null | head -1)
    fi
    
    if [ -z "$version_output" ]; then
        echo "unknown"
        return 1
    fi
    
    # Парсим версию: "Xray 25.10.15 (Xray, Penetrates Everything.) ..."
    local version=$(echo "$version_output" | awk '{print $2}')
    
    if [ -z "$version" ]; then
        echo "unknown"
        return 1
    fi
    
    echo "$version"
    return 0
}

install_command() {
    check_running_as_root
    if is_remnanode_installed; then
        colorized_echo red "Remnanode is already installed at $APP_DIR"
        if [ "$FORCE_MODE" == "true" ]; then
            colorized_echo yellow "⚠️  Force mode: overriding existing installation"
        else
            read -p "Do you want to override the previous installation? (y/n) "
            if [[ ! $REPLY =~ ^[Yy]$ ]]; then
                colorized_echo red "Aborted installation"
                exit 1
            fi
        fi
    fi
    detect_os
    if ! command -v curl >/dev/null 2>&1; then
        install_package curl
    fi
    if ! command -v docker >/dev/null 2>&1; then
        install_docker
    fi

    detect_compose
    install_remnanode_script
    install_remnanode
    
    # Check for selfsteal socket and enable volume if needed
    configure_selfsteal_integration
    
    up_remnanode
    follow_remnanode_logs

    # final message
    clear
    echo
    echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 70))\033[0m"
    echo -e "\033[1;37m🎉 RemnaNode Successfully Installed!\033[0m"
    echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 70))\033[0m"
    echo
    
    echo -e "\033[1;37m🌐 Connection Information:\033[0m"
    resolve_node_ip
    printf "   \033[38;5;15m%-12s\033[0m \033[38;5;250m%s\033[0m\n" "IP Address:" "$NODE_IP"
    printf "   \033[38;5;15m%-12s\033[0m \033[38;5;250m%s\033[0m\n" "Port:" "$NODE_PORT"
    printf "   \033[38;5;15m%-12s\033[0m \033[38;5;250m%s:%s\033[0m\n" "Full URL:" "$NODE_IP" "$NODE_PORT"
    echo
    
    echo -e "\033[1;37m📋 Next Steps:\033[0m"
    echo -e "   \033[38;5;250m1.\033[0m Use the IP and port above to set up your Remnawave Panel"
    echo -e "   \033[38;5;250m2.\033[0m Configure log rotation: \033[38;5;15msudo $APP_NAME setup-logs\033[0m"
    
    if [ "$INSTALL_XRAY" == "true" ]; then
        echo -e "   \033[38;5;250m3.\033[0m \033[1;37mXray-core is already installed and ready! ✅\033[0m"
    else
        echo -e "   \033[38;5;250m3.\033[0m Install Xray-core: \033[38;5;15msudo $APP_NAME core-update\033[0m"
    fi
    
    echo -e "   \033[38;5;250m4.\033[0m Secure with UFW: \033[38;5;15msudo ufw allow from \033[38;5;244mPANEL_IP\033[38;5;15m to any port $NODE_PORT\033[0m"
    echo -e "      \033[38;5;8m(Enable UFW: \033[38;5;15msudo ufw enable\033[38;5;8m)\033[0m"
    echo
    
    echo -e "\033[1;37m🛠️  Quick Commands:\033[0m"
    printf "   \033[38;5;15m%-15s\033[0m %s\n" "status" "📊 Check service status"
    printf "   \033[38;5;15m%-15s\033[0m %s\n" "logs" "📋 View container logs"
    printf "   \033[38;5;15m%-15s\033[0m %s\n" "restart" "🔄 Restart the service"
    if [ "$INSTALL_XRAY" == "true" ]; then
        printf "   \033[38;5;15m%-15s\033[0m %s\n" "xray_log_out" "📤 View Xray logs"
    fi
    echo
    
    echo -e "\033[1;37m📁 File Locations:\033[0m"
    printf "   \033[38;5;15m%-15s\033[0m \033[38;5;250m%s\033[0m\n" "Configuration:" "$APP_DIR"
    printf "   \033[38;5;15m%-15s\033[0m \033[38;5;250m%s\033[0m\n" "Data:" "$DATA_DIR"
    if [ "$INSTALL_XRAY" == "true" ]; then
        printf "   \033[38;5;15m%-15s\033[0m \033[38;5;250m%s\033[0m\n" "Xray Binary:" "$XRAY_FILE"
    fi
    echo
    
    echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 70))\033[0m"
    echo -e "\033[38;5;8m💡 For all commands: \033[38;5;15msudo $APP_NAME\033[0m"
    echo -e "\033[38;5;8m📚 Project: \033[38;5;250mhttps://gig.ovh\033[0m"
    echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 70))\033[0m"
}

uninstall_command() {
    check_running_as_root
    if ! is_remnanode_installed; then
        colorized_echo red "Remnanode not installed!"
        exit 1
    fi
    
    read -p "Do you really want to uninstall Remnanode? (y/n) "
    if [[ ! $REPLY =~ ^[Yy]$ ]]; then
        colorized_echo red "Aborted"
        exit 1
    fi
    
    detect_compose
    if remnanode_has_containers; then
        down_remnanode
    fi
    uninstall_remnanode_script
    uninstall_remnanode
    uninstall_remnanode_host_files
    uninstall_remnanode_docker_images
    
    read -p "Do you want to remove Remnanode data files too ($DATA_DIR)? (y/n) "
    if [[ ! $REPLY =~ ^[Yy]$ ]]; then
        colorized_echo green "Remnanode uninstalled successfully"
    else
        uninstall_remnanode_data_files
        colorized_echo green "Remnanode uninstalled successfully"
    fi
}

install_script_command() {
    check_running_as_root
    colorized_echo blue "Installing RemnaNode script globally"
    install_remnanode_script

    # Report what actually landed on disk — install_remnanode_script fetches the
    # newest published script, which is usually not the version running here.
    local installed_version
    installed_version=$(grep "^SCRIPT_VERSION=" "/usr/local/bin/$APP_NAME" 2>/dev/null | head -1 | cut -d'"' -f2)

    colorized_echo green "✅ Script installed successfully!"
    colorized_echo white "   Version: ${installed_version:-$SCRIPT_VERSION}"
    colorized_echo white "   Location: /usr/local/bin/$APP_NAME"
    colorized_echo white "You can now run '$APP_NAME' from anywhere"
}

uninstall_script_command() {
    check_running_as_root
    if [ ! -f "/usr/local/bin/$APP_NAME" ]; then
        colorized_echo red "❌ Script not found at /usr/local/bin/$APP_NAME"
        exit 1
    fi
    
    read -p "Are you sure you want to remove the script? (y/n): " -r
    if [[ ! $REPLY =~ ^[Yy]$ ]]; then
        colorized_echo yellow "Operation cancelled"
        exit 0
    fi
    
    colorized_echo blue "Removing RemnaNode script"
    uninstall_remnanode_script
    colorized_echo green "✅ Script removed successfully!"
}

up_command() {
    help() {
        colorized_echo red "Usage: remnanode up [options]"
        echo "OPTIONS:"
        echo "  -h, --help        display this help message"
        echo "  -n, --no-logs     do not follow logs after starting"
    }
    
    local no_logs=false
    while [[ "$#" -gt 0 ]]; do
        case "$1" in
            -n|--no-logs) no_logs=true ;;
            -h|--help) help; exit 0 ;;
            *) echo "Error: Invalid option: $1" >&2; help; exit 0 ;;
        esac
        shift
    done
    
    if ! is_remnanode_installed; then
        colorized_echo red "Remnanode not installed!"
        exit 1
    fi
    
    detect_compose
    
    if is_remnanode_up; then
        colorized_echo red "Remnanode already up"
        exit 1
    fi
    
    up_remnanode
    if [ "$no_logs" = false ]; then
        follow_remnanode_logs
    fi
}

down_command() {
    if ! is_remnanode_installed; then
        colorized_echo red "Remnanode not installed!"
        exit 1
    fi
    
    detect_compose
    
    if ! remnanode_has_containers; then
        colorized_echo red "Remnanode already down"
        exit 1
    fi
    
    down_remnanode
}

restart_command() {
    help() {
        colorized_echo red "Usage: remnanode restart [options]"
        echo "OPTIONS:"
        echo "  -h, --help        display this help message"
        echo "  -n, --no-logs     do not follow logs after starting"
    }
    
    local no_logs=false
    while [[ "$#" -gt 0 ]]; do
        case "$1" in
            -n|--no-logs) no_logs=true ;;
            -h|--help) help; exit 0 ;;
            *) echo "Error: Invalid option: $1" >&2; help; exit 0 ;;
        esac
        shift
    done
    
    if ! is_remnanode_installed; then
        colorized_echo red "Remnanode not installed!"
        exit 1
    fi
    
    detect_compose
    
    down_remnanode
    up_remnanode
    
    # Добавляем поддержку флага --no-logs
    if [ "$no_logs" = false ]; then
        follow_remnanode_logs
    fi
}

status_command() {
    echo -e "\033[1;37m📊 RemnaNode Status Check:\033[0m"
    echo
    
    if ! is_remnanode_installed; then
        printf "   \033[38;5;15m%-12s\033[0m \033[1;31m❌ Not Installed\033[0m\n" "Status:"
        echo -e "\033[38;5;8m   Run '\033[38;5;15msudo $APP_NAME install\033[38;5;8m' to install\033[0m"
        exit 1
    fi
    
    detect_compose
    
    if ! is_remnanode_up; then
        printf "   \033[38;5;15m%-12s\033[0m \033[1;33m⏹️  Down\033[0m\n" "Status:"
        echo -e "\033[38;5;8m   Run '\033[38;5;15msudo $APP_NAME up\033[38;5;8m' to start\033[0m"
        exit 1
    fi
    
    printf "   \033[38;5;15m%-12s\033[0m \033[1;32m✅ Running\033[0m\n" "Status:"
    
    # Получаем порт через универсальную функцию
    local node_port=$(get_env_variable "NODE_PORT")
    # Fallback to old variable for backward compatibility
    if [ -z "$node_port" ]; then
        node_port=$(get_env_variable "APP_PORT")
    fi
    
    if [ -n "$node_port" ]; then
        printf "   \033[38;5;15m%-12s\033[0m \033[38;5;250m%s\033[0m\n" "Port:" "$node_port"
    fi
    
    # Получаем версию RemnaNode
    local node_version=$(get_remnanode_version 2>/dev/null || echo "unknown")
    if [ "$node_version" != "unknown" ]; then
        printf "   \033[38;5;15m%-12s\033[0m \033[38;5;250mv%s\033[0m\n" "RemnaNode:" "$node_version"
    fi
    
    # Проверяем Xray
    local xray_version=$(get_current_xray_core_version)
    printf "   \033[38;5;15m%-12s\033[0m \033[38;5;250m%s\033[0m\n" "Xray Core:" "$xray_version"
    
    echo
}

logs_command() {
    help() {
        colorized_echo red "Usage: remnanode logs [options]"
        echo "OPTIONS:"
        echo "  -h, --help        display this help message"
        echo "  -n, --no-follow   do not show follow logs"
    }
    
    local no_follow=false
    while [[ "$#" -gt 0 ]]; do
        case "$1" in
            -n|--no-follow) no_follow=true ;;
            -h|--help) help; exit 0 ;;
            *) echo "Error: Invalid option: $1" >&2; help; exit 0 ;;
        esac
        shift
    done
    
    if ! is_remnanode_installed; then
        colorized_echo red "Remnanode not installed!"
        exit 1
    fi
    
    detect_compose
    
    if ! remnanode_has_containers; then
        colorized_echo red "Remnanode is not up."
        exit 1
    fi
    
    if [ "$no_follow" = true ]; then
        show_remnanode_logs
    else
        follow_remnanode_logs
    fi
}

# Функция для получения переменной окружения из .env или docker-compose.yml
get_env_variable() {
    local var_name="$1"
    local value=""
    
    # Сначала пробуем .env файл
    if [ -f "$ENV_FILE" ]; then
        value=$(grep "^${var_name}=" "$ENV_FILE" 2>/dev/null | cut -d'=' -f2- | tr -d '"' | tr -d "'")
    fi
    
    # Если не нашли в .env, ищем в docker-compose.yml
    if [ -z "$value" ] && [ -f "$COMPOSE_FILE" ]; then
        # Проверяем секцию environment в docker-compose.yml
        value=$(grep -A 20 "environment:" "$COMPOSE_FILE" 2>/dev/null | grep "${var_name}=" | head -1 | cut -d'=' -f2- | tr -d '"' | tr -d "'" | xargs)
    fi
    
    echo "$value"
}

# Функция для проверки, используется ли .env или переменные в docker-compose.yml
check_env_configuration() {
    local uses_env_file=false
    local uses_inline_env=false
    
    # Проверяем наличие .env файла
    if [ -f "$ENV_FILE" ] && [ -s "$ENV_FILE" ]; then
        uses_env_file=true
    fi
    
    # Проверяем наличие env_file в docker-compose.yml
    if [ -f "$COMPOSE_FILE" ]; then
        if grep -q "env_file:" "$COMPOSE_FILE" 2>/dev/null; then
            uses_env_file=true
        fi
        
        # Проверяем наличие inline environment переменных
        if grep -A 5 "environment:" "$COMPOSE_FILE" 2>/dev/null | grep -q "NODE_PORT\|APP_PORT\|SECRET_KEY\|SSL_CERT"; then
            uses_inline_env=true
        fi
    fi
    
    if [ "$uses_env_file" = true ]; then
        echo "env_file"
    elif [ "$uses_inline_env" = true ]; then
        echo "inline"
    else
        echo "unknown"
    fi
}

# Функция для миграции старых переменных окружения к новым
migrate_env_variables() {
    echo
    colorized_echo blue "🔄 Starting Environment Variables Migration Check..."
    echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 50))\033[0m"
    
    if ! is_remnanode_installed; then
        colorized_echo yellow "⚠️  RemnaNode not installed, nothing to migrate"
        return 0
    fi
    
    local env_type=$(check_env_configuration)
    
    colorized_echo blue "🔍 Detected configuration type: $env_type"
    echo
    
    if [ "$env_type" = "env_file" ]; then
        secure_env_files
        migrate_env_file
    elif [ "$env_type" = "inline" ]; then
        migrate_inline_env
    else
        colorized_echo yellow "⚠️  Unknown configuration type, skipping migration"
        return 0
    fi
    
    echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 50))\033[0m"
}

# Функция для миграции .env файла
migrate_env_file() {
    local env_file="$ENV_FILE"
    
    if [ ! -f "$env_file" ]; then
        colorized_echo yellow "⚠️  .env file not found, skipping migration"
        return 0
    fi
    
    local needs_migration=false
    local has_app_port=false
    local has_ssl_cert=false
    
    # Проверяем наличие старых переменных
    if grep -q "^APP_PORT=" "$env_file"; then
        has_app_port=true
        needs_migration=true
    fi
    
    if grep -q "^SSL_CERT=" "$env_file"; then
        has_ssl_cert=true
        needs_migration=true
    fi
    
    if [ "$needs_migration" = false ]; then
        colorized_echo green "✅ .env file is up to date"
        colorized_echo blue "   No migration needed - all variables use new format:"
        colorized_echo blue "   • NODE_PORT (instead of APP_PORT)"
        colorized_echo blue "   • SECRET_KEY (instead of SSL_CERT)"
        return 0
    fi
    
    colorized_echo blue "🔄 Detected old environment variables in .env:"
    if [ "$has_app_port" = true ]; then
        colorized_echo yellow "   • APP_PORT → will be migrated to NODE_PORT"
    fi
    if [ "$has_ssl_cert" = true ]; then
        colorized_echo yellow "   • SSL_CERT → will be migrated to SECRET_KEY"
    fi
    echo
    colorized_echo blue "📝 Starting migration..."
    
    # Создаем backup
    local backup_file="${env_file}.backup.$(date +%Y%m%d_%H%M%S)"
    cp "$env_file" "$backup_file"
    chmod 600 "$backup_file"
    colorized_echo green "✅ Backup created: $backup_file"
    
    # Выполняем миграцию
    local temp_file=$(mktemp)
    
    while IFS= read -r line; do
        if [[ "$line" =~ ^APP_PORT= ]]; then
            # Заменяем APP_PORT на NODE_PORT
            echo "$line" | sed 's/^APP_PORT=/NODE_PORT=/' >> "$temp_file"
            colorized_echo green "  ✅ Migrated: APP_PORT → NODE_PORT"
        elif [[ "$line" =~ ^SSL_CERT= ]]; then
            # Заменяем SSL_CERT на SECRET_KEY
            echo "$line" | sed 's/^SSL_CERT=/SECRET_KEY=/' >> "$temp_file"
            colorized_echo green "  ✅ Migrated: SSL_CERT → SECRET_KEY"
        elif [[ "$line" =~ ^###[[:space:]]*APP[[:space:]]*### ]]; then
            # Заменяем заголовок секции
            echo "### NODE ###" >> "$temp_file"
        else
            echo "$line" >> "$temp_file"
        fi
    done < "$env_file"
    
    # Заменяем оригинальный файл
    mv "$temp_file" "$env_file"
    
    echo
    colorized_echo green "🎉 .env migration completed successfully!"
    colorized_echo blue "📋 Summary:"
    if [ "$has_app_port" = true ]; then
        colorized_echo green "   ✅ APP_PORT → NODE_PORT"
    fi
    if [ "$has_ssl_cert" = true ]; then
        colorized_echo green "   ✅ SSL_CERT → SECRET_KEY"
    fi
    colorized_echo blue "💾 Backup: $backup_file"
    echo
    colorized_echo yellow "⚠️  Note: Old variables are deprecated and will be removed in future versions"
    echo
    
    return 0
}

# Функция для миграции inline переменных в docker-compose.yml
migrate_inline_env() {
    local compose_file="$COMPOSE_FILE"
    
    if [ ! -f "$compose_file" ]; then
        colorized_echo yellow "⚠️  docker-compose.yml not found, skipping migration"
        return 0
    fi
    
    local needs_migration=false
    
    # Проверяем наличие старых переменных в docker-compose.yml
    if grep -A 10 "environment:" "$compose_file" | grep -q "APP_PORT\|SSL_CERT"; then
        needs_migration=true
    fi
    
    if [ "$needs_migration" = false ]; then
        colorized_echo green "✅ docker-compose.yml is up to date"
        colorized_echo blue "   No migration needed - all variables use new format:"
        colorized_echo blue "   • NODE_PORT (instead of APP_PORT)"
        colorized_echo blue "   • SECRET_KEY (instead of SSL_CERT)"
        return 0
    fi
    
    colorized_echo blue "🔄 Detected old environment variables in docker-compose.yml:"
    if grep -A 10 "environment:" "$compose_file" | grep -q "APP_PORT"; then
        colorized_echo yellow "   • APP_PORT → will be migrated to NODE_PORT"
    fi
    if grep -A 10 "environment:" "$compose_file" | grep -q "SSL_CERT"; then
        colorized_echo yellow "   • SSL_CERT → will be migrated to SECRET_KEY"
    fi
    echo
    colorized_echo blue "📝 Starting migration..."
    
    # Создаем backup
    local backup_file="${compose_file}.backup.$(date +%Y%m%d_%H%M%S)"
    cp "$compose_file" "$backup_file"
    colorized_echo green "✅ Backup created: $backup_file"
    
    # Выполняем миграцию
    local temp_file=$(mktemp)
    
    while IFS= read -r line; do
        if [[ "$line" =~ APP_PORT ]]; then
            # Заменяем APP_PORT на NODE_PORT
            echo "$line" | sed 's/APP_PORT/NODE_PORT/g' >> "$temp_file"
            colorized_echo green "  ✅ Migrated: APP_PORT → NODE_PORT"
        elif [[ "$line" =~ SSL_CERT ]]; then
            # Заменяем SSL_CERT на SECRET_KEY
            echo "$line" | sed 's/SSL_CERT/SECRET_KEY/g' >> "$temp_file"
            colorized_echo green "  ✅ Migrated: SSL_CERT → SECRET_KEY"
        else
            echo "$line" >> "$temp_file"
        fi
    done < "$compose_file"
    
    # Заменяем оригинальный файл
    mv "$temp_file" "$compose_file"
    
    echo
    colorized_echo green "🎉 docker-compose.yml migration completed successfully!"
    colorized_echo blue "💾 Backup: $backup_file"
    echo
    
    # Предлагаем мигрировать на .env файл
    colorized_echo blue "💡 Recommendation: Consider migrating to .env file for better security"
    colorized_echo blue "   Environment variables in docker-compose.yml are less secure"
    echo
    read -p "Do you want to migrate to .env file now? (y/n): " -r migrate_to_env
    
    if [[ $migrate_to_env =~ ^[Yy]$ ]]; then
        migrate_to_env_file
    else
        colorized_echo yellow "⚠️  Keeping inline environment variables"
    fi
    
    echo
    colorized_echo yellow "⚠️  Note: Old variables are deprecated and will be removed in future versions"
    echo
    
    return 0
}

# Функция для миграции inline переменных в .env файл
migrate_to_env_file() {
    colorized_echo blue "🔄 Migrating inline environment variables to .env file..."
    
    # Извлекаем переменные из docker-compose.yml
    local node_port=$(grep -A 10 "environment:" "$COMPOSE_FILE" 2>/dev/null | grep "NODE_PORT" | cut -d'=' -f2- | tr -d '"' | tr -d "'" | xargs)
    local secret_key=$(grep -A 10 "environment:" "$COMPOSE_FILE" 2>/dev/null | grep "SECRET_KEY" | cut -d'=' -f2- | tr -d '"' | tr -d "'" | xargs)
    
    # Создаем .env файл
    prepare_secret_file "$ENV_FILE"
    cat > "$ENV_FILE" <<EOL
### NODE ###
NODE_PORT=${node_port:-3000}

### XRAY ###
SECRET_KEY=$secret_key
EOL
    
    colorized_echo green "✅ .env file created: $ENV_FILE"
    
    # Обновляем docker-compose.yml для использования env_file
    local temp_file=$(mktemp)
    local in_environment_section=false
    local environment_indent=""
    
    while IFS= read -r line; do
        if [[ "$line" =~ ^[[:space:]]*environment:[[:space:]]*$ ]]; then
            in_environment_section=true
            environment_indent=$(echo "$line" | sed 's/environment:.*//' | grep -o '^[[:space:]]*')
            # Заменяем environment на env_file
            echo "${environment_indent}env_file:" >> "$temp_file"
            echo "${environment_indent}  - .env" >> "$temp_file"
            continue
        fi
        
        if [ "$in_environment_section" = true ]; then
            # Пропускаем строки с переменными окружения
            if [[ "$line" =~ ^[[:space:]]*-[[:space:]]*(NODE_PORT|SECRET_KEY|APP_PORT|SSL_CERT) ]]; then
                continue
            elif [[ "$line" =~ ^[[:space:]]*[A-Z_]+=.* ]]; then
                continue
            else
                in_environment_section=false
            fi
        fi
        
        if [ "$in_environment_section" = false ]; then
            echo "$line" >> "$temp_file"
        fi
    done < "$COMPOSE_FILE"
    
    # Заменяем оригинальный файл
    mv "$temp_file" "$COMPOSE_FILE"
    
    colorized_echo green "✅ docker-compose.yml updated to use .env file"
}

# ============================================
# Migration: Remove deprecated internal ports (v4.0.0)
# Since remnawave/node v2.5.0, SUPERVISORD_PORT and INTERNAL_REST_PORT
# are no longer used - they now use unix sockets internally
# ============================================
migrate_deprecated_ports() {
    local env_file="$ENV_FILE"
    local migrated=false
    local changes=""
    
    if [ ! -f "$env_file" ]; then
        return 0
    fi
    
    # Check for deprecated variables
    local has_supervisord_port=false
    local has_internal_rest_port=false
    
    if grep -q "^SUPERVISORD_PORT=" "$env_file" 2>/dev/null; then
        has_supervisord_port=true
    fi
    
    if grep -q "^INTERNAL_REST_PORT=" "$env_file" 2>/dev/null; then
        has_internal_rest_port=true
    fi
    
    if [ "$has_supervisord_port" = false ] && [ "$has_internal_rest_port" = false ]; then
        return 0
    fi
    
    echo
    colorized_echo cyan "🔄 Migration: Removing deprecated port configurations"
    echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 50))\033[0m"
    
    colorized_echo blue "   Since remnawave/node v2.5.0, internal communication uses unix sockets."
    colorized_echo blue "   The following deprecated variables will be removed from .env:"
    
    if [ "$has_supervisord_port" = true ]; then
        colorized_echo yellow "   • SUPERVISORD_PORT (now uses /run/supervisord.sock)"
    fi
    
    if [ "$has_internal_rest_port" = true ]; then
        colorized_echo yellow "   • INTERNAL_REST_PORT (now uses /run/remnawave-internal.sock)"
    fi
    
    echo
    
    # Create backup before modifying
    local backup_file="${env_file}.backup.$(date +%Y%m%d_%H%M%S)"
    cp "$env_file" "$backup_file"
    chmod 600 "$backup_file"
    
    # Remove deprecated variables
    if [ "$has_supervisord_port" = true ]; then
        sed -i '/^SUPERVISORD_PORT=/d' "$env_file"
        colorized_echo green "   ✅ Removed SUPERVISORD_PORT"
        migrated=true
    fi
    
    if [ "$has_internal_rest_port" = true ]; then
        sed -i '/^INTERNAL_REST_PORT=/d' "$env_file"
        colorized_echo green "   ✅ Removed INTERNAL_REST_PORT"
        migrated=true
    fi
    
    # Remove old comment section if exists
    sed -i '/^### Internal (local) ports$/d' "$env_file"
    
    # Update comment for XTLS_API_PORT if it exists
    if grep -q "^XTLS_API_PORT=" "$env_file"; then
        # Check if there's already the new comment above it
        if ! grep -q "^### Internal port" "$env_file"; then
            sed -i 's/^XTLS_API_PORT=/\n### Internal port (only XTLS_API_PORT is configurable since node v2.5.0)\nXTLS_API_PORT=/' "$env_file"
            # Remove any resulting double newlines
            sed -i '/^$/N;/^\n$/d' "$env_file"
        fi
    fi
    
    # Remove empty lines at the end of file and clean up
    sed -i -e :a -e '/^\n*$/{$d;N;ba' -e '}' "$env_file" 2>/dev/null || true
    
    if [ "$migrated" = true ]; then
        echo
        colorized_echo green "🎉 Migration completed successfully!"
        colorized_echo gray "   Backup saved: $backup_file"
        echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 50))\033[0m"
    fi
    
    return 0
}

# ============================================
# Migration: Add cap_add NET_ADMIN (v4.2.0)
# Since remnawave/node v2.6.0, NET_ADMIN capability is needed
# for IP Management features (view/drop user connections)
# ============================================
migrate_cap_add() {
    local compose_file="$COMPOSE_FILE"
    
    if [ ! -f "$compose_file" ]; then
        return 0
    fi
    
    # Check if cap_add with NET_ADMIN already exists (uncommented)
    if grep -qE "^[[:space:]]+cap_add:" "$compose_file" && \
       grep -qE "^[[:space:]]+-[[:space:]]*NET_ADMIN" "$compose_file"; then
        return 0
    fi
    
    echo
    colorized_echo cyan "🔄 Migration: Adding NET_ADMIN capability (remnawave/node v2.6.0+)"
    echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 50))\033[0m"
    
    colorized_echo blue "   NET_ADMIN capability enables IP Management features:"
    colorized_echo blue "   • View user connections from any node"
    colorized_echo blue "   • Drop user connections remotely"
    echo
    
    # Create backup before modifying
    local backup_file="${compose_file}.backup.$(date +%Y%m%d_%H%M%S)"
    cp "$compose_file" "$backup_file"
    
    # Determine indentation from docker-compose.yml
    local service_indent=$(get_service_property_indentation "$compose_file")
    local indent_type=""
    if [[ "$service_indent" =~ $'\t' ]]; then
        indent_type=$'\t'
    else
        indent_type="  "
    fi
    local item_indent="${service_indent}${indent_type}"
    
    local escaped_service_indent=$(escape_for_sed "$service_indent")
    
    # Add cap_add section before ulimits (or after restart: always as fallback)
    local inserted=false
    
    if grep -q "^${escaped_service_indent}ulimits:" "$compose_file"; then
        # Insert cap_add block before ulimits using temp file approach
        local temp_file=$(mktemp)
        local ulimits_found=false
        
        while IFS= read -r line; do
            if [[ "$line" =~ ^${service_indent}ulimits: ]] && [ "$ulimits_found" = false ]; then
                ulimits_found=true
                echo "${service_indent}cap_add:" >> "$temp_file"
                echo "${item_indent}- NET_ADMIN" >> "$temp_file"
            fi
            echo "$line" >> "$temp_file"
        done < "$compose_file"
        
        mv "$temp_file" "$compose_file"
        inserted=true
    elif grep -q "^${escaped_service_indent}restart:" "$compose_file"; then
        # Insert cap_add block after restart: always using temp file approach
        local temp_file=$(mktemp)
        
        while IFS= read -r line; do
            echo "$line" >> "$temp_file"
            if [[ "$line" =~ ^${service_indent}restart: ]]; then
                echo "${service_indent}cap_add:" >> "$temp_file"
                echo "${item_indent}- NET_ADMIN" >> "$temp_file"
            fi
        done < "$compose_file"
        
        mv "$temp_file" "$compose_file"
        inserted=true
    fi
    
    if [ "$inserted" = false ]; then
        colorized_echo yellow "⚠️  Could not find insertion point for cap_add"
        rm -f "$backup_file"
        return 1
    fi
    
    # Validate the modified file
    colorized_echo blue "   Validating docker-compose.yml..."
    if validate_compose_file "$compose_file"; then
        colorized_echo green "   ✅ cap_add: NET_ADMIN added successfully"
        colorized_echo gray "   Backup saved: $backup_file"
        cleanup_old_backups "$compose_file"
    else
        colorized_echo red "   ❌ Validation failed! Restoring backup..."
        if restore_backup "$backup_file" "$compose_file"; then
            colorized_echo green "   ✅ Backup restored"
        else
            colorized_echo red "   ❌ Failed to restore backup!"
        fi
        return 1
    fi
    
    echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 50))\033[0m"
    return 0
}

# ============================================
# Migration: /var/lib/$APP_NAME -> /var/log/$APP_NAME
# Handles log volumes, logrotate config, and log files
# ============================================
migrate_log_volumes() {
    local compose_file="$COMPOSE_FILE"
    local old_log_dir="/var/lib/$APP_NAME"
    local new_log_dir="$LOG_DIR"
    local migrated=false

    # Skip if old path doesn't exist anywhere
    if [ ! -f "$compose_file" ] && [ ! -d "$old_log_dir" ] && \
       ! grep -q "$old_log_dir" /etc/logrotate.d/remnanode 2>/dev/null; then
        return 0
    fi

    # Migrate docker-compose.yml volumes
    if [ -f "$compose_file" ]; then
        # Migrate active volume line
        if grep -q "$old_log_dir:$old_log_dir" "$compose_file" 2>/dev/null; then
            if [ "$migrated" = false ]; then
                echo
                colorized_echo cyan "🔄 Migration: Log path /var/lib -> /var/log"
                echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 50))\033[0m"
                migrated=true
            fi
            sed -i "s|$old_log_dir:$old_log_dir|$new_log_dir:$new_log_dir|g" "$compose_file"
            colorized_echo blue "   Migrated volume: $old_log_dir -> $new_log_dir"
        fi

        # Migrate commented volume line
        if grep -q "#.*- $old_log_dir:$old_log_dir" "$compose_file" 2>/dev/null; then
            if [ "$migrated" = false ]; then
                echo
                colorized_echo cyan "🔄 Migration: Log path /var/lib -> /var/log"
                echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 50))\033[0m"
                migrated=true
            fi
            sed -i "s|#\(.*- \)$old_log_dir:$old_log_dir|#\1$new_log_dir:$new_log_dir|g" "$compose_file"
            colorized_echo blue "   Migrated commented volume"
        fi
    fi

    # Migrate logrotate config
    local logrotate_config="/etc/logrotate.d/remnanode"
    if [ -f "$logrotate_config" ] && grep -q "$old_log_dir" "$logrotate_config" 2>/dev/null; then
        if [ "$migrated" = false ]; then
            echo
            colorized_echo cyan "🔄 Migration: Log path /var/lib -> /var/log"
            echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 50))\033[0m"
            migrated=true
        fi
        sed -i "s|$old_log_dir|$new_log_dir|g" "$logrotate_config"
        colorized_echo blue "   Migrated logrotate config"
    fi

    # Migrate log files
    if ls "$old_log_dir"/*.log 1>/dev/null 2>&1; then
        if [ "$migrated" = false ]; then
            echo
            colorized_echo cyan "🔄 Migration: Log path /var/lib -> /var/log"
            echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 50))\033[0m"
            migrated=true
        fi
        mkdir -p "$new_log_dir"
        mv "$old_log_dir"/*.log "$new_log_dir/"
        colorized_echo blue "   Migrated log files to $new_log_dir"
    fi

    if [ "$migrated" = true ]; then
        echo
        echo -e "\033[38;5;250m   Update your Xray config in the panel:\033[0m"
        echo -e "\033[38;5;8m   ┌──────────────────────────────────────────────────┐\033[0m"
        echo -e "\033[38;5;8m   │\033[0m  \033[38;5;213m\"log\"\033[0m: {                                       \033[38;5;8m│\033[0m"
        echo -e "\033[38;5;8m   │\033[0m      \033[38;5;213m\"error\"\033[0m: \033[38;5;113m\"$new_log_dir/error.log\"\033[0m,      \033[38;5;8m│\033[0m"
        echo -e "\033[38;5;8m   │\033[0m      \033[38;5;213m\"access\"\033[0m: \033[38;5;113m\"$new_log_dir/access.log\"\033[0m,    \033[38;5;8m│\033[0m"
        echo -e "\033[38;5;8m   │\033[0m      \033[38;5;213m\"loglevel\"\033[0m: \033[38;5;113m\"warning\"\033[0m                    \033[38;5;8m│\033[0m"
        echo -e "\033[38;5;8m   │\033[0m  }                                              \033[38;5;8m│\033[0m"
        echo -e "\033[38;5;8m   └──────────────────────────────────────────────────┘\033[0m"
        echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 50))\033[0m"
    fi

    return 0
}

# ============================================
# Audit: Check docker-compose.yml against current template (v4.2.0)
# - No inline environment vars → offer to regenerate from template
# - Has inline environment vars → only add missing cap_add silently
# ============================================
audit_compose_file() {
    local compose_file="$COMPOSE_FILE"
    
    if [ ! -f "$compose_file" ]; then
        return 0
    fi
    
    # Detect if user has inline environment variables in docker-compose.yml
    local has_inline_env=false
    if grep -qE "^[[:space:]]+environment:" "$compose_file"; then
        # Check that there are actual variable lines (not just the key)
        if grep -A 20 "environment:" "$compose_file" | grep -qE "^[[:space:]]+-[[:space:]]*[A-Z_]+=|^[[:space:]]+[A-Z_]+="; then
            has_inline_env=true
        fi
    fi
    
    # If user has inline environment: don't offer regeneration,
    # just ensure cap_add is present (migrate_cap_add already handles this)
    if [ "$has_inline_env" = true ]; then
        return 0
    fi
    
    # --- No inline env: check if file needs regeneration ---
    local needs_regen=false
    local issues=()
    
    # Check for deprecated 'version:' key
    if grep -qE "^version:" "$compose_file"; then
        needs_regen=true
        issues+=("deprecated 'version:' key")
    fi
    
    # Check for missing hostname
    if ! grep -qE "^[[:space:]]+hostname:" "$compose_file"; then
        needs_regen=true
        issues+=("missing 'hostname:'")
    fi
    
    # Check for missing cap_add: NET_ADMIN
    if ! (grep -qE "^[[:space:]]+cap_add:" "$compose_file" && \
          grep -qE "^[[:space:]]+-[[:space:]]*NET_ADMIN" "$compose_file"); then
        needs_regen=true
        issues+=("missing 'cap_add: NET_ADMIN'")
    fi
    
    # Check for missing ulimits
    if ! grep -qE "^[[:space:]]+ulimits:" "$compose_file"; then
        needs_regen=true
        issues+=("missing 'ulimits:'")
    fi
    
    # Check for missing network_mode: host
    if ! grep -qE "^[[:space:]]+network_mode:[[:space:]]*host" "$compose_file"; then
        needs_regen=true
        issues+=("missing 'network_mode: host'")
    fi
    
    if [ "$needs_regen" = false ]; then
        return 0
    fi
    
    echo
    colorized_echo cyan "🔍 Docker Compose Audit"
    echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 50))\033[0m"
    
    colorized_echo yellow "   ⚠️  Outdated docker-compose.yml detected:"
    for issue in "${issues[@]}"; do
        colorized_echo yellow "      • $issue"
    done
    echo
    
    colorized_echo blue "   Your docker-compose.yml can be regenerated from the current template."
    colorized_echo gray "   Kept: image, container name, volumes and env_file (.env)."
    colorized_echo yellow "   Anything else you added (ports, devices, logging, sysctls, extra"
    colorized_echo yellow "   services, ...) is NOT carried over. A timestamped backup is made first."
    local preview
    if preview=$(mktemp) && render_compose_template "$compose_file" "$preview"; then
        echo
        colorized_echo blue "   Proposed changes:"
        diff -u "$compose_file" "$preview" | sed 's/^/      /' || true
    fi
    rm -f "$preview"
    echo
    read -p "   Regenerate docker-compose.yml? [y/N]: " -r regen_choice
    
    if [[ $regen_choice =~ ^[Yy]$ ]]; then
        regenerate_compose_file
    else
        colorized_echo gray "   Skipped. You can manually edit: $APP_NAME edit"
    fi
    
    echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 50))\033[0m"
    return 0
}

# Render the current template into $2, carrying over from $1 only the image,
# container name and volumes (active and commented). Everything else in the
# old file (ports, devices, logging, sysctls, extra services, ...) is dropped.
render_compose_template() {
    local compose_file="$1" out="$2"

    # Extract current image
    local current_image=$(grep -E "image:.*remnawave/node" "$compose_file" 2>/dev/null | awk '{print $NF}' | tr -d '"' | tr -d "'" | head -1)
    if [ -z "$current_image" ]; then
        current_image="ghcr.io/remnawave/node:latest"
    fi
    
    # Extract current container name
    local current_container=$(grep -E "container_name:" "$compose_file" 2>/dev/null | awk '{print $NF}' | tr -d '"' | tr -d "'" | head -1)
    if [ -z "$current_container" ]; then
        current_container="$APP_NAME"
    fi
    
    # Extract existing volumes section (both active and commented)
    local volumes=()
    local commented_volumes=()
    local has_volumes_section=false
    local volumes_section_commented=false
    local in_volumes=false
    while IFS= read -r line; do
        # Uncommented volumes: key
        if [[ "$line" =~ ^[[:space:]]+volumes:[[:space:]]*$ ]]; then
            in_volumes=true
            has_volumes_section=true
            continue
        fi
        # Commented volumes: key (e.g. "    # volumes:")
        if [[ "$line" =~ ^[[:space:]]+#[[:space:]]*volumes:[[:space:]]*$ ]]; then
            in_volumes=true
            has_volumes_section=true
            volumes_section_commented=true
            continue
        fi
        if [ "$in_volumes" = true ]; then
            # Active volume entry
            if [[ "$line" =~ ^[[:space:]]+-[[:space:]] ]] && [[ ! "$line" =~ ^[[:space:]]*# ]]; then
                local vol_entry=$(echo "$line" | sed 's/^[[:space:]]*-[[:space:]]*//')
                volumes+=("$vol_entry")
            # Commented volume entry (e.g. "    #   - /path:/path" or "      # - /path:/path")
            elif [[ "$line" =~ ^[[:space:]]*#[[:space:]]*-[[:space:]] ]]; then
                local vol_entry=$(echo "$line" | sed 's/^[[:space:]]*#[[:space:]]*-[[:space:]]*//')
                commented_volumes+=("$vol_entry")
            # Empty line inside volumes section — skip
            elif [[ "$line" =~ ^[[:space:]]*$ ]]; then
                continue
            # Any other property means end of volumes
            else
                break
            fi
        fi
    done < "$compose_file"
    
    # Generate new docker-compose.yml from current template
    cat > "$out" <<EOL
services:
  remnanode:
    container_name: $current_container
    hostname: $current_container
    image: $current_image
    env_file:
      - .env
    network_mode: host
    restart: always
    cap_add:
      - NET_ADMIN
    ulimits:
      nofile:
        soft: 1048576
        hard: 1048576
EOL
    
    # Re-add volumes section
    if [ ${#volumes[@]} -gt 0 ]; then
        # Has active volumes — write them, plus any commented ones
        echo "    volumes:" >> "$out"
        for vol in "${volumes[@]}"; do
            echo "      - $vol" >> "$out"
        done
        for vol in "${commented_volumes[@]}"; do
            echo "      # - $vol" >> "$out"
        done
    elif [ ${#commented_volumes[@]} -gt 0 ]; then
        # Only commented volumes — preserve them
        echo "    # volumes:" >> "$out"
        for vol in "${commented_volumes[@]}"; do
            echo "    #   - $vol" >> "$out"
        done
    elif [ "$has_volumes_section" = false ]; then
        # No volumes section at all — add default commented template
        cat >> "$out" <<EOL
    # volumes:
    #   - $XRAY_FILE:/usr/local/bin/xray
    #   - $GEOIP_FILE:/usr/local/share/xray/geoip.dat
    #   - $GEOSITE_FILE:/usr/local/share/xray/geosite.dat
    #   - $LOG_DIR:$LOG_DIR
    #   - /dev/shm:/dev/shm  # Uncomment for selfsteal socket access
EOL
    fi
    
    return 0
}

# Regenerate docker-compose.yml from the template (see render_compose_template
# for what is kept), with a timestamped backup and validation + rollback.
regenerate_compose_file() {
    local compose_file="$COMPOSE_FILE"
    local rendered

    colorized_echo blue "   📝 Regenerating docker-compose.yml..."
    rendered=$(mktemp) || return 1
    if ! render_compose_template "$compose_file" "$rendered"; then
        rm -f "$rendered"
        return 1
    fi

    # Create backup
    local backup_file
    backup_file="${compose_file}.backup.$(date +%Y%m%d_%H%M%S)"
    cp "$compose_file" "$backup_file"
    colorized_echo green "   ✅ Backup: $backup_file"

    cat "$rendered" > "$compose_file"
    rm -f "$rendered"

    # Validate the regenerated file
    colorized_echo blue "   Validating regenerated docker-compose.yml..."
    if validate_compose_file "$compose_file"; then
        colorized_echo green "   ✅ docker-compose.yml regenerated successfully"
        colorized_echo green "   💾 Backup preserved: $backup_file"
    else
        colorized_echo red "   ❌ Validation failed! Restoring backup..."
        if restore_backup "$backup_file" "$compose_file"; then
            colorized_echo green "   ✅ Backup restored"
        else
            colorized_echo red "   ❌ Failed to restore backup!"
        fi
        return 1
    fi
    
    return 0
}

# Старая функция для обратной совместимости (теперь просто вызывает новую)
# migrate_env_variables() - уже определена выше

# update_command() {
#     check_running_as_root
#     if ! is_remnanode_installed; then
#         echo -e "\033[1;31m❌ RemnaNode not installed!\033[0m"
#         echo -e "\033[38;5;8m   Run '\033[38;5;15msudo $APP_NAME install\033[38;5;8m' first\033[0m"
#         exit 1
#     fi
    
#     detect_compose
    
#     echo -e "\033[1;37m🔄 Starting RemnaNode Update...\033[0m"
#     echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 50))\033[0m"
    
#     echo -e "\033[38;5;250m📝 Step 1:\033[0m Updating script..."
#     update_remnanode_script
#     echo -e "\033[1;32m✅ Script updated\033[0m"
    
#     echo -e "\033[38;5;250m📝 Step 2:\033[0m Pulling latest version..."
#     update_remnanode
#     echo -e "\033[1;32m✅ Image updated\033[0m"
    
#     echo -e "\033[38;5;250m📝 Step 3:\033[0m Restarting services..."
#     down_remnanode
#     up_remnanode
#     echo -e "\033[1;32m✅ Services restarted\033[0m"
    
#     echo
#     echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 50))\033[0m"
#     echo -e "\033[1;37m🎉 RemnaNode updated successfully!\033[0m"
#     echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 50))\033[0m"
# }



update_command() {
    check_running_as_root
    if ! is_remnanode_installed; then
        echo -e "\033[1;31m❌ RemnaNode not installed!\033[0m"
        echo -e "\033[38;5;8m   Run '\033[38;5;15msudo $APP_NAME install\033[38;5;8m' first\033[0m"
        exit 1
    fi
    
    detect_compose
    
    echo -e "\033[1;37m🔄 Starting RemnaNode Update Check...\033[0m"
    echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 50))\033[0m"
    
    # Проверяем и обновляем скрипт ПЕРВЫМ ДЕЛОМ
    echo -e "\033[38;5;250m📝 Step 1:\033[0m Checking script version..."
    # Applies a newer script and re-execs into it with the same arguments — no
    # prompt, no "please run update again". Migrations only ship with the script,
    # so running an update from an outdated copy is never the right outcome.
    ensure_latest_script
    echo

    # Определяем используемый тег из docker-compose.yml
    local current_tag="latest"
    if [ -f "$COMPOSE_FILE" ]; then
        current_tag=$(grep -E "image:.*remnawave/node:" "$COMPOSE_FILE" | sed 's/.*remnawave\/node://' | tr -d '"' | tr -d "'" | xargs)
        if [ -z "$current_tag" ]; then
            current_tag="latest"
        fi
    fi
    
    # Determine registry from compose file (ghcr.io or Docker Hub) — needed both
    # for the optional --tag re-pin below and for the image lookups further down.
    local image_name
    if grep -q "ghcr.io/remnawave/node" "$COMPOSE_FILE" 2>/dev/null; then
        image_name="ghcr.io/remnawave/node"
    else
        image_name="remnawave/node"
    fi

    # `update --tag X` re-pins the compose image. This is the escape hatch out of
    # the SNI-gated 3.3.x line for anyone still on panel 3.2.x.
    #
    # The target tag is what the node will actually run, so it — not the tag
    # currently in the file — is what the panel-compat gate has to judge. The
    # gate therefore runs BEFORE anything is written: declining must leave the
    # installation exactly as it was.
    local requested_tag="$current_tag"
    local tag_repinned=false
    if [ -n "$NODE_IMAGE_TAG" ] && [ "$NODE_IMAGE_TAG" != "$current_tag" ]; then
        requested_tag="$NODE_IMAGE_TAG"
    fi

    echo -e "\033[38;5;250m🏷️  Current tag:\033[0m \033[38;5;15m$current_tag\033[0m"
    if [ "$requested_tag" != "$current_tag" ]; then
        echo -e "\033[38;5;250m🏷️  Requested tag:\033[0m \033[38;5;15m$requested_tag\033[0m"
    fi

    # node 3.3.x only talks to panel 3.3.0+ (derived-SNI TLS gate) — confirm once,
    # BEFORE anything is pulled or rewritten, so a wrong answer costs nothing.
    if ! confirm_panel_supports_sni "$requested_tag" "update"; then
        exit 0
    fi

    if [ "$requested_tag" != "$current_tag" ]; then
        if ! verify_node_tag_exists "$image_name" "$requested_tag"; then
            echo -e "\033[1;31m❌ Image ${image_name}:${requested_tag} was not found in the registry.\033[0m"
            exit 1
        fi

        cp "$COMPOSE_FILE" "${COMPOSE_FILE}.backup.$(date +%Y%m%d_%H%M%S)"
        sed -i -E "s|(image:[[:space:]]*)([^[:space:]]*remnawave/node):[^[:space:]\"']*|\1\2:${requested_tag}|" "$COMPOSE_FILE"

        # Confirm the rewrite actually landed — a compose file with an unexpected
        # image line would otherwise be reported as re-pinned while unchanged.
        local repinned_tag
        repinned_tag=$(grep -E "image:.*remnawave/node:" "$COMPOSE_FILE" | sed 's/.*remnawave\/node://' | tr -d '"' | tr -d "'" | xargs)
        if [ "$repinned_tag" != "$requested_tag" ]; then
            echo -e "\033[1;31m❌ Could not re-pin the image in $COMPOSE_FILE (still '${repinned_tag:-unknown}')\033[0m"
            echo -e "\033[38;5;244m   Edit the 'image:' line by hand, then re-run the update.\033[0m"
            exit 1
        fi

        echo -e "\033[1;32m✅ Re-pinned node image:\033[0m \033[38;5;15m${image_name}:${requested_tag}\033[0m"
        current_tag="$requested_tag"
        tag_repinned=true
    fi

    # Получаем локальную версию образа
    echo -e "\033[38;5;250m📝 Step 2:\033[0m Checking local image version..."
    local local_image_id=""
    local local_created=""

    if docker images ${image_name}:$current_tag --format "table {{.ID}}\t{{.CreatedAt}}" | grep -v "IMAGE ID" > /dev/null 2>&1; then
        local_image_id=$(docker images ${image_name}:$current_tag --format "{{.ID}}" | head -1)
        local_created=$(docker images ${image_name}:$current_tag --format "{{.CreatedAt}}" | head -1 | cut -d' ' -f1,2)
        
        echo -e "\033[1;32m✅ Local image found\033[0m"
        echo -e "\033[38;5;8m   Image ID: $local_image_id\033[0m"
        echo -e "\033[38;5;8m   Created: $local_created\033[0m"
    else
        echo -e "\033[1;33m⚠️  Local image not found\033[0m"
        local_image_id="none"
    fi
    
    # Проверяем обновления через docker pull
    echo -e "\033[38;5;250m📝 Step 3:\033[0m Checking for updates with docker pull..."
    
    # Сохраняем текущий образ ID для сравнения
    local old_image_id="$local_image_id"
    
    # Запускаем docker pull
    if $COMPOSE -f $COMPOSE_FILE pull --quiet 2>/dev/null; then
        # Проверяем, изменился ли ID образа после pull
        local new_image_id=$(docker images ${image_name}:$current_tag --format "{{.ID}}" | head -1)
        
        local needs_update=false
        local update_reason=""
        
        if [ "$old_image_id" = "none" ]; then
            needs_update=true
            update_reason="Local image not found, downloaded new version"
            echo -e "\033[1;33m🔄 New image downloaded\033[0m"
        elif [ "$old_image_id" != "$new_image_id" ]; then
            needs_update=true
            update_reason="New version downloaded via docker pull"
            echo -e "\033[1;33m🔄 New version detected and downloaded\033[0m"
        else
            needs_update=false
            update_reason="Already up to date (verified via docker pull)"
            echo -e "\033[1;32m✅ Already up to date\033[0m"
        fi
    else
        echo -e "\033[1;33m⚠️  Docker pull failed, assuming update needed\033[0m"
        local needs_update=true
        local update_reason="Unable to verify current version"
        local new_image_id="$old_image_id"
    fi

    # The pull comparison only answers "did the image behind this tag change".
    # It says nothing about whether the RUNNING container is built from it, so
    # two cases would otherwise end in a silent no-op:
    #   • `update --tag X` where X is already in the local image store
    #   • an earlier update that pulled but was interrupted before the restart
    # Reconcile against the container itself.
    if [ "$needs_update" = false ]; then
        local running_image_id=""
        running_image_id=$(docker inspect -f '{{.Image}}' "$APP_NAME" 2>/dev/null | sed 's/^sha256://' | cut -c1-12)
        local target_image_id="$new_image_id"

        if [ "$tag_repinned" = true ]; then
            needs_update=true
            update_reason="Image re-pinned to ${current_tag}"
            echo -e "\033[1;33m🔄 Re-pinned to ${current_tag} — container must be recreated\033[0m"
        elif [ -n "$running_image_id" ] && [ -n "$target_image_id" ] && \
             [ "$target_image_id" != "none" ] && [ "$running_image_id" != "$target_image_id" ]; then
            needs_update=true
            update_reason="Running container does not match ${image_name}:${current_tag}"
            echo -e "\033[1;33m🔄 Running container is out of sync with the compose image\033[0m"
        fi
    fi
    
    echo
    echo -e "\033[1;37m📊 Update Analysis:\033[0m"
    echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 40))\033[0m"
    
    if [ "$needs_update" = true ]; then
        echo -e "\033[1;33m🔄 Update Available\033[0m"
        echo -e "\033[38;5;250m   Reason: \033[38;5;15m$update_reason\033[0m"
        echo
        
        # Автоматически продолжаем, когда решение уже принято: новая версия
        # скачана, пользователь явно задал --tag, или контейнер рассинхронизирован
        # с compose-файлом (в последних двух случаях спрашивать нечего).
        if [[ "$update_reason" == *"downloaded"* ]] || [ "$tag_repinned" = true ] || \
           [[ "$update_reason" == *"does not match"* ]] || [ "$FORCE_MODE" == "true" ] || [ ! -t 0 ]; then
            echo -e "\033[1;37m🚀 Proceeding with update...\033[0m"
        else
            read -p "Do you want to proceed with the update? (y/n): " -r confirm_update
            if [[ ! $confirm_update =~ ^[Yy]$ ]]; then
                echo -e "\033[1;31m❌ Update cancelled by user\033[0m"
                exit 0
            fi
        fi
        
        echo
        echo -e "\033[1;37m🚀 Performing Update...\033[0m"
        echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 40))\033[0m"
        
        # Проверяем и мигрируем переменные окружения
        echo -e "\033[38;5;250m📝 Step 4:\033[0m Checking environment variables..."
        migrate_env_variables
        
        # Миграция устаревших портов (v4.0.0+)
        migrate_deprecated_ports

        # Миграция cap_add NET_ADMIN (v4.2.0+)
        migrate_cap_add

        # Миграция log volumes /var/lib -> /var/log (v4.3.0+)
        migrate_log_volumes
        
        # Аудит docker-compose.yml на соответствие актуальному шаблону
        audit_compose_file
        
        # Проверяем, запущен ли контейнер
        local was_running=false
        if is_remnanode_up; then
            was_running=true
            echo -e "\033[38;5;250m📝 Step 5:\033[0m Stopping running container..."
            if down_remnanode; then
                echo -e "\033[1;32m✅ Container stopped\033[0m"
            else
                echo -e "\033[1;31m❌ Failed to stop container\033[0m"
                exit 1
            fi
        else
            echo -e "\033[38;5;250m📝 Step 5:\033[0m Container not running, skipping stop..."
        fi
        
        # Загружаем образ только если еще не загружен
        if [[ "$update_reason" != *"downloaded"* ]]; then
            echo -e "\033[38;5;250m📝 Step 6:\033[0m Pulling latest image..."
            if update_remnanode; then
                echo -e "\033[1;32m✅ Image updated\033[0m"
                # Обновляем ID образа
                new_image_id=$(docker images ${image_name}:$current_tag --format "{{.ID}}" | head -1)
            else
                echo -e "\033[1;31m❌ Failed to pull image\033[0m"
                
                # Если контейнер был запущен, пытаемся его восстановить
                if [ "$was_running" = true ]; then
                    echo -e "\033[38;5;250m🔄 Attempting to restore service...\033[0m"
                    up_remnanode
                fi
                exit 1
            fi
        else
            echo -e "\033[38;5;250m📝 Step 6:\033[0m Image already updated during check\033[0m"
        fi
        
        # Запускаем контейнер только если он был запущен ранее
        if [ "$was_running" = true ]; then
            echo -e "\033[38;5;250m📝 Step 7:\033[0m Starting updated container..."
            if up_remnanode; then
                echo -e "\033[1;32m✅ Container started\033[0m"
            else
                echo -e "\033[1;31m❌ Failed to start container\033[0m"
                exit 1
            fi
        else
            echo -e "\033[38;5;250m📝 Step 7:\033[0m Container was not running, leaving it stopped..."
        fi
        
        # Показываем финальную информацию
        echo
        echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 50))\033[0m"
        echo -e "\033[1;37m🎉 RemnaNode updated successfully!\033[0m"
        
        # Получаем актуальную информацию об образе
        local final_image_id=$(docker images ${image_name}:$current_tag --format "{{.ID}}" | head -1)
        local final_created=$(docker images ${image_name}:$current_tag --format "{{.CreatedAt}}" | head -1 | cut -d' ' -f1,2)
        
        # Fallback если не нашли по полному имени
        if [ -z "$final_image_id" ]; then
            final_image_id=$(docker images --format "{{.ID}}" | head -1)
            final_created=$(docker images --format "{{.CreatedAt}}" | head -1 | cut -d' ' -f1,2)
        fi
        
        # Получаем версию RemnaNode из контейнера
        local node_version="N/A"
        if [ "$was_running" = true ]; then
            node_version=$(get_remnanode_version 2>/dev/null || echo "N/A")
        fi
        
        echo -e "\033[1;37m📋 Update Summary:\033[0m"
        echo -e "\033[38;5;250m   RemnaNode: \033[38;5;15mv${node_version}\033[0m"
        echo -e "\033[38;5;250m   Image ID:  \033[38;5;8m${final_image_id:-N/A}\033[0m"
        echo -e "\033[38;5;250m   Created:   \033[38;5;15m${final_created:-N/A}\033[0m"
        echo -e "\033[38;5;250m   Script:    \033[38;5;15mv$SCRIPT_VERSION\033[0m"
        
        if [ "$was_running" = true ]; then
            echo -e "\033[38;5;250m   Status:    \033[1;32mRunning\033[0m"
        else
            echo -e "\033[38;5;250m   Status:    \033[1;33mStopped\033[0m"
            echo -e "\033[38;5;8m   Use '\033[38;5;15msudo $APP_NAME up\033[38;5;8m' to start\033[0m"
        fi
        
        echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 50))\033[0m"
        
    else
        echo -e "\033[1;32m✅ Already Up to Date\033[0m"
        echo -e "\033[38;5;250m   Reason: \033[38;5;15m$update_reason\033[0m"
        echo
        
        echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 40))\033[0m"
        echo -e "\033[1;37m📊 Current Status:\033[0m"
        
        echo -e "\033[38;5;250m   Script:    \033[38;5;15mv$SCRIPT_VERSION\033[0m"
        
        if is_remnanode_up; then
            echo -e "\033[38;5;250m   Container: \033[1;32mRunning ✅\033[0m"
        else
            echo -e "\033[38;5;250m   Container: \033[1;33mStopped ⏹️\033[0m"
            echo -e "\033[38;5;8m   Use '\033[38;5;15msudo $APP_NAME up\033[38;5;8m' to start\033[0m"
        fi
        
        echo -e "\033[38;5;250m   Image Tag: \033[38;5;15m$current_tag\033[0m"
        echo -e "\033[38;5;250m   Image ID:  \033[38;5;15m$local_image_id\033[0m"
        echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 40))\033[0m"
    fi
}

identify_the_operating_system_and_architecture() {
    if [[ "$(uname)" == 'Linux' ]]; then
        case "$(uname -m)" in
            'i386' | 'i686') ARCH='32' ;;
            'amd64' | 'x86_64') ARCH='64' ;;
            'armv5tel') ARCH='arm32-v5' ;;
            'armv6l') ARCH='arm32-v6'; grep Features /proc/cpuinfo | grep -qw 'vfp' || ARCH='arm32-v5' ;;
            'armv7' | 'armv7l') ARCH='arm32-v7a'; grep Features /proc/cpuinfo | grep -qw 'vfp' || ARCH='arm32-v5' ;;
            'armv8' | 'aarch64') ARCH='arm64-v8a' ;;
            'mips') ARCH='mips32' ;;
            'mipsle') ARCH='mips32le' ;;
            'mips64') ARCH='mips64'; lscpu | grep -q "Little Endian" && ARCH='mips64le' ;;
            'mips64le') ARCH='mips64le' ;;
            'ppc64') ARCH='ppc64' ;;
            'ppc64le') ARCH='ppc64le' ;;
            'riscv64') ARCH='riscv64' ;;
            's390x') ARCH='s390x' ;;
            *) echo "error: The architecture is not supported."; exit 1 ;;
        esac
    else
        echo "error: This operating system is not supported."
        exit 1
    fi
}

# Функция для проверки, примонтирован ли Xray файл в контейнер
is_xray_mounted() {
    if [ ! -f "$COMPOSE_FILE" ]; then
        return 1
    fi
    
    # Проверяем, есть ли активная (не закомментированная) строка с монтированием xray
    if grep -v "^[[:space:]]*#" "$COMPOSE_FILE" | grep -q "$XRAY_FILE"; then
        return 0
    else
        return 1
    fi
}

get_current_xray_core_version() {
    # Сначала проверяем, примонтирован ли Xray в контейнер
    if is_xray_mounted && [ -f "$XRAY_FILE" ]; then
        # Xray примонтирован, получаем версию из локального файла
        # Присваивание как условие if: при set -e «голое» version_output=$(...)
        # с ненулевым кодом завершило бы скрипт до проверки [ $? -eq 0 ].
        if version_output=$("$XRAY_FILE" -version 2>/dev/null); then
            version=$(echo "$version_output" | head -n1 | awk '{print $2}')
            echo "$version (external)"
            return 0
        fi
    fi
    
    # Если Xray не примонтирован или файл не работает, проверяем встроенную версию в контейнере
    local container_version=$(get_container_xray_version 2>/dev/null)
    if [ "$container_version" != "unknown" ] && [ -n "$container_version" ]; then
        echo "$container_version (built-in)"
        return 0
    fi
    
    echo "Not installed"
    return 1
}

get_xray_core() {
    identify_the_operating_system_and_architecture
    clear
    
    validate_version() {
        local version="$1"
        local response=$(curl -s "https://api.github.com/repos/XTLS/Xray-core/releases/tags/$version")
        if echo "$response" | grep -q '"message": "Not Found"'; then
            echo "invalid"
        else
            echo "valid"
        fi
    }
    
    print_menu() {
        clear
        
        # Заголовок в монохромном стиле
        echo -e "\033[1;37m⚡ Xray-core Installer\033[0m \033[38;5;8mVersion Manager\033[0m \033[38;5;244mv$SCRIPT_VERSION\033[0m"
        echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 70))\033[0m"
        echo
        
        # Текущая версия
        # || true: функция возвращает 1, когда Xray не установлен (контейнер
        # остановлен / не примонтирован). Без защиты set -e (стр. 3) молча убил
        # бы скрипт прямо здесь — баннер уже показан, а меню не появляется.
        current_version=$(get_current_xray_core_version || true)
        echo -e "\033[1;37m🌐 Current Status:\033[0m"
        printf "   \033[38;5;15m%-15s\033[0m \033[38;5;250m%s\033[0m\n" "Xray Version:" "$current_version"
        printf "   \033[38;5;15m%-15s\033[0m \033[38;5;250m%s\033[0m\n" "Architecture:" "$ARCH"
        
        # Показываем путь установки только если Xray примонтирован
        if is_xray_mounted; then
            printf "   \033[38;5;15m%-15s\033[0m \033[38;5;250m%s\033[0m\n" "Install Path:" "$XRAY_FILE"
            printf "   \033[38;5;15m%-15s\033[0m \033[1;32m%s\033[0m\n" "Mount Status:" "✅ Mounted to container"
        else
            printf "   \033[38;5;15m%-15s\033[0m \033[38;5;244m%s\033[0m\n" "Mount Status:" "⚪ Using built-in version"
        fi
        echo
        
        # Показываем режим выбора релизов
        echo -e "\033[1;37m🎯 Release Mode:\033[0m"
        if [ "$show_prereleases" = true ]; then
            printf "   \033[38;5;15m%-15s\033[0m \033[38;5;250m%s\033[0m \033[38;5;244m(Including Pre-releases)\033[0m\n" "Current:" "All Releases"
        else
            printf "   \033[38;5;15m%-15s\033[0m \033[38;5;250m%s\033[0m \033[1;37m(Stable Only)\033[0m\n" "Current:" "Stable Releases"
        fi
        echo
        
        # Доступные версии с метками
        echo -e "\033[1;37m🚀 Available Versions:\033[0m"
        for ((i=0; i<${#versions[@]}; i++)); do
            local version_num=$((i + 1))
            local version_name="${versions[i]}"
            local is_prerelease="${prereleases[i]}"
            
            # Определяем тип релиза и используем echo вместо printf
            if [ "$is_prerelease" = "true" ]; then
                echo -e "   \033[38;5;15m${version_num}:\033[0m \033[38;5;250m${version_name}\033[0m \033[38;5;244m(Pre-release)\033[0m"
            elif [ $i -eq 0 ] && [ "$is_prerelease" = "false" ]; then
                echo -e "   \033[38;5;15m${version_num}:\033[0m \033[38;5;250m${version_name}\033[0m \033[1;37m(Latest Stable)\033[0m"
            else
                echo -e "   \033[38;5;15m${version_num}:\033[0m \033[38;5;250m${version_name}\033[0m \033[38;5;8m(Stable)\033[0m"
            fi
        done
        echo
        
        # Опции
        echo -e "\033[1;37m🔧 Options:\033[0m"
        printf "   \033[38;5;15m%-3s\033[0m %s\n" "M:" "📝 Enter version manually"
        if [ "$show_prereleases" = true ]; then
            printf "   \033[38;5;15m%-3s\033[0m %s\n" "S:" "🔒 Show stable releases only"
        else
            printf "   \033[38;5;15m%-3s\033[0m %s\n" "A:" "🧪 Show all releases (including pre-releases)"
        fi
        printf "   \033[38;5;15m%-3s\033[0m %s\n" "R:" "🔄 Refresh version list"
        printf "   \033[38;5;15m%-3s\033[0m %s\n" "D:" "🏠 Restore to container default Xray"
        printf "   \033[38;5;15m%-3s\033[0m %s\n" "Q:" "❌ Quit installer"
        echo
        
        echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 70))\033[0m"
        echo -e "\033[1;37m📖 Usage:\033[0m"
        echo -e "   Choose a number \033[38;5;15m(1-${#versions[@]})\033[0m, \033[38;5;15mM\033[0m for manual, \033[38;5;15mA/S\033[0m to toggle releases, \033[38;5;15mD\033[0m to restore default, or \033[38;5;15mQ\033[0m to quit"
        echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 70))\033[0m"
    }
    
    fetch_versions() {
        local include_prereleases="$1"
        echo -e "\033[1;37m🔍 Fetching Xray-core versions...\033[0m"
        
        if [ "$include_prereleases" = true ]; then
            echo -e "\033[38;5;8m   Including pre-releases...\033[0m"
            latest_releases=$(curl -s "https://api.github.com/repos/XTLS/Xray-core/releases?per_page=8")
        else
            echo -e "\033[38;5;8m   Stable releases only...\033[0m"
            # XTLS помечает большинство релизов как pre-release: последний
            # стабильный тег может находиться глубоко в списке (15+ записей).
            # При маленькой per_page в выборку попадают только pre-release, и
            # фильтр ниже не находит ни одной стабильной версии.
            latest_releases=$(curl -s "https://api.github.com/repos/XTLS/Xray-core/releases?per_page=100")
        fi
        
        if [ -z "$latest_releases" ] || echo "$latest_releases" | grep -q '"message":'; then
            echo -e "\033[1;31m❌ Failed to fetch versions. Please check your internet connection.\033[0m"
            return 1
        fi
        
        # Парсим JSON и извлекаем нужную информацию
        versions=()
        prereleases=()
        
        # Извлекаем данные с помощью более надежного парсинга
        local temp_file=$(mktemp)
        echo "$latest_releases" | grep -E '"(tag_name|prerelease)"' > "$temp_file"
        
        local current_version=""
        local count=0
        local max_count=6
        
        while IFS= read -r line; do
            if [[ "$line" =~ \"tag_name\":[[:space:]]*\"([^\"]+)\" ]]; then
                current_version="${BASH_REMATCH[1]}"
            elif [[ "$line" =~ \"prerelease\":[[:space:]]*(true|false) ]]; then
                local is_prerelease="${BASH_REMATCH[1]}"
                
                # Если не показываем pre-releases, пропускаем их
                if [ "$include_prereleases" = false ] && [ "$is_prerelease" = "true" ]; then
                    current_version=""
                    continue
                fi
                
                # Добавляем версию в массивы
                if [ -n "$current_version" ] && [ $count -lt $max_count ]; then
                    versions+=("$current_version")
                    prereleases+=("$is_prerelease")
                    count=$((count + 1))
                fi
                current_version=""
            fi
        done < "$temp_file"
        
        rm "$temp_file"
        
        if [ ${#versions[@]} -eq 0 ]; then
            echo -e "\033[1;31m❌ No versions found.\033[0m"
            return 1
        fi
        
        echo -e "\033[1;32m✅ Found ${#versions[@]} versions\033[0m"
        return 0
    }
    
    # Инициализация: show all releases, newest first — the same choice
    # install_latest_xray_core makes. The newest node needs the newest Xray-core,
    # which XTLS usually ships as a pre-release; the latest stable is too old.
    # S still switches to stable releases only.
    local show_prereleases=true

    # Первоначальная загрузка версий
    fetch_versions "$show_prereleases" || exit 1

    while true; do
        print_menu
        echo -n -e "\033[1;37m> \033[0m"
        read choice
        
        if [[ "$choice" =~ ^[1-9][0-9]*$ ]] && [ "$choice" -le "${#versions[@]}" ]; then
            choice=$((choice - 1))
            selected_version=${versions[choice]}
            local selected_prerelease=${prereleases[choice]}
            
            echo
            if [ "$selected_prerelease" = "true" ]; then
                echo -e "\033[1;33m⚠️  Selected pre-release version: \033[1;37m$selected_version\033[0m"
                echo -e "\033[38;5;8m   XTLS ships most releases as pre-releases, and the current node needs a recent one.\033[0m"
                echo -e "\033[38;5;8m   The previous binary is kept as xray.bak in case you need to roll back.\033[0m"
                read -p "Are you sure you want to continue? (y/n): " -r confirm_prerelease
                if [[ ! $confirm_prerelease =~ ^[Yy]$ ]]; then
                    echo -e "\033[1;31m❌ Installation cancelled.\033[0m"
                    continue
                fi
            else
                echo -e "\033[1;32m✅ Selected stable version: \033[1;37m$selected_version\033[0m"
            fi
            break
            
        elif [ "$choice" == "M" ] || [ "$choice" == "m" ]; then
            echo
            echo -e "\033[1;37m📝 Manual Version Entry:\033[0m"
            while true; do
                echo -n -e "\033[38;5;8mEnter version (e.g., v1.8.4): \033[0m"
                read custom_version
                
                if [ -z "$custom_version" ]; then
                    echo -e "\033[1;31m❌ Version cannot be empty. Please try again.\033[0m"
                    continue
                fi
                
                echo -e "\033[1;37m🔍 Validating version $custom_version...\033[0m"
                if [ "$(validate_version "$custom_version")" == "valid" ]; then
                    selected_version="$custom_version"
                    echo -e "\033[1;32m✅ Version $custom_version is valid!\033[0m"
                    break 2
                else
                    echo -e "\033[1;31m❌ Version $custom_version not found. Please try again.\033[0m"
                    echo -e "\033[38;5;8m   Hint: Check https://github.com/XTLS/Xray-core/releases\033[0m"
                    echo
                fi
            done
            
        elif [ "$choice" == "A" ] || [ "$choice" == "a" ]; then
            if [ "$show_prereleases" = false ]; then
                show_prereleases=true
                if ! fetch_versions "$show_prereleases"; then
                    show_prereleases=false
                    continue
                fi
            fi
            
        elif [ "$choice" == "S" ] || [ "$choice" == "s" ]; then
            if [ "$show_prereleases" = true ]; then
                show_prereleases=false
                if ! fetch_versions "$show_prereleases"; then
                    show_prereleases=true
                    continue
                fi
            fi
            
        elif [ "$choice" == "R" ] || [ "$choice" == "r" ]; then
            if ! fetch_versions "$show_prereleases"; then
                continue
            fi
            
        elif [ "$choice" == "D" ] || [ "$choice" == "d" ]; then
            echo
            echo -e "\033[1;33m🏠 Restore to Container Default Xray\033[0m"
            echo -e "\033[38;5;8m   This will remove external Xray mount and use the version built into the container.\033[0m"
            echo
            read -p "Are you sure you want to restore to container default? (y/n): " -r confirm_restore
            if [[ $confirm_restore =~ ^[Yy]$ ]]; then
                restore_to_container_default
                echo
                echo -n -e "\033[38;5;8mPress Enter to continue...\033[0m"
                read
            else
                echo -e "\033[1;31m❌ Restore cancelled.\033[0m"
                echo
                echo -n -e "\033[38;5;8mPress Enter to continue...\033[0m"
                read
            fi
            
        elif [ "$choice" == "Q" ] || [ "$choice" == "q" ]; then
            echo
            echo -e "\033[1;31m❌ Installation cancelled by user.\033[0m"
            exit 0
            
        else
            echo
            echo -e "\033[1;31m❌ Invalid choice: '$choice'\033[0m"
            echo -e "\033[38;5;8m   Please enter a number between 1-${#versions[@]}, M for manual, A/S to toggle releases, R to refresh, D to restore default, or Q to quit.\033[0m"
            echo
            echo -n -e "\033[38;5;8mPress Enter to continue...\033[0m"
            read
        fi
    done
    
    echo
    echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 60))\033[0m"
    echo -e "\033[1;37m🚀 Starting Installation\033[0m"
    echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 60))\033[0m"
    
    # Проверка и установка unzip
    if ! dpkg -s unzip >/dev/null 2>&1; then
        echo -e "\033[1;37m📦 Installing required packages...\033[0m"
        detect_os
        install_package unzip
        echo -e "\033[1;32m✅ Packages installed successfully\033[0m"
    fi
    
    # Download, verify and swap in one step; the live binary is only replaced
    # by one that has passed the checksum and actually runs.
    if ! install_xray_release "$selected_version"; then
        echo -e "\033[1;31m❌ Xray-core $selected_version was not installed.\033[0m"
        echo -e "\033[38;5;8m   Please check your internet connection or try a different version.\033[0m"
        exit 1
    fi

    # Финальное сообщение
    echo
    echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 60))\033[0m"
    echo -e "\033[1;37m🎉 Installation Complete!\033[0m"

    # Информация об установке
    echo -e "\033[1;37m📋 Installation Details:\033[0m"
    printf "   \033[38;5;15m%-15s\033[0m \033[38;5;250m%s\033[0m\n" "Version:" "$selected_version"
    printf "   \033[38;5;15m%-15s\033[0m \033[38;5;250m%s\033[0m\n" "Running Version:" "${XRAY_INSTALLED_VERSION:-unknown}"
    printf "   \033[38;5;15m%-15s\033[0m \033[38;5;250m%s\033[0m\n" "Architecture:" "$ARCH"
    printf "   \033[38;5;15m%-15s\033[0m \033[38;5;250m%s\033[0m\n" "Install Path:" "$XRAY_FILE"
    printf "   \033[38;5;15m%-15s\033[0m \033[38;5;250m%s\033[0m\n" "File Size:" "$(du -h "$XRAY_FILE" | cut -f1)"
    echo
}



# Функция для создания резервной копии файла
create_backup() {
    local file="$1"
    local backup_file="${file}.backup.$(date +%Y%m%d_%H%M%S)"
    
    if [ -f "$file" ]; then
        cp "$file" "$backup_file"
        echo "$backup_file"
        return 0
    else
        return 1
    fi
}

# Функция для восстановления из резервной копии
restore_backup() {
    local backup_file="$1"
    local original_file="$2"
    
    if [ -f "$backup_file" ]; then
        cp "$backup_file" "$original_file"
        return 0
    else
        return 1
    fi
}

# Функция для проверки валидности docker-compose файла
validate_compose_file() {
    local compose_file="$1"
    
    if [ ! -f "$compose_file" ]; then
        return 1
    fi
    

    local current_dir=$(pwd)
    

    cd "$(dirname "$compose_file")"
    

    if command -v docker >/dev/null 2>&1; then

        detect_compose
        
        # Проверяем синтаксис файла
        if $COMPOSE config >/dev/null 2>&1; then
            cd "$current_dir"
            return 0
        else

            colorized_echo red "Docker Compose validation errors:"
            $COMPOSE config 2>&1 | head -10
            cd "$current_dir"
            return 1
        fi
    else

        if grep -q "services:" "$compose_file" && grep -q "remnanode:" "$compose_file"; then
            cd "$current_dir"
            return 0
        else
            cd "$current_dir"
            return 1
        fi
    fi
}

# Функция для удаления старых резервных копий (оставляем только последние 5)
cleanup_old_backups() {
    local file_pattern="$1"
    local keep_count=5
    
    # Найти все файлы резервных копий и удалить старые
    ls -t ${file_pattern}.backup.* 2>/dev/null | tail -n +$((keep_count + 1)) | xargs rm -f 2>/dev/null || true
}

# Обновленная функция для определения отступов из docker-compose.yml
get_indentation_from_compose() {
    local compose_file="$1"
    local indentation=""
    
    if [ -f "$compose_file" ]; then
        # Сначала ищем строку с "remnanode:" (точное совпадение)
        local service_line=$(grep -n "remnanode:" "$compose_file" | head -1)
        if [ -n "$service_line" ]; then
            local line_content=$(echo "$service_line" | cut -d':' -f2-)
            indentation=$(echo "$line_content" | sed 's/remnanode:.*//' | grep -o '^[[:space:]]*')
        fi
        
        # Если не нашли точное совпадение, ищем любой сервис с "remna"
        if [ -z "$indentation" ]; then
            local remna_service_line=$(grep -E "^[[:space:]]*[a-zA-Z0-9_-]*remna[a-zA-Z0-9_-]*:" "$compose_file" | head -1)
            if [ -n "$remna_service_line" ]; then
                indentation=$(echo "$remna_service_line" | sed 's/[a-zA-Z0-9_-]*remna[a-zA-Z0-9_-]*:.*//' | grep -o '^[[:space:]]*')
            fi
        fi
        
        # Если не нашли сервис с "remna", пробуем найти любой сервис
        if [ -z "$indentation" ]; then
            local any_service_line=$(grep -E "^[[:space:]]*[a-zA-Z0-9_-]+:" "$compose_file" | head -1)
            if [ -n "$any_service_line" ]; then
                indentation=$(echo "$any_service_line" | sed 's/[a-zA-Z0-9_-]*:.*//' | grep -o '^[[:space:]]*')
            fi
        fi
    fi
    
    # Если ничего не нашли, используем 2 пробела по умолчанию
    if [ -z "$indentation" ]; then
        indentation="  "
    fi
    
    echo "$indentation"
}

# Обновленная функция для получения отступа для свойств сервиса
# Print "<first line> <last non-blank line>" of the compose service whose image
# is remnawave/node. Prints nothing when there is no such service.
find_node_service_range() {
    awk '
        function close_svc(e) {
            if (cur && cur_is_node && !done) { print cur, e; done = 1 }
        }
        /^services:[[:space:]]*(#.*)?$/ { ins = 1; next }
        ins && /^[^[:space:]#]/ { close_svc(last); ins = 0; next }
        ins {
            if ($0 ~ /^[[:space:]]+[A-Za-z0-9_.-]+:[[:space:]]*(#.*)?$/) {
                ind = $0; sub(/[^[:space:]].*/, "", ind)
                if (sind == "") sind = ind
                if (ind == sind) { close_svc(last); cur = NR; cur_is_node = 0 }
            }
            if (cur && $0 ~ /^[[:space:]]+image:[[:space:]]*["\047]?[^[:space:]]*remnawave\/node/) cur_is_node = 1
            if ($0 !~ /^[[:space:]]*$/) last = NR
        }
        END { if (ins) close_svc(last) }
    ' "$1"
}

# Edit the `volumes:` list of the remnawave/node service ONLY; other services
# in the same compose file are never touched.
#   node_compose_edit_volumes <compose> <add_file> <drop_file>
#   add_file  — "host:container" mounts to add (one per line, may be empty)
#   drop_file — literal substrings; volume items of the node service that
#               contain any of them are removed first (may be empty)
# Adding uncomments a "# volumes:" key or creates the key at the end of the
# service. When nothing is added and the list ends up empty, the key is
# commented out. Returns 1 when there is no remnawave/node service.
node_compose_edit_volumes() {
    local compose="$1" add_file="$2" drop_file="$3"
    local range svc_start svc_end prop_indent item_indent out
    range=$(find_node_service_range "$compose")
    [ -n "$range" ] || return 1
    svc_start=${range% *}
    svc_end=${range#* }

    prop_indent=$(sed -n "$((svc_start + 1)),${svc_end}p" "$compose" \
        | grep -vE '^[[:space:]]*(#|$)' | head -n1 | sed 's/[^[:space:]].*//')
    [ -n "$prop_indent" ] || prop_indent="    "
    if [[ "$prop_indent" == *$'\t'* ]]; then
        item_indent="${prop_indent}"$'\t'
    else
        item_indent="${prop_indent}  "
    fi

    out=$(mktemp) || return 1
    awk -v s="$svc_start" -v e="$svc_end" -v pi="$prop_indent" -v ii="$item_indent" \
        -v addf="$add_file" -v dropf="$drop_file" '
        BEGIN {
            if (addf != "") while ((getline l < addf) > 0) if (l != "") { add = add ii "- " l "\n"; nadd++ }
            if (dropf != "") while ((getline l < dropf) > 0) if (l != "") drops[++nd] = l
        }
        function is_drop(line,   i) {
            if (line !~ /^[[:space:]]*-[[:space:]]/) return 0
            for (i = 1; i <= nd; i++) if (index(line, drops[i])) return 1
            return 0
        }
        function trimmed(x) { sub(/[[:space:]]+$/, "", x); return x }
        { lines[NR] = $0 }
        END {
            # Pass 1: locate the volumes key of the node service.
            key = 0; commented = 0
            for (n = s; n <= e; n++) {
                t = trimmed(lines[n])
                if (t == pi "volumes:") { key = n; break }
                if (t ~ ("^" pi "#[[:space:]]*volumes:$")) { key = n; commented = 1; break }
            }
            # The list under the key ends at the next line indented like a
            # service property (or less). Only items inside it are dropped,
            # never items of environment:, cap_add: and the like.
            vend = key
            if (key)
                for (n = key + 1; n <= e; n++) {
                    if (lines[n] ~ /^[[:space:]]*(#|$)/) { vend = n; continue }
                    ind = lines[n]; sub(/[^[:space:]].*/, "", ind)
                    if (length(ind) <= length(pi)) break
                    vend = n
                }
            # Count the items that survive dropping (active key only).
            kept = 0
            if (key && !commented)
                for (n = key + 1; n <= vend; n++)
                    if (lines[n] !~ /^[[:space:]]*(#|$)/ && !is_drop(lines[n])) kept++
            for (n = 1; n <= NR; n++) {
                line = lines[n]
                if (n >= s && n <= e) {
                    if (key && n > key && n <= vend && is_drop(line)) continue
                    if (n == key) {
                        if (nadd) { print pi "volumes:"; printf "%s", add; continue }
                        if (!commented && kept == 0) { print pi "# volumes:"; continue }
                    }
                }
                print line
                if (n == e && nadd && !key) { print pi "volumes:"; printf "%s", add }
            }
        }
    ' "$compose" > "$out" || { rm -f "$out"; return 1; }
    cat "$out" > "$compose" || { rm -f "$out"; return 1; }
    rm -f "$out"
}

get_service_property_indentation() {
    local compose_file="$1"
    local base_indent=$(get_indentation_from_compose "$compose_file")
    local indent_type=""
    if [[ "$base_indent" =~ $'\t' ]]; then
        indent_type=$'\t'
    else
        indent_type="  "
    fi
    local property_indent=""
    if [ -f "$compose_file" ]; then
        local in_remna_service=false
        local current_service=""
        
        while IFS= read -r line; do

            if [[ "$line" =~ ^[[:space:]]*[a-zA-Z0-9_-]+:[[:space:]]*$ ]]; then
                current_service=$(echo "$line" | sed 's/^[[:space:]]*//' | sed 's/:[[:space:]]*$//')
                

                if [[ "$current_service" =~ remna ]]; then
                    in_remna_service=true
                else
                    in_remna_service=false
                fi
                continue
            fi
            

            if [ "$in_remna_service" = true ]; then
                local line_indent=$(echo "$line" | grep -o '^[[:space:]]*')
                

                if [[ "$line" =~ ^[[:space:]]*[a-zA-Z0-9_-]+:[[:space:]]*$ ]] && [ ${#line_indent} -le ${#base_indent} ]; then
                    break
                fi
                

                if [[ "$line" =~ ^[[:space:]]*[a-zA-Z0-9_-]+:[[:space:]] ]] && [[ ! "$line" =~ ^[[:space:]]*- ]]; then
                    property_indent=$(echo "$line" | sed 's/[a-zA-Z0-9_-]*:.*//' | grep -o '^[[:space:]]*')
                    break
                fi
            fi
        done < "$compose_file"
    fi
    
    # Если не нашли свойство, добавляем один уровень отступа к базовому
    if [ -z "$property_indent" ]; then
        property_indent="${base_indent}${indent_type}"
    fi
    
    echo "$property_indent"
}


escape_for_sed() {
    local text="$1"
    echo "$text" | sed 's/[]\.*^$()+?{|[]/\\&/g' | sed 's/\t/\\t/g'
}


update_core_command() {
    check_running_as_root
    get_xray_core
    colorized_echo blue "Updating docker-compose.yml with Xray-core volume..."
    

    if [ ! -f "$COMPOSE_FILE" ]; then
        colorized_echo red "Docker Compose file not found at $COMPOSE_FILE"
        exit 1
    fi
    

    colorized_echo blue "Creating backup of docker-compose.yml..."
    backup_file=$(create_backup "$COMPOSE_FILE")
    if [ $? -eq 0 ]; then
        colorized_echo green "Backup created: $backup_file"
    else
        colorized_echo red "Failed to create backup"
        exit 1
    fi
    

    # Mount the external Xray (and geo files) into the remnawave/node service
    # only; any previous Xray/geo mounts of that service are replaced.
    local mounts_add mounts_drop
    mounts_add=$(mktemp) && mounts_drop=$(mktemp) || { colorized_echo red "mktemp failed"; exit 1; }
    echo "$XRAY_FILE:/usr/local/bin/xray" > "$mounts_add"
    [ -f "$GEOIP_FILE" ] && echo "$GEOIP_FILE:/usr/local/share/xray/geoip.dat" >> "$mounts_add"
    [ -f "$GEOSITE_FILE" ] && echo "$GEOSITE_FILE:/usr/local/share/xray/geosite.dat" >> "$mounts_add"
    printf '%s\n' "$XRAY_FILE" ":/usr/local/bin/xray" "geoip.dat" "geosite.dat" > "$mounts_drop"
    if ! node_compose_edit_volumes "$COMPOSE_FILE" "$mounts_add" "$mounts_drop"; then
        rm -f "$mounts_add" "$mounts_drop"
        colorized_echo red "No service with the remnawave/node image found in $COMPOSE_FILE"
        restore_backup "$backup_file" "$COMPOSE_FILE"
        exit 1
    fi
    rm -f "$mounts_add" "$mounts_drop"
    colorized_echo green "Updated Xray volumes of the node service"

    # Show what was mounted
    colorized_echo blue "Mounted volumes:"
    colorized_echo green "  ✅ xray → /usr/local/bin/xray"
    if [ -f "$GEOIP_FILE" ]; then
        colorized_echo green "  ✅ geoip.dat → /usr/local/share/xray/geoip.dat"
    fi
    if [ -f "$GEOSITE_FILE" ]; then
        colorized_echo green "  ✅ geosite.dat → /usr/local/share/xray/geosite.dat"
    fi
    

    colorized_echo blue "Validating docker-compose.yml..."
    if validate_compose_file "$COMPOSE_FILE"; then
        colorized_echo green "Docker-compose.yml validation successful"
        
        colorized_echo blue "Restarting RemnaNode..."

        restart_command -n
        
        colorized_echo green "Installation of XRAY-CORE version $selected_version completed."
        

        read -p "Operation completed successfully. Do you want to keep the backup file? (y/n): " -r keep_backup
        if [[ ! $keep_backup =~ ^[Yy]$ ]]; then
            rm "$backup_file"
            colorized_echo blue "Backup file removed"
        else
            colorized_echo blue "Backup file kept at: $backup_file"
        fi

        cleanup_old_backups "$COMPOSE_FILE"
        
    else
        colorized_echo red "Docker-compose.yml validation failed! Restoring backup..."
        if restore_backup "$backup_file" "$COMPOSE_FILE"; then
            colorized_echo green "Backup restored successfully"
            colorized_echo red "Please check the docker-compose.yml file manually"
        else
            colorized_echo red "Failed to restore backup! Original file may be corrupted"
            colorized_echo red "Backup location: $backup_file"
        fi
        exit 1
    fi
}


restore_to_container_default() {
    check_running_as_root
    colorized_echo blue "Restoring to container default Xray-core..."
    
    if [ ! -f "$COMPOSE_FILE" ]; then
        colorized_echo red "Docker Compose file not found at $COMPOSE_FILE"
        exit 1
    fi
    
    # Create backup before making changes
    colorized_echo blue "Creating backup of docker-compose.yml..."
    backup_file=$(create_backup "$COMPOSE_FILE")
    if [ $? -eq 0 ]; then
        colorized_echo green "Backup created: $backup_file"
    else
        colorized_echo red "Failed to create backup"
        exit 1
    fi
    
    # Remove the external Xray/geo mounts from the remnawave/node service only;
    # if its volumes list ends up empty, the key is commented out.
    colorized_echo blue "Removing external Xray volume mounts..."
    local mounts_drop
    mounts_drop=$(mktemp) || { colorized_echo red "mktemp failed"; exit 1; }
    printf '%s\n' "$XRAY_FILE" ":/usr/local/bin/xray" "geoip.dat" "geosite.dat" > "$mounts_drop"
    if ! node_compose_edit_volumes "$COMPOSE_FILE" "" "$mounts_drop"; then
        rm -f "$mounts_drop"
        colorized_echo red "No service with the remnawave/node image found in $COMPOSE_FILE"
        exit 1
    fi
    rm -f "$mounts_drop"

    # Validate the docker-compose file
    colorized_echo blue "Validating docker-compose.yml..."
    if validate_compose_file "$COMPOSE_FILE"; then
        colorized_echo green "Docker-compose.yml validation successful"
        
        colorized_echo blue "Restarting RemnaNode to use container default Xray..."
        restart_command -n
        
        colorized_echo green "✅ Successfully restored to container default Xray-core"
        colorized_echo blue "The container will now use its built-in Xray version"
        
        # Ask about backup
        read -p "Operation completed successfully. Do you want to keep the backup file? (y/n): " -r keep_backup
        if [[ ! $keep_backup =~ ^[Yy]$ ]]; then
            rm "$backup_file"
            colorized_echo blue "Backup file removed"
        else
            colorized_echo blue "Backup file kept at: $backup_file"
        fi

        cleanup_old_backups "$COMPOSE_FILE"
        
    else
        colorized_echo red "Docker-compose.yml validation failed! Restoring backup..."
        if restore_backup "$backup_file" "$COMPOSE_FILE"; then
            colorized_echo green "Backup restored successfully"
            colorized_echo red "Please check the docker-compose.yml file manually"
        else
            colorized_echo red "Failed to restore backup! Original file may be corrupted"
            colorized_echo red "Backup location: $backup_file"
        fi
        exit 1
    fi
}


check_editor() {
    if [ -z "$EDITOR" ]; then
        if command -v nano >/dev/null 2>&1; then
            EDITOR="nano"
        elif command -v vi >/dev/null 2>&1; then
            EDITOR="vi"
        else
            detect_os
            install_package nano
            EDITOR="nano"
        fi
    fi
}

# Where the node writes Xray's output.
#   node >= 2.8.0 (s6-overlay): s6-rc service "xray" runs rw-core with
#     `exec 2>&1`, and the "xray-log" consumer runs
#     `s6-log -b n0 s10485760 /var/log/xray` — stdout and stderr go to ONE
#     file, /var/log/xray/current, rotated at 10 MB with no archives kept.
#     (The image's own `xlogs` / `xerrors` helpers both tail that file.)
#   node < 2.8.0 (supervisord): /var/log/supervisor/xray.out.log and
#     /var/log/supervisor/xray.err.log.
# Prints "s6 <file>" or "supervisor <out> <err>"; returns 1 if neither exists.
XRAY_S6_LOG="/var/log/xray/current"
XRAY_SUPERVISOR_OUT_LOG="/var/log/supervisor/xray.out.log"
XRAY_SUPERVISOR_ERR_LOG="/var/log/supervisor/xray.err.log"
detect_xray_log_layout() {
    if docker exec "$APP_NAME" test -f "$XRAY_S6_LOG" 2>/dev/null \
        || docker exec "$APP_NAME" test -d /var/log/xray 2>/dev/null; then
        # s6 image (the dir exists even before Xray writes its first line)
        echo "s6 $XRAY_S6_LOG"
    elif docker exec "$APP_NAME" test -d /var/log/supervisor 2>/dev/null; then
        echo "supervisor $XRAY_SUPERVISOR_OUT_LOG $XRAY_SUPERVISOR_ERR_LOG"
    else
        return 1
    fi
}

# Lines that are warnings/errors in Xray's text log ("[Warning]", "[Error]")
# plus Go panics/fatal exits, which have no level tag.
XRAY_ERROR_PATTERN='\[(Error|Warning)\]|^panic:|^fatal error:|^goroutine [0-9]+ \['

xray_logs_preflight() {
    if ! is_remnanode_installed; then
        colorized_echo red "RemnaNode not installed!"
        exit 1
    fi
    detect_compose
    if ! is_remnanode_up; then
        colorized_echo red "RemnaNode is not running. Start it first with 'remnanode up'"
        exit 1
    fi
}

xray_log_out() {
    xray_logs_preflight

    local layout file
    if ! layout=$(detect_xray_log_layout); then
        colorized_echo yellow "⚠️  Xray log location not found in the container."
        colorized_echo gray "   Check container logs instead: $APP_NAME logs"
        return 0
    fi
    set -- $layout
    file="$2"

    if ! docker exec "$APP_NAME" test -f "$file" 2>/dev/null; then
        colorized_echo yellow "⚠️  Xray log file not found yet ($file)."
        colorized_echo gray "   It is created when Xray writes its first line."
        colorized_echo gray "   Try again later or check container logs: $APP_NAME logs"
        return 0
    fi

    if [ "$1" = "s6" ]; then
        colorized_echo blue "📤 Following Xray logs — output and errors in one file (Ctrl+C to exit)..."
        colorized_echo gray "   $file (rotated at 10 MB). Errors only: $APP_NAME xray-log-err"
    else
        colorized_echo blue "📤 Following Xray output logs (Ctrl+C to exit)..."
    fi
    echo
    docker exec -it "$APP_NAME" tail -n 100 -f "$file"
}

xray_log_err() {
    xray_logs_preflight

    local layout
    if ! layout=$(detect_xray_log_layout); then
        colorized_echo yellow "⚠️  Xray log location not found in the container."
        colorized_echo gray "   Check container logs instead: $APP_NAME logs"
        return 0
    fi
    set -- $layout

    if [ "$1" = "supervisor" ]; then
        local file="$3"
        if ! docker exec "$APP_NAME" test -f "$file" 2>/dev/null; then
            colorized_echo yellow "⚠️  Xray error log file not found yet."
            colorized_echo gray "   The log file will be created when Xray generates errors."
            colorized_echo green "   ✅ No errors is good news!"
            return 0
        fi
        local log_size
        log_size=$(docker exec "$APP_NAME" stat -c%s "$file" 2>/dev/null || echo "0")
        if [ "$log_size" = "0" ]; then
            colorized_echo green "✅ Xray error log is empty - no errors recorded!"
            return 0
        fi
        colorized_echo blue "📥 Following Xray error logs (Ctrl+C to exit)..."
        echo
        docker exec -it "$APP_NAME" tail -n 100 -f "$file"
        return 0
    fi

    # s6: one combined file — show only warning/error lines from it
    local file="$2"
    if ! docker exec "$APP_NAME" test -f "$file" 2>/dev/null; then
        colorized_echo yellow "⚠️  Xray log file not found yet ($file)."
        colorized_echo green "   ✅ Nothing logged, so no errors either."
        return 0
    fi

    local recent
    recent=$(docker exec "$APP_NAME" cat "$file" 2>/dev/null | grep -E "$XRAY_ERROR_PATTERN" | tail -n 100) || true
    if [ -z "$recent" ]; then
        colorized_echo green "✅ No warnings or errors in the current Xray log."
        colorized_echo gray "   Following new ones (Ctrl+C to exit)..."
    else
        colorized_echo blue "📥 Xray warnings/errors from $file, then following new ones (Ctrl+C to exit)..."
        echo
        printf '%s\n' "$recent"
    fi
    echo
    # -t (no -i): Ctrl+C closes the pty, so tail inside the container exits too.
    # sed -u strips the CR the pty adds without block-buffering (tr would hold
    # lines back until 4 KB accumulate); the filter runs on the host (GNU tools).
    docker exec -t "$APP_NAME" tail -n 0 -f "$file" \
        | sed -u 's/\r$//' | grep --line-buffered -E "$XRAY_ERROR_PATTERN" || true
}

edit_command() {
    detect_os
    check_editor
    if [ -f "$COMPOSE_FILE" ]; then
        $EDITOR "$COMPOSE_FILE"
    else
        colorized_echo red "Compose file not found at $COMPOSE_FILE"
        exit 1
    fi
}

edit_env_command() {
    detect_os
    check_editor
    secure_env_files
    
    local env_type=$(check_env_configuration)
    
    if [ "$env_type" = "env_file" ]; then
        if [ -f "$ENV_FILE" ]; then
            $EDITOR "$ENV_FILE"
        else
            colorized_echo red "Environment file not found at $ENV_FILE"
            exit 1
        fi
    elif [ "$env_type" = "inline" ]; then
        colorized_echo yellow "⚠️  Environment variables are stored in docker-compose.yml"
        colorized_echo blue "💡 Recommendation: Migrate to .env file for better security"
        echo
        read -p "Do you want to migrate to .env file now? (y/n): " -r migrate_choice
        
        if [[ $migrate_choice =~ ^[Yy]$ ]]; then
            migrate_to_env_file
            colorized_echo green "✅ Migration completed! Opening .env file for editing..."
            sleep 1
            $EDITOR "$ENV_FILE"
        else
            colorized_echo blue "Opening docker-compose.yml for editing..."
            sleep 1
            $EDITOR "$COMPOSE_FILE"
        fi
    else
        colorized_echo red "❌ Could not determine environment configuration"
        colorized_echo yellow "⚠️  Neither .env file nor inline environment variables found"
        echo
        read -p "Do you want to create a .env file? (y/n): " -r create_choice
        
        if [[ $create_choice =~ ^[Yy]$ ]]; then
            colorized_echo blue "Creating .env file template..."
            prepare_secret_file "$ENV_FILE"
            cat > "$ENV_FILE" <<EOL
### NODE ###
NODE_PORT=3000

### XRAY ###
SECRET_KEY=
EOL
            colorized_echo green "✅ .env file created: $ENV_FILE"
            colorized_echo blue "Opening for editing..."
            sleep 1
            $EDITOR "$ENV_FILE"
        else
            exit 1
        fi
    fi
}

# Show ports configuration command
ports_command() {
    echo
    echo -e "\033[1;37m🔌 Ports Configuration\033[0m"
    echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 50))\033[0m"
    
    if ! is_remnanode_installed; then
        colorized_echo red "❌ RemnaNode not installed"
        colorized_echo gray "   Run 'sudo $APP_NAME install' first"
        exit 1
    fi
    
    # External port
    echo
    echo -e "\033[1;37m🌐 External Port:\033[0m"
    local node_port=$(get_env_variable "NODE_PORT")
    if [ -z "$node_port" ]; then
        node_port=$(get_env_variable "APP_PORT")
    fi
    printf "   \033[38;5;15m%-22s\033[0m \033[38;5;250m%s\033[0m\n" "NODE_PORT:" "${node_port:-3000 (default)}"
    
    # Internal port (only XTLS_API_PORT is configurable since node v2.5.0)
    echo
    echo -e "\033[1;37m🔧 Internal Port:\033[0m"
    
    local xtls_port=$(get_env_variable "XTLS_API_PORT")
    
    printf "   \033[38;5;15m%-22s\033[0m \033[38;5;250m%s\033[0m\n" "XTLS_API_PORT:" "${xtls_port:-$DEFAULT_XTLS_API_PORT (default)}"
    
    # Check for deprecated ports and show warning
    local rest_port=$(get_env_variable "INTERNAL_REST_PORT")
    local supervisord_port=$(get_env_variable "SUPERVISORD_PORT")
    
    if [ -n "$rest_port" ] || [ -n "$supervisord_port" ]; then
        echo
        colorized_echo yellow "   ⚠️  Deprecated ports detected in .env:"
        if [ -n "$rest_port" ]; then
            colorized_echo yellow "      • INTERNAL_REST_PORT (now uses unix socket)"
        fi
        if [ -n "$supervisord_port" ]; then
            colorized_echo yellow "      • SUPERVISORD_PORT (now uses unix socket)"
        fi
        colorized_echo gray "   Run '$APP_NAME migrate' to clean up"
    fi
    
    # Unix sockets info
    echo
    echo -e "\033[1;37m🔗 Internal Communication (unix sockets):\033[0m"
    colorized_echo gray "   Since node v2.5.0, internal services use unix sockets:"
    printf "   \033[38;5;244m%-22s\033[0m \033[38;5;250m%s\033[0m\n" "Supervisord:" "/run/supervisord.sock"
    printf "   \033[38;5;244m%-22s\033[0m \033[38;5;250m%s\033[0m\n" "Internal REST:" "/run/remnawave-internal.sock"
    
    # Show connection info
    echo
    echo -e "\033[1;37m📋 Connection Info:\033[0m"
    resolve_node_ip
    printf "   \033[38;5;15m%-22s\033[0m \033[38;5;117m%s:%s\033[0m\n" "Node Address:" "$NODE_IP" "${node_port:-3000}"
    
    echo
    echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 50))\033[0m"
    colorized_echo gray "💡 To modify ports, use: $APP_NAME edit-env"
    echo
}


autorestart_command() {
    local cron_file="/etc/cron.d/${APP_NAME}-autorestart"
    local cron_log="/var/log/${APP_NAME}-autorestart.log"

    get_autorestart_schedule() {
        if [ -f "$cron_file" ]; then
            grep -v '^#' "$cron_file" | grep -v '^$' | grep -v '^[A-Z]' | awk '{print $1" "$2" "$3" "$4" "$5}' | head -1
        fi
    }

    is_node_really_running() {
        docker inspect --format='{{.State.Running}}' "$APP_NAME" 2>/dev/null | grep -q "^true$"
    }

    local subcmd="${AUTORESTART_SUBCOMMAND:-}"

    if [ -z "$subcmd" ]; then
        echo -e "\033[1;37m⏰ Auto-Restart Configuration\033[0m"
        echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 50))\033[0m"
        echo
        echo -e "\033[1;37m📖 Usage:\033[0m"
        echo -e "   \033[38;5;15m$APP_NAME auto-restart\033[0m \033[38;5;244m<subcommand> [options]\033[0m"
        echo
        echo -e "\033[1;37m🔧 Subcommands:\033[0m"
        printf "   \033[38;5;15m%-12s\033[0m %s\n" "enable"  "Create/update the cron job for scheduled restarts"
        printf "   \033[38;5;15m%-12s\033[0m %s\n" "disable" "Remove the scheduled restart cron job"
        printf "   \033[38;5;15m%-12s\033[0m %s\n" "status"  "Show current schedule and node status"
        printf "   \033[38;5;15m%-12s\033[0m %s\n" "test"    "Perform a test restart and verify node comes back up"
        echo
        echo -e "\033[1;37m⚙️  Enable Options:\033[0m"
        printf "   \033[38;5;244m%-20s\033[0m %s\n" "--hour=N"         "Hour (0-23) for daily restart (minute defaults to 0)"
        printf "   \033[38;5;244m%-20s\033[0m %s\n" "--minute=N"       "Minute (0-59), requires --hour"
        printf "   \033[38;5;244m%-20s\033[0m %s\n" "--schedule=EXPR"  "Full 5-field cron expression (overrides --hour/--minute)"
        echo
        echo -e "\033[1;37m📋 Examples:\033[0m"
        echo -e "\033[38;5;244m   sudo $APP_NAME auto-restart enable --hour=3\033[0m"
        echo -e "\033[38;5;244m   sudo $APP_NAME auto-restart enable --hour=3 --minute=30\033[0m"
        echo -e "\033[38;5;244m   sudo $APP_NAME auto-restart enable --schedule=\"30 2 * * 0\"\033[0m"
        echo -e "\033[38;5;244m   $APP_NAME auto-restart status\033[0m"
        echo -e "\033[38;5;244m   sudo $APP_NAME auto-restart disable\033[0m"
        echo -e "\033[38;5;244m   sudo $APP_NAME auto-restart test\033[0m"
        echo
        return 0
    fi

    case "$subcmd" in
        enable)
            check_running_as_root

            if ! is_remnanode_installed; then
                colorized_echo red "Error: RemnaNode is not installed. Install it first before enabling auto-restart."
                exit 1
            fi

            if ! docker compose version >/dev/null 2>&1; then
                colorized_echo red "Error: Docker Compose v2 (plugin) is required. Install it first."
                exit 1
            fi
            local compose_cmd="docker compose"

            local hour="${AUTORESTART_HOUR:-}"
            local minute="${AUTORESTART_MINUTE:-}"
            local schedule="${AUTORESTART_SCHEDULE:-}"

            if [ -n "$schedule" ]; then
                # Validate: must be exactly 5 fields
                local field_count
                field_count=$(echo "$schedule" | awk '{print NF}')
                if [ "$field_count" -ne 5 ]; then
                    colorized_echo red "Error: --schedule must be a valid 5-field cron expression (e.g. \"0 3 * * *\")."
                    exit 1
                fi
                # Reject newlines and control characters
                if [[ "$schedule" == *$'\n'* || "$schedule" == *$'\r'* ]]; then
                    colorized_echo red "Error: --schedule must not contain newline characters."
                    exit 1
                fi
                # Allow only safe cron characters: digits, space, * / , -
                if [[ ! "$schedule" =~ ^[0-9\ \*/,\-]+$ ]]; then
                    colorized_echo red "Error: --schedule contains invalid characters. Allowed: digits, space, * / , -"
                    exit 1
                fi
            elif [ -n "$hour" ] || [ -n "$minute" ]; then
                # Validate hour
                if [ -z "$hour" ]; then
                    colorized_echo red "Error: --minute requires --hour to be specified."
                    exit 1
                fi
                if ! [[ "$hour" =~ ^[0-9]+$ ]] || [ "$hour" -lt 0 ] || [ "$hour" -gt 23 ]; then
                    colorized_echo red "Error: --hour must be an integer between 0 and 23."
                    exit 1
                fi
                if [ -z "$minute" ]; then
                    minute=0
                fi
                if ! [[ "$minute" =~ ^[0-9]+$ ]] || [ "$minute" -lt 0 ] || [ "$minute" -gt 59 ]; then
                    colorized_echo red "Error: --minute must be an integer between 0 and 59."
                    exit 1
                fi
                schedule="${minute} ${hour} * * *"
            else
                # Interactive mode
                echo -e "\033[1;37m⏰ Configure Auto-Restart Schedule\033[0m"
                echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 45))\033[0m"
                local current_schedule
                current_schedule=$(get_autorestart_schedule)
                if [ -n "$current_schedule" ]; then
                    echo -e "\033[38;5;244mCurrent schedule: \033[38;5;15m$current_schedule\033[0m"
                else
                    echo -e "\033[38;5;244mNo schedule currently configured.\033[0m"
                fi
                echo
                read -rp "$(echo -e "\033[38;5;15mEnter hour (0-23) [3]: \033[0m")" hour
                hour="${hour:-3}"
                if ! [[ "$hour" =~ ^[0-9]+$ ]] || [ "$hour" -lt 0 ] || [ "$hour" -gt 23 ]; then
                    colorized_echo red "Error: hour must be an integer between 0 and 23."
                    exit 1
                fi
                read -rp "$(echo -e "\033[38;5;15mEnter minute (0-59) [0]: \033[0m")" minute
                minute="${minute:-0}"
                if ! [[ "$minute" =~ ^[0-9]+$ ]] || [ "$minute" -lt 0 ] || [ "$minute" -gt 59 ]; then
                    colorized_echo red "Error: minute must be an integer between 0 and 59."
                    exit 1
                fi
                schedule="${minute} ${hour} * * *"
            fi

            # Write cron file
            cat > "$cron_file" <<EOF
# ${APP_NAME} auto-restart - managed by ${APP_NAME} script
# To disable: sudo ${APP_NAME} auto-restart disable
${schedule} root cd ${APP_DIR} && ${compose_cmd} -f ${COMPOSE_FILE} -p ${APP_NAME} down >/dev/null 2>&1 && ${compose_cmd} -f ${COMPOSE_FILE} -p ${APP_NAME} up -d >/dev/null 2>&1 && echo "\$(date '+\%Y-\%m-\%d \%H:\%M:\%S'): [OK] ${APP_NAME} restarted" >> ${cron_log} || echo "\$(date '+\%Y-\%m-\%d \%H:\%M:\%S'): [FAIL] ${APP_NAME} restart failed" >> ${cron_log}
EOF
            chmod 644 "$cron_file"

            local autorestart_logrotate="/etc/logrotate.d/${APP_NAME}-autorestart"
            cat > "$autorestart_logrotate" <<EOF
${cron_log} {
    size 10M
    rotate 5
    compress
    missingok
    notifempty
    copytruncate
}
EOF
            chmod 644 "$autorestart_logrotate"

            echo -e "\033[1;32m✅ Auto-restart enabled!\033[0m"
            echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 45))\033[0m"
            printf "   \033[38;5;15m%-20s\033[0m \033[38;5;117m%s\033[0m\n" "Schedule:"          "$schedule"
            printf "   \033[38;5;15m%-20s\033[0m \033[38;5;117m%s\033[0m\n" "Cron file:"         "$cron_file"
            printf "   \033[38;5;15m%-20s\033[0m \033[38;5;117m%s\033[0m\n" "Log file:"          "$cron_log"
            printf "   \033[38;5;15m%-20s\033[0m \033[38;5;117m%s\033[0m\n" "Logrotate config:"  "$autorestart_logrotate"
            echo
            ;;

        disable)
            check_running_as_root
            if [ ! -f "$cron_file" ]; then
                colorized_echo yellow "Auto-restart is not currently enabled (cron file not found)."
                return 0
            fi
            rm -f "$cron_file"
            local autorestart_logrotate="/etc/logrotate.d/${APP_NAME}-autorestart"
            [ -f "$autorestart_logrotate" ] && rm -f "$autorestart_logrotate"
            colorized_echo green "✅ Auto-restart disabled. Cron file removed."
            ;;

        status)
            echo -e "\033[1;37m⏰ Auto-Restart Status\033[0m"
            echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 45))\033[0m"
            echo
            local current_schedule
            current_schedule=$(get_autorestart_schedule)
            if [ -f "$cron_file" ] && [ -n "$current_schedule" ]; then
                printf "   \033[38;5;15m%-18s\033[0m \033[1;32m%s\033[0m\n" "Auto-restart:" "Enabled"
                printf "   \033[38;5;15m%-18s\033[0m \033[38;5;117m%s\033[0m\n" "Schedule:" "$current_schedule"
                printf "   \033[38;5;15m%-18s\033[0m \033[38;5;244m%s\033[0m\n" "Cron file:" "$cron_file"
                printf "   \033[38;5;15m%-18s\033[0m \033[38;5;244m%s\033[0m\n" "Log file:" "$cron_log"
            else
                printf "   \033[38;5;15m%-18s\033[0m \033[38;5;244m%s\033[0m\n" "Auto-restart:" "Disabled (no cron file)"
            fi
            echo
            if is_remnanode_installed; then
                if is_node_really_running; then
                    printf "   \033[38;5;15m%-18s\033[0m \033[1;32m%s\033[0m\n" "Node status:" "Running"
                else
                    printf "   \033[38;5;15m%-18s\033[0m \033[1;31m%s\033[0m\n" "Node status:" "Stopped"
                fi
            else
                printf "   \033[38;5;15m%-18s\033[0m \033[38;5;244m%s\033[0m\n" "Node status:" "Not installed"
            fi
            echo
            if [ -f "$cron_log" ]; then
                echo -e "\033[1;37m📋 Recent log entries:\033[0m"
                tail -5 "$cron_log" | while IFS= read -r line; do
                    echo -e "   \033[38;5;244m$line\033[0m"
                done
                echo
            fi
            ;;

        test)
            check_running_as_root
            detect_compose

            if ! is_remnanode_installed; then
                colorized_echo red "Error: RemnaNode is not installed."
                exit 1
            fi
            if ! is_node_really_running; then
                colorized_echo red "Error: RemnaNode is not currently running. Start it first."
                exit 1
            fi

            echo -e "\033[1;37m🧪 Auto-Restart Test\033[0m"
            echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 45))\033[0m"
            echo -e "\033[1;33m⚠️  This will briefly stop and restart RemnaNode.\033[0m"
            echo
            read -rp "$(echo -e "\033[38;5;15mContinue? [y/N]: \033[0m")" confirm
            if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
                colorized_echo yellow "Test cancelled."
                return 0
            fi

            echo
            echo -e "\033[38;5;250m⏹️  Stopping RemnaNode...\033[0m"
            down_remnanode >/dev/null 2>&1

            echo -e "\033[38;5;250m▶️  Starting RemnaNode...\033[0m"
            $COMPOSE -f "$COMPOSE_FILE" -p "$APP_NAME" up -d --remove-orphans >/dev/null 2>&1

            echo -e "\033[38;5;250m⏳ Waiting for node to come up (up to 30s)...\033[0m"
            local elapsed=0
            local came_up=false
            while [ "$elapsed" -lt 30 ]; do
                sleep 2
                elapsed=$((elapsed + 2))
                if is_node_really_running; then
                    came_up=true
                    break
                fi
            done

            if [ "$came_up" = true ]; then
                colorized_echo green "✅ Test passed! RemnaNode restarted and came back up in ~${elapsed}s."
            else
                colorized_echo red "❌ Test failed: RemnaNode did not come back up within 30 seconds."
                exit 1
            fi
            ;;

        *)
            colorized_echo red "Unknown auto-restart subcommand: $subcmd"
            echo -e "Available subcommands: \033[38;5;15menable disable status test\033[0m"
            exit 1
            ;;
    esac
}


usage() {
    clear

    echo -e "\033[1;37m⚡ $APP_NAME\033[0m \033[38;5;8mCommand Line Interface\033[0m \033[38;5;244mv$SCRIPT_VERSION\033[0m"
    echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 60))\033[0m"
    echo
    echo -e "\033[1;37m📖 Usage:\033[0m"
    echo -e "   \033[38;5;15m$APP_NAME\033[0m \033[38;5;8m<command>\033[0m \033[38;5;244m[options]\033[0m"
    echo

    echo -e "\033[1;37m🚀 Core Commands:\033[0m"
    printf "   \033[38;5;15m%-18s\033[0m %s\n" "install" "🛠️  Install RemnaNode"
    printf "   \033[38;5;15m%-18s\033[0m %s\n" "update" "⬆️  Update to latest version (accepts --tag)"
    printf "   \033[38;5;15m%-18s\033[0m %s\n" "uninstall" "🗑️  Remove RemnaNode completely"
    echo

    echo -e "\033[1;33m⚠️  Panel version requirement:\033[0m"
    echo -e "\033[38;5;244m      Only the node line 3.3.0 .. 3.3.2 requires a panel on 3.3.0+\033[0m"
    echo -e "\033[38;5;244m      (those releases enforce a derived-SNI TLS handshake). Since node\033[0m"
    echo -e "\033[38;5;244m      3.4.0 the check is opt-in (SNI_VERIFICATION, off by default), so\033[0m"
    echo -e "\033[38;5;244m      the latest node works with an older panel again.\033[0m"
    echo

    echo -e "\033[1;37m🎯 Install Options:\033[0m"
    printf "   \033[38;5;244m%-18s\033[0m %s\n" "--force, -f" "Non-interactive mode (skip confirmations)"
    printf "   \033[38;5;244m%-18s\033[0m %s\n" "--secret-key=KEY" "Set SECRET_KEY from panel"
    printf "   \033[38;5;244m%-18s\033[0m %s\n" "--port=PORT" "Set NODE_PORT (default: 3000)"
    printf "   \033[38;5;244m%-18s\033[0m %s\n" "--xtls-port=PORT" "Set legacy XTLS_API_PORT (ignored by node 2.8.0+)"
    printf "   \033[38;5;244m%-18s\033[0m %s\n" "--xray" "Install latest Xray-core"
    printf "   \033[38;5;244m%-18s\033[0m %s\n" "--no-xray" "Skip Xray-core (default in force mode)"
    printf "   \033[38;5;244m%-18s\033[0m %s\n" "--name NAME" "Custom installation name"
    printf "   \033[38;5;244m%-18s\033[0m %s\n" "--dev" "Use development image"
    printf "   \033[38;5;244m%-18s\033[0m %s\n" "--tag TAG" "Pin node image version (e.g. 3.4.1)"
    echo
    echo -e "\033[38;5;244m   💡 --tag keeps the node on an older release for panels that are not\033[0m"
    echo -e "\033[38;5;244m      updated yet. Use an EXACT version — remnawave/node publishes only\033[0m"
    echo -e "\033[38;5;244m      exact tags (2.8.0, 3.0.0, ...), there is no floating '2'/'3' tag.\033[0m"
    echo -e "\033[38;5;244m      A pinned node stays on that version: 'update' will not move it,\033[0m"
    echo -e "\033[38;5;244m      and 'update --tag X' re-pins an existing install to X.\033[0m"
    echo

    echo -e "\033[1;37m⚙️  Service Control:\033[0m"
    printf "   \033[38;5;250m%-18s\033[0m %s\n" "up" "▶️  Start services"
    printf "   \033[38;5;250m%-18s\033[0m %s\n" "down" "⏹️  Stop services"
    printf "   \033[38;5;250m%-18s\033[0m %s\n" "restart" "🔄 Restart services"
    printf "   \033[38;5;250m%-18s\033[0m %s\n" "status" "📊 Show service status"
    echo

    echo -e "\033[1;37m📊 Monitoring & Logs:\033[0m"
    printf "   \033[38;5;244m%-18s\033[0m %s\n" "logs" "📋 View container logs"
    printf "   \033[38;5;244m%-18s\033[0m %s\n" "xray-log-out" "📤 View Xray logs (all output)"
    printf "   \033[38;5;244m%-18s\033[0m %s\n" "xray-log-err" "📥 View Xray warnings and errors"
    printf "   \033[38;5;244m%-18s\033[0m %s\n" "setup-logs" "🗂️  Setup log rotation"
    echo

    echo -e "\033[1;37m⚙️  Updates & Configuration:\033[0m"
    printf "   \033[38;5;178m%-18s\033[0m %s\n" "update" "🔄 Update RemnaNode"
    printf "   \033[38;5;178m%-18s\033[0m %s\n" "core-update" "⬆️  Update Xray-core"
    printf "   \033[38;5;178m%-18s\033[0m %s\n" "migrate" "🔄 Migrate environment variables"
    printf "   \033[38;5;178m%-18s\033[0m %s\n" "edit" "📝 Edit docker-compose.yml"
    printf "   \033[38;5;178m%-18s\033[0m %s\n" "edit-env" "🔐 Edit environment (.env)"
    printf "   \033[38;5;178m%-18s\033[0m %s\n" "ports" "🔌 Show ports configuration"
    printf "   \033[38;5;178m%-18s\033[0m %s\n" "enable-socket" "🔗 Enable selfsteal socket access"
    printf "   \033[38;5;178m%-18s\033[0m %s\n" "auto-restart" "⏰ Configure scheduled auto-restart"
    echo

    echo -e "\033[1;37m📊 Script Management:\033[0m"
    printf "   \033[38;5;244m%-18s\033[0m %s\n" "install-script" "📥 Install/refresh the CLI itself (no containers touched)"
    printf "   \033[38;5;244m%-18s\033[0m %s\n" "uninstall-script" "📤 Remove the CLI from /usr/local/bin"
    echo
    echo -e "\033[38;5;244m   💡 'install-script' only installs this CLI — it never installs or\033[0m"
    echo -e "\033[38;5;244m      upgrades the node container. Use it on a server that has no\033[0m"
    echo -e "\033[38;5;244m      node yet, or to force the newest CLI right now:\033[0m"
    echo -e "\033[38;5;244m         sudo $APP_NAME install-script\033[0m"
    echo -e "\033[38;5;244m      Downloads go through GitHub, then jsDelivr mirrors. 'update' also\033[0m"
    echo -e "\033[38;5;244m      refreshes the CLI on its own before touching anything else.\033[0m"
    echo

    echo -e "\033[1;37m📋 Information:\033[0m"
    printf "   \033[38;5;117m%-18s\033[0m %s\n" "help" "📖 Show this help"
    printf "   \033[38;5;117m%-18s\033[0m %s\n" "version" "📋 Show version info"
    printf "   \033[38;5;117m%-18s\033[0m %s\n" "menu" "🎛️  Interactive menu"
    echo

    if is_remnanode_installed; then
        local node_port=$(get_env_variable "NODE_PORT")
        # Fallback to old variable for backward compatibility
        if [ -z "$node_port" ]; then
            node_port=$(get_env_variable "APP_PORT")
        fi
        if [ -n "$node_port" ]; then
            echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 55))\033[0m"
            resolve_node_ip
            echo -e "\033[1;37m🌐 Node Access:\033[0m \033[38;5;117m$NODE_IP:$node_port\033[0m"
        fi
    fi

    echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 55))\033[0m"
    echo -e "\033[1;37m📖 Examples:\033[0m"
    echo -e "\033[38;5;244m   sudo $APP_NAME install\033[0m"
    echo -e "\033[38;5;244m   sudo $APP_NAME install --force --secret-key=\"eyJ...\"\033[0m"
    echo -e "\033[38;5;244m   sudo $APP_NAME install -f --secret-key=\"KEY\" --port=3001 --xray\033[0m"
    echo -e "\033[38;5;244m   sudo $APP_NAME core-update\033[0m"
    echo -e "\033[38;5;244m   $APP_NAME logs\033[0m"
    echo -e "\033[38;5;244m   $APP_NAME menu           # Interactive menu\033[0m"
    echo -e "\033[38;5;244m   $APP_NAME                # Same as menu\033[0m"
    echo
    echo -e "\033[1;37m📡 One-liner Force Install:\033[0m"
    echo -e "\033[38;5;117m   bash <(curl -Ls URL) @ install --force --secret-key=\"KEY\"\033[0m"
    echo
    echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 55))\033[0m"
    echo -e "\033[38;5;8m📚 Project: \033[38;5;250mhttps://gig.ovh\033[0m"
    echo -e "\033[38;5;8m🐛 Issues: \033[38;5;250mhttps://github.com/DigneZzZ/remnawave-scripts\033[0m"
    echo -e "\033[38;5;8m💬 Support: \033[38;5;250mhttps://t.me/remnawave\033[0m"
    echo -e "\033[38;5;8m👨‍💻 Author: \033[38;5;250mDigneZzZ\033[0m"
    echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 55))\033[0m"
}

# Функция для версии
show_version() {
    echo -e "\033[1;37m🚀 RemnaNode Management CLI\033[0m"
    echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 40))\033[0m"
    echo -e "\033[38;5;250mVersion: \033[38;5;15m$SCRIPT_VERSION\033[0m"
    echo -e "\033[38;5;250mAuthor:  \033[38;5;15mDigneZzZ\033[0m"
    echo -e "\033[38;5;250mGitHub:  \033[38;5;15mhttps://github.com/DigneZzZ/remnawave-scripts\033[0m"
    echo -e "\033[38;5;250mProject: \033[38;5;15mhttps://gig.ovh\033[0m"
    echo -e "\033[38;5;250mSupport: \033[38;5;15mhttps://t.me/remnawave\033[0m"
    echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 40))\033[0m"
}

autorestart_menu() {
    local cron_file="/etc/cron.d/${APP_NAME}-autorestart"
    local cron_log="/var/log/${APP_NAME}-autorestart.log"

    _ar_get_schedule() {
        if [ -f "$cron_file" ]; then
            grep -v '^#' "$cron_file" | grep -v '^$' | grep -v '^[A-Z]' | awk '{print $1" "$2" "$3" "$4" "$5}' | head -1
        fi
    }

    _ar_is_running() {
        docker inspect --format='{{.State.Running}}' "$APP_NAME" 2>/dev/null | grep -q "^true$"
    }

    while true; do
        clear
        echo -e "\033[1;37m⏰ Auto-Restart Schedule\033[0m"
        echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 55))\033[0m"
        echo

        # Current status block
        local current_schedule
        current_schedule=$(_ar_get_schedule)
        if [ -f "$cron_file" ] && [ -n "$current_schedule" ]; then
            printf "   \033[38;5;15m%-18s\033[0m \033[1;32m%s\033[0m\n" "Auto-restart:" "Enabled"
            printf "   \033[38;5;15m%-18s\033[0m \033[38;5;117m%s\033[0m\n" "Schedule:" "$current_schedule"
        else
            printf "   \033[38;5;15m%-18s\033[0m \033[38;5;244m%s\033[0m\n" "Auto-restart:" "Disabled"
        fi

        if is_remnanode_installed; then
            if _ar_is_running; then
                printf "   \033[38;5;15m%-18s\033[0m \033[1;32m%s\033[0m\n" "Node status:" "Running"
            else
                printf "   \033[38;5;15m%-18s\033[0m \033[1;31m%s\033[0m\n" "Node status:" "Stopped"
            fi
        else
            printf "   \033[38;5;15m%-18s\033[0m \033[38;5;244m%s\033[0m\n" "Node status:" "Not installed"
        fi
        echo

        echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 55))\033[0m"
        if [ -f "$cron_file" ] && [ -n "$current_schedule" ]; then
            echo -e "   \033[38;5;15m1)\033[0m ✏️  Update schedule"
            echo -e "   \033[38;5;15m2)\033[0m 🚫 Disable auto-restart"
        else
            echo -e "   \033[38;5;15m1)\033[0m ✅ Enable auto-restart"
            echo -e "   \033[38;5;244m   2) Disable (not active)\033[0m"
        fi
        echo -e "   \033[38;5;15m3)\033[0m 📊 Show status & logs"
        echo -e "   \033[38;5;15m4)\033[0m 🧪 Test restart"
        echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 55))\033[0m"
        echo -e "\033[38;5;15m   0)\033[0m 🔙 Back to main menu"
        echo
        read -p "$(echo -e "\033[1;37mSelect option [0-4]:\033[0m ")" ar_choice

        case "$ar_choice" in
            1)
                AUTORESTART_SUBCOMMAND="enable"
                AUTORESTART_HOUR=""
                AUTORESTART_MINUTE=""
                AUTORESTART_SCHEDULE=""
                autorestart_command
                read -p "Press Enter to continue..."
                ;;
            2)
                if [ ! -f "$cron_file" ]; then
                    echo -e "\033[1;33m⚠️  Auto-restart is not currently enabled.\033[0m"
                    read -p "Press Enter to continue..."
                else
                    AUTORESTART_SUBCOMMAND="disable"
                    autorestart_command
                    read -p "Press Enter to continue..."
                fi
                ;;
            3)
                AUTORESTART_SUBCOMMAND="status"
                autorestart_command
                read -p "Press Enter to continue..."
                ;;
            4)
                AUTORESTART_SUBCOMMAND="test"
                autorestart_command
                read -p "Press Enter to continue..."
                ;;
            0)
                break
                ;;
            *)
                echo -e "\033[1;31m❌ Invalid option!\033[0m"
                sleep 1
                ;;
        esac
    done
}

main_menu() {
    # Pull in a newer script before showing the menu. Applied without asking and
    # re-exec'd in place: every menu action below assumes the current migrations
    # and generators, which only exist in the current script.
    ensure_latest_script

    while true; do
        clear
        echo -e "\033[1;37m🚀 $APP_NAME Node Management\033[0m \033[38;5;244mv$SCRIPT_VERSION\033[0m"
        echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 55))\033[0m"
        echo
        
        # Проверка статуса узла
        local menu_status="Not installed"
        local status_color="\033[38;5;244m"
        local node_port=""
        local xray_version=""
        
        if is_remnanode_installed; then
            # Получаем порт через универсальную функцию
            node_port=$(get_env_variable "NODE_PORT")
            # Fallback to old variable for backward compatibility
            if [ -z "$node_port" ]; then
                node_port=$(get_env_variable "APP_PORT")
            fi
            
            if is_remnanode_up; then
                menu_status="Running"
                status_color="\033[1;32m"
                echo -e "${status_color}✅ Node Status: RUNNING\033[0m"
                
                # Показываем информацию о подключении
                if [ -n "$node_port" ]; then
                    echo
                    echo -e "\033[1;37m🌐 Connection Information:\033[0m"
                    resolve_node_ip
                    printf "   \033[38;5;15m%-12s\033[0m \033[38;5;117m%s\033[0m\n" "IP Address:" "$NODE_IP"
                    printf "   \033[38;5;15m%-12s\033[0m \033[38;5;117m%s\033[0m\n" "Port:" "$node_port"
                    printf "   \033[38;5;15m%-12s\033[0m \033[38;5;117m%s:%s\033[0m\n" "Full URL:" "$NODE_IP" "$node_port"
                fi
                
                # Проверяем Xray-core и версию RemnaNode
                xray_version=$(get_current_xray_core_version 2>/dev/null || echo "Not installed")
                local node_version=$(get_remnanode_version 2>/dev/null || echo "unknown")
                
                echo
                echo -e "\033[1;37m⚙️  Components Status:\033[0m"
                
                # Версия RemnaNode
                printf "   \033[38;5;15m%-12s\033[0m " "RemnaNode:"
                if [ "$node_version" != "unknown" ]; then
                    echo -e "\033[1;32m✅ v$node_version\033[0m"
                else
                    echo -e "\033[38;5;244m❓ version unknown\033[0m"
                fi
                
                # Версия Xray Core
                printf "   \033[38;5;15m%-12s\033[0m " "Xray Core:"
                if [ "$xray_version" != "Not installed" ]; then
                    echo -e "\033[1;32m✅ $xray_version\033[0m"
                else
                    echo -e "\033[1;33m⚠️  Not installed\033[0m"
                fi
                
                # Показываем использование ресурсов
                echo
                echo -e "\033[1;37m💾 Resource Usage:\033[0m"
                
                local cpu_usage=$(top -bn1 | grep "Cpu(s)" | awk '{print $2}' | cut -d'%' -f1 2>/dev/null || echo "N/A")
                local mem_info=$(free -h | grep "Mem:" 2>/dev/null)
                local mem_used=$(echo "$mem_info" | awk '{print $3}' 2>/dev/null || echo "N/A")
                local mem_total=$(echo "$mem_info" | awk '{print $2}' 2>/dev/null || echo "N/A")
                
                printf "   \033[38;5;15m%-12s\033[0m \033[38;5;250m%s%%\033[0m\n" "CPU Usage:" "$cpu_usage"
                printf "   \033[38;5;15m%-12s\033[0m \033[38;5;250m%s / %s\033[0m\n" "Memory:" "$mem_used" "$mem_total"
                
                local disk_usage=$(df -h "$APP_DIR" 2>/dev/null | tail -1 | awk '{print $5}' | sed 's/%//' 2>/dev/null || echo "N/A")
                local disk_available=$(df -h "$APP_DIR" 2>/dev/null | tail -1 | awk '{print $4}' 2>/dev/null || echo "N/A")
                
                printf "   \033[38;5;15m%-12s\033[0m \033[38;5;250m%s%% used, %s available\033[0m\n" "Disk Usage:" "$disk_usage" "$disk_available"
                
                # Проверяем логи
                if [ -d "$LOG_DIR" ]; then
                    local log_files=$(find "$LOG_DIR" -name "*.log" 2>/dev/null | wc -l)
                    if [ "$log_files" -gt 0 ]; then
                        local total_log_size=$(du -sh "$LOG_DIR"/*.log 2>/dev/null | awk '{total+=$1} END {print total"K"}' | sed 's/KK/K/')
                        printf "   \033[38;5;15m%-12s\033[0m \033[38;5;250m%s files (%s)\033[0m\n" "Log Files:" "$log_files" "$total_log_size"
                    fi
                fi
                
            else
                menu_status="Stopped"
                status_color="\033[1;31m"
                echo -e "${status_color}❌ Node Status: STOPPED\033[0m"
                echo -e "\033[38;5;244m   Services are installed but not running\033[0m"
                echo -e "\033[38;5;244m   Use option 2 to start the node\033[0m"
            fi
        else
            echo -e "${status_color}📦 Node Status: NOT INSTALLED\033[0m"
            echo -e "\033[38;5;244m   Use option 1 to install RemnaNode\033[0m"
        fi
        
        echo
        echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 55))\033[0m"
        echo
        echo -e "\033[1;37m🚀 Installation & Management:\033[0m"
        echo -e "   \033[38;5;15m1)\033[0m 🛠️  Install RemnaNode"
        echo -e "   \033[38;5;15m2)\033[0m ▶️  Start node services"
        echo -e "   \033[38;5;15m3)\033[0m ⏹️  Stop node services"
        echo -e "   \033[38;5;15m4)\033[0m 🔄 Restart node services"
        echo -e "   \033[38;5;15m5)\033[0m 🗑️  Uninstall RemnaNode"
        echo
        echo -e "\033[1;37m📊 Monitoring & Logs:\033[0m"
        echo -e "   \033[38;5;15m6)\033[0m 📊 Show node status"
        echo -e "   \033[38;5;15m7)\033[0m 📋 View container logs"
        echo -e "   \033[38;5;15m8)\033[0m 📤 View Xray logs (all output)"
        echo -e "   \033[38;5;15m9)\033[0m 📥 View Xray warnings and errors"
        echo
        echo -e "\033[1;37m⚙️  Updates & Configuration:\033[0m"
        echo -e "   \033[38;5;15m10)\033[0m 🔄 Update RemnaNode"
        echo -e "   \033[38;5;15m11)\033[0m ⬆️  Update Xray-core"
        echo -e "   \033[38;5;15m12)\033[0m 🔄 Migrate environment variables"
        echo -e "   \033[38;5;15m13)\033[0m 📝 Edit docker-compose.yml"
        echo -e "   \033[38;5;15m14)\033[0m 🔐 Edit environment (.env)"
        echo -e "   \033[38;5;15m15)\033[0m 🔌 Show ports configuration"
        echo -e "   \033[38;5;15m16)\033[0m 🗂️  Setup log rotation"
        echo -e "   \033[38;5;15m17)\033[0m ⏰ Auto-restart schedule"
        echo
        echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 55))\033[0m"
        echo -e "\033[38;5;15m   0)\033[0m 🚪 Exit to terminal"
        echo
        
        # Показываем подсказки в зависимости от состояния
        case "$menu_status" in
            "Not installed")
                echo -e "\033[1;34m💡 Tip: Start with option 1 to install RemnaNode\033[0m"
                ;;
            "Stopped")
                echo -e "\033[1;34m💡 Tip: Use option 2 to start the node\033[0m"
                ;;
            "Running")
                if [ "$xray_version" = "Not installed" ]; then
                    echo -e "\033[1;34m💡 Tip: Install Xray-core with option 11 for better performance\033[0m"
                else
                    echo -e "\033[1;34m💡 Tip: Check logs (7-9) or configure log rotation (16)\033[0m"
                fi
                ;;
        esac
        
        echo -e "\033[38;5;8mRemnaNode CLI v$SCRIPT_VERSION by DigneZzZ • gig.ovh\033[0m"
        echo
        read -p "$(echo -e "\033[1;37mSelect option [0-17]:\033[0m ")" choice

        case "$choice" in
            1) install_command; read -p "Press Enter to continue..." ;;
            2) up_command; read -p "Press Enter to continue..." ;;
            3) down_command; read -p "Press Enter to continue..." ;;
            4) restart_command; read -p "Press Enter to continue..." ;;
            5) uninstall_command; read -p "Press Enter to continue..." ;;
            6) status_command; read -p "Press Enter to continue..." ;;
            7) logs_command; read -p "Press Enter to continue..." ;;
            8) xray_log_out; read -p "Press Enter to continue..." ;;
            9) xray_log_err; read -p "Press Enter to continue..." ;;
            10) update_command; read -p "Press Enter to continue..." ;;
            11) update_core_command; read -p "Press Enter to continue..." ;;
            12) migrate_env_variables; read -p "Press Enter to continue..." ;;
            13) edit_command; read -p "Press Enter to continue..." ;;
            14) edit_env_command; read -p "Press Enter to continue..." ;;
            15) ports_command; read -p "Press Enter to continue..." ;;
            16) setup_log_rotation; read -p "Press Enter to continue..." ;;
            17) autorestart_menu ;;
            0) clear; exit 0 ;;
            *) 
                echo -e "\033[1;31m❌ Invalid option!\033[0m"
                sleep 1
                ;;
        esac
    done
}

# `<command> --help`: commands with their own option help print it; everything
# else is documented in the general usage screen.
show_command_help() {
    case "$1" in
        up) up_command --help ;;
        restart) restart_command --help ;;
        logs) logs_command --help ;;
        *) usage ;;
    esac
}

if [ "$SHOW_COMMAND_HELP" = "true" ]; then
    show_command_help "$COMMAND"
    exit 0
fi

# Главная обработка команд
case "${COMMAND:-menu}" in
    install) install_command ;;
    install-script) install_script_command ;;
    uninstall) uninstall_command ;;
    uninstall-script) uninstall_script_command ;;
    up) up_command "${COMMAND_ARGS[@]}" ;;
    down) down_command ;;
    restart) restart_command "${COMMAND_ARGS[@]}" ;;
    status) status_command ;;
    logs) logs_command "${COMMAND_ARGS[@]}" ;;
    xray-log-out) xray_log_out ;;
    xray-log-err) xray_log_err ;;
    update) update_command ;;
    core-update) update_core_command ;;
    migrate) migrate_env_variables; migrate_deprecated_ports; migrate_cap_add; migrate_log_volumes; audit_compose_file ;;
    edit) edit_command ;;
    edit-env) edit_env_command ;;
    ports) ports_command ;;
    setup-logs) setup_log_rotation ;;
    enable-socket) enable_socket_command ;;
    auto-restart) autorestart_command ;;
    help|--help|-h) usage ;;
    version|--version|-v) show_version ;;
    menu) main_menu ;;
    "") main_menu ;;
    *) 
        echo -e "\033[1;31m❌ Unknown command: $COMMAND\033[0m"
        echo -e "\033[38;5;244mUse '\033[38;5;15m$APP_NAME help\033[38;5;244m' for available commands\033[0m"
        exit 1
        ;;
esac
