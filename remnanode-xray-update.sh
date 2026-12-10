#!/bin/bash
# Version: 1.1.0
# RemnaNode Xray-core Updater
# Created by DigneZzZ

echo -e "\e[1m\e[33mOur community: https://gig.ovh\n\e[0m"
sleep 2s

echo -e "\e[1m\e[33mThis script installs/updates Xray-core for RemnaNode\n\e[0m"
sleep 1


# Color scheme
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
PURPLE='\033[0;35m'
CYAN='\033[0;36m'
WHITE='\033[1;37m'
GRAY='\033[0;37m'
NC='\033[0m'

DATA_DIR="/var/lib/remnanode"
XRAY_FILE="$DATA_DIR/xray"
XRAY_INSTALLED_VERSION=""

# Colored output function

colorized_echo() {
    local color=$1
    local text=$2
    local style=${3:-0}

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

# System architecture detection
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

# Find RemnaNode directory. Only a directory whose docker-compose.yml runs the
# remnawave/node image is accepted, so the panel's /opt/remnawave (or any other
# *remna* project) is never edited by mistake. REMNANODE_DIR may be preset.
find_remnanode_directory() {
    if [ -n "$REMNANODE_DIR" ]; then
        if is_node_compose_file "$REMNANODE_DIR/docker-compose.yml"; then
            colorized_echo green "Using RemnaNode directory: $REMNANODE_DIR"
            return 0
        fi
        colorized_echo red "$REMNANODE_DIR/docker-compose.yml does not use the remnawave/node image"
        exit 1
    fi

    local possible_paths=(
        "/opt/remnanode"
        "/opt/remna"
        "/var/lib/remnanode"
        "/var/lib/remna"
    )

    colorized_echo blue "Searching for RemnaNode directory..."

    local path
    for path in "${possible_paths[@]}"; do
        if is_node_compose_file "$path/docker-compose.yml"; then
            REMNANODE_DIR="$path"
            colorized_echo green "Found RemnaNode directory: $REMNANODE_DIR"
            return 0
        fi
    done

    local found_dir=""
    while IFS= read -r path; do
        if is_node_compose_file "$path/docker-compose.yml"; then
            found_dir="$path"
            break
        fi
    done < <(find / -maxdepth 4 -type d -name "*remna*" -not -path "/proc/*" 2>/dev/null)

    if [ -n "$found_dir" ]; then
        colorized_echo yellow "Found a RemnaNode installation at: $found_dir"
        read -p "Use this directory? (y/n): " -r confirm_dir
        if [[ $confirm_dir =~ ^[Yy]$ ]]; then
            REMNANODE_DIR="$found_dir"
            return 0
        fi
        colorized_echo yellow "Run again with REMNANODE_DIR=/path/to/node to choose the directory."
        exit 1
    fi

    colorized_echo red "RemnaNode directory not found!"
    colorized_echo yellow "Make sure RemnaNode is installed and its docker-compose.yml uses the remnawave/node image"
    colorized_echo yellow "or set REMNANODE_DIR=/path/to/node"
    exit 1
}

# Get current Xray version
get_current_xray_core_version() {
    local xray_file="$XRAY_FILE"
    if [ -f "$xray_file" ]; then
        version_output=$("$xray_file" -version 2>/dev/null)
        if [ $? -eq 0 ]; then
            version=$(echo "$version_output" | head -n1 | awk '{print $2}')
            echo "$version"
            return
        fi
    fi
    echo "Not installed"
}

# Version validation via GitHub API
validate_version() {
    local version="$1"
    local response=$(curl -s "https://api.github.com/repos/XTLS/Xray-core/releases/tags/$version")
    if echo "$response" | grep -q '"message": "Not Found"'; then
        echo "invalid"
    else
        echo "valid"
    fi
}

# Fetch version list from GitHub
fetch_versions() {
    local include_prereleases="$1"
    colorized_echo blue "🔍 Fetching Xray-core version list..."
    
    if [ "$include_prereleases" = true ]; then
        colorized_echo cyan "   Including pre-releases..."
        latest_releases=$(curl -s "https://api.github.com/repos/XTLS/Xray-core/releases?per_page=8")
    else
        colorized_echo cyan "   Stable releases only..."
        # XTLS помечает большинство релизов как pre-release: последний
        # стабильный тег может находиться глубоко в списке (15+ записей).
        # При маленькой per_page в выборку попадают только pre-release, и
        # фильтр ниже не находит ни одной стабильной версии.
        latest_releases=$(curl -s "https://api.github.com/repos/XTLS/Xray-core/releases?per_page=100")
    fi
    
    if [ -z "$latest_releases" ] || echo "$latest_releases" | grep -q '"message":'; then
        colorized_echo red "❌ Failed to fetch version list. Check your internet connection."
        return 1
    fi
    
    versions=()
    prereleases=()
    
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
            
            if [ "$include_prereleases" = false ] && [ "$is_prerelease" = "true" ]; then
                current_version=""
                continue
            fi
            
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
        colorized_echo red "❌ No versions found."
        return 1
    fi
    
    colorized_echo green "✅ Found ${#versions[@]} versions"
    return 0
}

# Interactive version selection menu
print_menu() {
    clear
    
    echo -e "\033[1;37m⚡ Xray-core Installer for RemnaNode\033[0m"
    echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 70))\033[0m"
    echo
    
    current_version=$(get_current_xray_core_version)
    echo -e "\033[1;37m🌐 Current Status:\033[0m"
    printf "   \033[38;5;15m%-15s\033[0m \033[38;5;250m%s\033[0m\n" "Xray Version:" "$current_version"
    printf "   \033[38;5;15m%-15s\033[0m \033[38;5;250m%s\033[0m\n" "Architecture:" "$ARCH"
    printf "   \033[38;5;15m%-15s\033[0m \033[38;5;250m%s\033[0m\n" "RemnaNode:" "$REMNANODE_DIR"
    echo
    
    echo -e "\033[1;37m🎯 Release Mode:\033[0m"
    if [ "$show_prereleases" = true ]; then
        printf "   \033[38;5;15m%-15s\033[0m \033[38;5;250m%s\033[0m \033[38;5;244m(Including pre-releases)\033[0m\n" "Current:" "All releases"
    else
        printf "   \033[38;5;15m%-15s\033[0m \033[38;5;250m%s\033[0m \033[1;37m(Stable only)\033[0m\n" "Current:" "Stable releases"
    fi
    echo
    
    echo -e "\033[1;37m🚀 Available Versions:\033[0m"
    for ((i=0; i<${#versions[@]}; i++)); do
        local version_num=$((i + 1))
        local version_name="${versions[i]}"
        local is_prerelease="${prereleases[i]}"
        
        if [ "$is_prerelease" = "true" ]; then
            echo -e "   \033[38;5;15m${version_num}:\033[0m \033[38;5;250m${version_name}\033[0m \033[38;5;244m(Pre-release)\033[0m"
        elif [ $i -eq 0 ] && [ "$is_prerelease" = "false" ]; then
            echo -e "   \033[38;5;15m${version_num}:\033[0m \033[38;5;250m${version_name}\033[0m \033[1;37m(Latest stable)\033[0m"
        else
            echo -e "   \033[38;5;15m${version_num}:\033[0m \033[38;5;250m${version_name}\033[0m \033[38;5;8m(Stable)\033[0m"
        fi
    done
    echo
    
    echo -e "\033[1;37m🔧 Options:\033[0m"
    printf "   \033[38;5;15m%-3s\033[0m %s\n" "M:" "📝 Enter version manually"
    if [ "$show_prereleases" = true ]; then
        printf "   \033[38;5;15m%-3s\033[0m %s\n" "S:" "🔒 Show stable releases only"
    else
        printf "   \033[38;5;15m%-3s\033[0m %s\n" "A:" "🧪 Show all releases (including pre-releases)"
    fi
    printf "   \033[38;5;15m%-3s\033[0m %s\n" "R:" "🔄 Refresh version list"
    printf "   \033[38;5;15m%-3s\033[0m %s\n" "Q:" "❌ Exit installer"
    echo
    
    echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 70))\033[0m"
    echo -e "\033[1;37m📖 Usage:\033[0m"
    echo -e "   Select number \033[38;5;15m(1-${#versions[@]})\033[0m, \033[38;5;15mM\033[0m for manual input, \033[38;5;15mA/S\033[0m to toggle releases, or \033[38;5;15mQ\033[0m to exit"
    echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 70))\033[0m"
}

# Интерактивный выбор и загрузка Xray-core
get_xray_core() {
    identify_the_operating_system_and_architecture
    clear
    
    # Show all releases, newest first (as remnanode.sh does): the newest node
    # needs the newest Xray-core, which XTLS usually ships as a pre-release.
    # S still switches to stable releases only.
    local show_prereleases=true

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
                colorized_echo yellow "⚠️  Selected pre-release version: $selected_version"
                colorized_echo cyan "   XTLS ships most releases as pre-releases, and the current node needs a recent one."
                colorized_echo cyan "   The previous binary is kept as xray.bak in case you need to roll back."
                read -p "Are you sure you want to continue? (y/n): " -r confirm_prerelease
                if [[ ! $confirm_prerelease =~ ^[Yy]$ ]]; then
                    colorized_echo red "❌ Installation cancelled."
                    continue
                fi
            else
                colorized_echo green "✅ Selected stable version: $selected_version"
            fi
            break
            
        elif [ "$choice" == "M" ] || [ "$choice" == "m" ]; then
            echo
            colorized_echo blue "📝 Manual version input:"
            while true; do
                echo -n -e "\033[38;5;8mEnter version (e.g., v1.8.4): \033[0m"
                read custom_version
                
                if [ -z "$custom_version" ]; then
                    colorized_echo red "❌ Version cannot be empty. Try again."
                    continue
                fi
                
                colorized_echo blue "🔍 Checking version $custom_version..."
                if [ "$(validate_version "$custom_version")" == "valid" ]; then
                    selected_version="$custom_version"
                    colorized_echo green "✅ Version $custom_version found!"
                    break 2
                else
                    colorized_echo red "❌ Version $custom_version not found. Try again."
                    colorized_echo cyan "   Hint: Check https://github.com/XTLS/Xray-core/releases"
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
            
        elif [ "$choice" == "Q" ] || [ "$choice" == "q" ]; then
            echo
            colorized_echo red "❌ Installation cancelled by user."
            exit 0
            
        else
            echo
            colorized_echo red "❌ Invalid choice: '$choice'"
            colorized_echo cyan "   Enter number from 1 to ${#versions[@]}, M for manual input, A/S to toggle releases, R to refresh, or Q to exit."
            echo
            echo -n -e "\033[38;5;8mPress Enter to continue...\033[0m"
            read
        fi
    done
    
    echo
    echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 60))\033[0m"
    colorized_echo blue "🚀 Starting installation"
    echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 60))\033[0m"
    
    if ! dpkg -s unzip >/dev/null 2>&1; then
        colorized_echo blue "📦 Installing required packages..."
        apt update -qq >/dev/null 2>&1
        apt install -y unzip >/dev/null 2>&1
        colorized_echo green "✅ Packages installed successfully"
    fi
    
    if ! install_xray_release "$selected_version"; then
        colorized_echo red "❌ Xray-core $selected_version was not installed."
        colorized_echo cyan "   Check internet connection or try another version."
        exit 1
    fi

    colorized_echo green "🎉 Xray-core $selected_version installation completed!"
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

# Backup management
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

# Working with indentation in docker-compose.yml
get_service_property_indentation() {
    local compose_file="$1"
    local base_indent=""
    local property_indent=""
    
    if [ -f "$compose_file" ]; then
        local service_line=$(grep -E "^\s*[a-zA-Z0-9_-]*remna[a-zA-Z0-9_-]*:" "$compose_file" | head -1)
        if [ -n "$service_line" ]; then
            base_indent=$(echo "$service_line" | sed 's/[a-zA-Z0-9_-]*remna[a-zA-Z0-9_-]*:.*//' | grep -o '^[[:space:]]*')
        fi
        
        local in_remna_service=false
        while IFS= read -r line; do
            if [[ "$line" =~ ^[[:space:]]*[a-zA-Z0-9_-]+:[[:space:]]*$ ]]; then
                local current_service=$(echo "$line" | sed 's/^[[:space:]]*//' | sed 's/:[[:space:]]*$//')
                if [[ "$current_service" =~ remna ]]; then
                    in_remna_service=true
                else
                    in_remna_service=false
                fi
                continue
            fi
            
            if [ "$in_remna_service" = true ]; then
                if [[ "$line" =~ ^[[:space:]]*[a-zA-Z0-9_-]+:[[:space:]] ]] && [[ ! "$line" =~ ^[[:space:]]*- ]]; then
                    property_indent=$(echo "$line" | sed 's/[a-zA-Z0-9_-]*:.*//' | grep -o '^[[:space:]]*')
                    break
                fi
            fi
        done < "$compose_file"
    fi
    
    if [ -z "$property_indent" ]; then
        if [ -z "$base_indent" ]; then
            base_indent="  "
        fi
        property_indent="${base_indent}  "
    fi
    
    echo "$property_indent"
}

escape_for_sed() {
    local text="$1"
    echo "$text" | sed 's/[]\.*^$()+?{|[]/\\&/g' | sed 's/\t/\\t/g'
}

# True when a compose file runs the remnawave/node image (not the panel or
# anything else that happens to live in a *remna* directory).
is_node_compose_file() {
    [ -f "$1" ] && grep -qE '^[[:space:]]*image:[[:space:]]*["'"'"']?[^[:space:]]*remnawave/node([:@"'"'"'[:space:]]|$)' "$1"
}

# Print "<first line> <last non-blank line>" of the service whose image is
# remnawave/node. Prints nothing when there is no such service.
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

# Update docker-compose.yml configuration: mount the external Xray (and geo
# files) into the remnawave/node service only. Other services in the same file
# are never touched.
update_docker_compose() {
    local compose_file="$REMNANODE_DIR/docker-compose.yml"
    local xray_file="$XRAY_FILE"
    local geoip_file="$DATA_DIR/geoip.dat"
    local geosite_file="$DATA_DIR/geosite.dat"

    if [ ! -f "$compose_file" ]; then
        colorized_echo red "docker-compose.yml file not found in $REMNANODE_DIR"
        exit 1
    fi

    local range svc_start svc_end
    range=$(find_node_service_range "$compose_file")
    if [ -z "$range" ]; then
        colorized_echo red "No service using the remnawave/node image found in $compose_file"
        exit 1
    fi
    svc_start=${range% *}
    svc_end=${range#* }

    colorized_echo blue "Creating backup of docker-compose.yml..."
    if backup_file=$(create_backup "$compose_file"); then
        colorized_echo green "Backup created: $backup_file"
    else
        colorized_echo red "Failed to create backup"
        exit 1
    fi

    # Indentation of the service's properties, taken from its first property.
    local prop_indent item_indent
    prop_indent=$(sed -n "$((svc_start + 1)),${svc_end}p" "$compose_file" \
        | grep -vE '^[[:space:]]*(#|$)' | head -n1 | sed 's/[^[:space:]].*//')
    [ -n "$prop_indent" ] || prop_indent="    "
    if [[ "$prop_indent" == *$'\t'* ]]; then
        item_indent="${prop_indent}"$'\t'
    else
        item_indent="${prop_indent}  "
    fi

    local mode=none
    if sed -n "${svc_start},${svc_end}p" "$compose_file" | grep -qxE "${prop_indent}volumes:[[:space:]]*"; then
        mode=active
    elif sed -n "${svc_start},${svc_end}p" "$compose_file" | grep -qxE "${prop_indent}#[[:space:]]*volumes:[[:space:]]*"; then
        mode=commented
    fi

    local mounts new_file
    mounts=$(mktemp)
    new_file=$(mktemp)
    echo "${item_indent}- $xray_file:/usr/local/bin/xray" > "$mounts"
    if [ -f "$geoip_file" ]; then
        echo "${item_indent}- $geoip_file:/usr/local/share/xray/geoip.dat" >> "$mounts"
    fi
    if [ -f "$geosite_file" ]; then
        echo "${item_indent}- $geosite_file:/usr/local/share/xray/geosite.dat" >> "$mounts"
    fi

    awk -v s="$svc_start" -v e="$svc_end" -v pi="$prop_indent" -v mode="$mode" \
        -v mounts="$mounts" -v xray="$xray_file" '
        BEGIN { while ((getline l < mounts) > 0) m = m l "\n" }
        NR < s || NR > e { print; next }
        # Old Xray / geo mounts of this service are replaced, not duplicated.
        index($0, xray) || $0 ~ /geoip\.dat|geosite\.dat/ {
            if (NR == e && !done) { printf "%svolumes:\n%s", pi, m; done = 1 }
            next
        }
        {
            t = $0; sub(/[[:space:]]+$/, "", t)
            if (!done && mode == "active" && t == pi "volumes:") {
                print; printf "%s", m; done = 1; next
            }
            if (!done && mode == "commented" && t ~ ("^" pi "#[[:space:]]*volumes:$")) {
                print pi "volumes:"; printf "%s", m; done = 1; next
            }
            print
            if (NR == e && !done) { printf "%svolumes:\n%s", pi, m; done = 1 }
        }
    ' "$compose_file" > "$new_file"
    rm -f "$mounts"

    if ! cat "$new_file" > "$compose_file"; then
        rm -f "$new_file"
        colorized_echo red "Failed to write $compose_file"
        restore_backup "$backup_file" "$compose_file"
        exit 1
    fi
    rm -f "$new_file"

    case "$mode" in
        active) colorized_echo green "Updated Xray volumes in existing volumes section" ;;
        commented) colorized_echo green "Uncommented volumes section and added Xray volumes" ;;
        *) colorized_echo green "Added new volumes section with Xray volumes" ;;
    esac
    colorized_echo green "docker-compose.yml configuration updated"

    # Show what was mounted
    colorized_echo blue "📋 Mounted volumes:"
    colorized_echo green "   ✅ xray → /usr/local/bin/xray"
    if [ -f "$geoip_file" ]; then
        colorized_echo green "   ✅ geoip.dat → /usr/local/share/xray/geoip.dat"
    fi
    if [ -f "$geosite_file" ]; then
        colorized_echo green "   ✅ geosite.dat → /usr/local/share/xray/geosite.dat"
    fi
}

# Restart RemnaNode
restart_remnanode() {
    if ! command -v docker >/dev/null 2>&1; then
        colorized_echo red "Docker not found!"
        exit 1
    fi
    
    local compose_cmd=""
    if docker compose >/dev/null 2>&1; then
        compose_cmd='docker compose'
    elif docker-compose >/dev/null 2>&1; then
        compose_cmd='docker-compose'
    else
        colorized_echo red "Docker Compose not found!"
        exit 1
    fi
    
    local compose_file="$REMNANODE_DIR/docker-compose.yml"
    local app_name=$(basename "$REMNANODE_DIR")
    
    colorized_echo blue "Restarting RemnaNode..."
    
    cd "$REMNANODE_DIR"
    
    $compose_cmd -f "$compose_file" -p "$app_name" down >/dev/null 2>&1
    
    if $compose_cmd -f "$compose_file" -p "$app_name" up -d --remove-orphans >/dev/null 2>&1; then
        colorized_echo green "✅ RemnaNode restarted successfully"
    else
        colorized_echo red "❌ RemnaNode restart error"
        colorized_echo yellow "Restoring backup..."
        if restore_backup "$backup_file" "$compose_file"; then
            colorized_echo green "Backup restored"
        fi
        exit 1
    fi
}

# Main script logic
main() {
    find_remnanode_directory
    get_xray_core
    
    colorized_echo blue "Updating docker-compose.yml configuration..."
    update_docker_compose
    restart_remnanode
    
    echo
    echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 60))\033[0m"
    colorized_echo green "🎉 Xray-core update completed!"
    
    echo
    colorized_echo blue "📋 Installation details:"
    printf "   \033[38;5;15m%-15s\033[0m \033[38;5;250m%s\033[0m\n" "Version:" "$selected_version"
    printf "   \033[38;5;15m%-15s\033[0m \033[38;5;250m%s\033[0m\n" "Architecture:" "$ARCH"
    printf "   \033[38;5;15m%-15s\033[0m \033[38;5;250m%s\033[0m\n" "Install path:" "$XRAY_FILE"
    printf "   \033[38;5;15m%-15s\033[0m \033[38;5;250m%s\033[0m\n" "RemnaNode:" "$REMNANODE_DIR"
    
    echo
    colorized_echo blue "🔍 Checking installation..."
    # Check the binary's own exit status, not that of a pipeline after it.
    if installed_version=$("$XRAY_FILE" version 2>/dev/null); then
        installed_version=$(printf '%s\n' "$installed_version" | head -n1 | awk '{print $2}')
        colorized_echo green "✅ Xray-core working correctly"
        printf "   \033[38;5;15m%-15s\033[0m \033[38;5;250m%s\033[0m\n" "Running version:" "$installed_version"
    else
        colorized_echo yellow "⚠️  Installation completed, but verification failed"
        colorized_echo cyan "   Binary file may be incompatible with your system"
    fi
    
    echo
    echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 60))\033[0m"
    colorized_echo cyan "💡 RemnaNode restarted with new Xray-core version"
    colorized_echo cyan "💡 Backup saved: $backup_file"
    echo -e "\033[38;5;8m$(printf '─%.0s' $(seq 1 60))\033[0m"
}

main "$@"
