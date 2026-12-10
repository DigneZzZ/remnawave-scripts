#!/bin/bash

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

echo -e "${GREEN}====================================================${NC}"
echo -e "${GREEN}   Welcome to Remnawave Backup Installer${NC}"
echo -e "${GREEN}====================================================${NC}"
echo -e "${BLUE}This script will create a ${YELLOW}backup.sh${BLUE} file with your settings.${NC}"
echo

prompt_input() {
    local prompt="$1"
    local var_name="$2"
    local default="$3"
    local input=""
    echo -ne "${prompt} [${default}]: "
    IFS= read -r input
    # printf -v, not eval: quotes, $ and backticks in a password stay literal
    printf -v "$var_name" '%s' "${input:-$default}"
}

echo -e "${YELLOW}📍 Specify the path to docker-compose.yml for Remnawave:${NC}"
echo -e "${BLUE}  1) /root/remnawave${NC}"
echo -e "${BLUE}  2) /opt/remnawave${NC}"
echo -e "${BLUE}  3) Enter manually${NC}"
echo -e "${GREEN}Note:${NC} Info from .env and other files will be read from this path."
echo -ne "Choose an option (1-3) [2]: "
read choice
choice=${choice:-2}

case $choice in
    1) COMPOSE_PATH="/root/remnawave" ;;
    2) COMPOSE_PATH="/opt/remnawave" ;;
    3) prompt_input "${YELLOW}Enter the path manually${NC}" COMPOSE_PATH "" ;;
    *) COMPOSE_PATH="/opt/remnawave" ;;
esac

if [ ! -f "$COMPOSE_PATH/docker-compose.yml" ]; then
    echo -e "${RED}✖ Error: docker-compose.yml not found at $COMPOSE_PATH${NC}"
    exit 1
fi

echo -e "${YELLOW}📁 Do you want to backup the entire folder ($COMPOSE_PATH)?${NC}"
echo -e "${BLUE}  1) Yes, backup all files and subfolders${NC}"
echo -e "${BLUE}  2) No, backup only specific files (docker-compose.yml, .env, app-config.json)${NC}"
echo -ne "Choose an option (1-2) [2]: "
read backup_choice
backup_choice=${backup_choice:-2}

case $backup_choice in
    1) BACKUP_ENTIRE_FOLDER="true" ;;
    2) BACKUP_ENTIRE_FOLDER="false" ;;
    *) BACKUP_ENTIRE_FOLDER="false" ;;
esac

read_env_var() {
    local var_name="$1"
    local file="$2"
    local value
    # Читаем значение и обрабатываем случаи с пробелами и кавычками
    value=$(grep "^$var_name=" "$file" | cut -d '=' -f 2- | head -n 1)
    # Убираем возможные комментарии в конце строки
    value=$(echo "$value" | sed 's/[[:space:]]*#.*$//')
    echo "$value"
}

if [ -f "$COMPOSE_PATH/.env" ]; then
    echo -e "${GREEN}✔ .env file found at $COMPOSE_PATH. Using it for DB connection.${NC}"
    USE_ENV=true
    POSTGRES_USER=$(read_env_var "POSTGRES_USER" "$COMPOSE_PATH/.env")
    POSTGRES_PASSWORD=$(read_env_var "POSTGRES_PASSWORD" "$COMPOSE_PATH/.env")
    POSTGRES_DB=$(read_env_var "POSTGRES_DB" "$COMPOSE_PATH/.env")
    POSTGRES_USER=$(echo "$POSTGRES_USER" | sed 's/^"//;s/"$//')
    POSTGRES_PASSWORD=$(echo "$POSTGRES_PASSWORD" | sed 's/^"//;s/"$//')
    POSTGRES_DB=$(echo "$POSTGRES_DB" | sed 's/^"//;s/"$//')
    
    # Проверяем что все необходимые переменные заданы
    if [ -z "$POSTGRES_USER" ]; then
        echo -e "${RED}✖ Error: POSTGRES_USER not found or empty in .env file!${NC}"
        exit 1
    fi
    if [ -z "$POSTGRES_DB" ]; then
        echo -e "${RED}✖ Error: POSTGRES_DB not found or empty in .env file!${NC}"
        exit 1
    fi
    if [ -z "$POSTGRES_PASSWORD" ]; then
        echo -e "${RED}✖ Error: POSTGRES_PASSWORD not found or empty in .env file!${NC}"
        exit 1
    fi
    
    echo -e "${BLUE}Using database config: User=$POSTGRES_USER, DB=$POSTGRES_DB${NC}"
else
    echo -e "${YELLOW}⚠ .env file not found at $COMPOSE_PATH.${NC}"
    echo -e "${BLUE}You’ll need to enter DB connection details manually.${NC}"
    USE_ENV=false
    prompt_input "${YELLOW}Enter POSTGRES_USER${NC}" POSTGRES_USER "postgres"
    prompt_input "${YELLOW}Enter POSTGRES_PASSWORD${NC}" POSTGRES_PASSWORD ""
    prompt_input "${YELLOW}Enter POSTGRES_DB${NC}" POSTGRES_DB "postgres"
fi

DB_CONTAINER=$(docker ps --filter "name=remnawave-db" --format "{{.Names}}")
if [ -z "$DB_CONTAINER" ]; then
    echo -e "${RED}✖ Error: Database container 'remnawave-db' not found!${NC}"
    echo -e "${BLUE}Please enter the correct container name for the database:${NC}"
    prompt_input "${YELLOW}Enter DB container name${NC}" DB_CONTAINER "remnawave-db"
fi

echo -e "${YELLOW}📡 Telegram Settings:${NC}"
prompt_input "${BLUE}Enter Telegram Bot Token (from @BotFather)${NC}" TELEGRAM_BOT_TOKEN ""
prompt_input "${BLUE}Enter Telegram Chat/Channel ID (e.g., -1001234567890)${NC}" TELEGRAM_CHAT_ID ""
prompt_input "${BLUE}Enter Telegram Topic ID (optional, press Enter to skip)${NC}" TELEGRAM_TOPIC_ID ""

if [ -z "$TELEGRAM_BOT_TOKEN" ] || [ -z "$TELEGRAM_CHAT_ID" ]; then
    echo -e "${RED}✖ Error: Telegram Bot Token and Chat ID are required!${NC}"
    exit 1
fi

BACKUP_SCRIPT="$COMPOSE_PATH/backup.sh"

# Читаем прокси из .env панели (если задан и раскомментирован)
TELEGRAM_BOT_PROXY=""
if [ -f "$COMPOSE_PATH/.env" ]; then
    TELEGRAM_BOT_PROXY=$(grep "^TELEGRAM_BOT_PROXY=" "$COMPOSE_PATH/.env" | cut -d'=' -f2- | sed 's/^"//;s/"$//')
    if [ -n "$TELEGRAM_BOT_PROXY" ] && [ "$TELEGRAM_BOT_PROXY" != "change_me" ]; then
        echo -e "${GREEN}✔ Found Telegram proxy in .env: $TELEGRAM_BOT_PROXY${NC}"
    else
        TELEGRAM_BOT_PROXY=""
    fi
fi

# The generated script holds the bot token and DB password: root-only
( umask 077; : > "$BACKUP_SCRIPT" ) || exit 1
chmod 700 "$BACKUP_SCRIPT"

# Settings are written with printf %q: a password or token containing ", $ or
# backticks must stay data, not become code in the generated script
{
    echo '#!/bin/bash'
    echo '# Generated by remnawave-backup.sh'
    echo '# Archives and dumps contain the database and .env secrets: root-only'
    echo 'umask 077'
    printf 'COMPOSE_PATH=%q\n' "$COMPOSE_PATH"
    printf 'TELEGRAM_BOT_TOKEN=%q\n' "$TELEGRAM_BOT_TOKEN"
    printf 'TELEGRAM_CHAT_ID=%q\n' "$TELEGRAM_CHAT_ID"
    printf 'TELEGRAM_TOPIC_ID=%q\n' "$TELEGRAM_TOPIC_ID"
    printf 'TELEGRAM_BOT_PROXY=%q\n' "$TELEGRAM_BOT_PROXY"
    printf 'DB_CONTAINER=%q\n' "$DB_CONTAINER"
    printf 'POSTGRES_USER=%q\n' "$POSTGRES_USER"
    printf 'POSTGRES_PASSWORD=%q\n' "$POSTGRES_PASSWORD"
    printf 'POSTGRES_DB=%q\n' "$POSTGRES_DB"
    printf 'BACKUP_ENTIRE_FOLDER=%q\n' "$BACKUP_ENTIRE_FOLDER"
} > "$BACKUP_SCRIPT"

cat << 'EOF' >> "$BACKUP_SCRIPT"
cd "$COMPOSE_PATH" || { echo "Error: Could not change to $COMPOSE_PATH"; exit 1; }
MAX_SIZE_MB=49
STAMP="$(date +%Y%m%d_%H%M%S)"
BACKUP_DATE="$(date '+%Y-%m-%d %H:%M:%S UTC')"
# Archives that could not be delivered stay here instead of being deleted
LOCAL_KEEP_DIR="$COMPOSE_PATH/backups"

# Private per-run work dir, removed on any exit (no dumps or .env left in /tmp)
WORK_DIR=$(mktemp -d "/tmp/remnawave_backup.XXXXXX") || { echo "Error: Could not create temp dir"; exit 1; }
trap 'rm -rf "$WORK_DIR"' EXIT
BACKUP_DIR="$WORK_DIR/backup_$STAMP"
ARCHIVE_NAME="$WORK_DIR/backup_$STAMP.tar.gz"
RESPONSE_FILE="$WORK_DIR/telegram_response.json"
mkdir -p "$BACKUP_DIR"

keep_local_copy() {
    mkdir -p "$LOCAL_KEEP_DIR" && chmod 700 "$LOCAL_KEEP_DIR"
    if cp "$ARCHIVE_NAME" "$LOCAL_KEEP_DIR/backup_$STAMP.tar.gz"; then
        echo "Backup kept locally: $LOCAL_KEEP_DIR/backup_$STAMP.tar.gz"
    else
        echo "Error: could not keep a local copy of the backup either"
    fi
}

export PGPASSWORD="$POSTGRES_PASSWORD"
if ! docker exec "$DB_CONTAINER" pg_dump -U "$POSTGRES_USER" -d "$POSTGRES_DB" > "$BACKUP_DIR/db_backup.sql"; then
    echo "Error: Failed to create database backup"
    unset PGPASSWORD
    exit 1
fi
unset PGPASSWORD

if [ "$BACKUP_ENTIRE_FOLDER" = "true" ]; then
    # Whole folder except backups/ (local archives would be packed into every new
    # one) and any db_backup.sql* left there (e.g. by restore.sh): it would
    # overwrite the fresh dump written above
    for entry in "$COMPOSE_PATH"/* "$COMPOSE_PATH"/.[!.]*; do
        [ -e "$entry" ] || continue
        case "$(basename "$entry")" in
            backups|db_backup.sql*) continue ;;
        esac
        cp -a "$entry" "$BACKUP_DIR/" || { echo "Error: Failed to copy $entry"; exit 1; }
    done
    CONTENTS="📁 Entire folder ($COMPOSE_PATH, without backups/)
📋 db_backup.sql"
else
    cp docker-compose.yml "$BACKUP_DIR/" || { echo "Error: Failed to copy docker-compose.yml"; exit 1; }
    [ -f .env ] && cp .env "$BACKUP_DIR/" || echo "File .env not found, skipping"
    [ -f app-config.json ] && cp app-config.json "$BACKUP_DIR/" || echo "File app-config.json not found, skipping"
    CONTENTS=""
    [ -f "$BACKUP_DIR/db_backup.sql" ] && CONTENTS="$CONTENTS📋 db_backup.sql
"
    [ -f "$BACKUP_DIR/docker-compose.yml" ] && CONTENTS="$CONTENTS📄 docker-compose.yml
"
    [ -f "$BACKUP_DIR/.env" ] && CONTENTS="$CONTENTS🔑 .env
"
    [ -f "$BACKUP_DIR/app-config.json" ] && CONTENTS="$CONTENTS⚙️ app-config.json
"
fi

if ! tar -czf "$ARCHIVE_NAME" -C "$BACKUP_DIR" .; then
    echo "Error: Failed to create archive"
    exit 1
fi

ARCHIVE_SIZE=$(du -m "$ARCHIVE_NAME" | cut -f1)
MESSAGE=$(printf "🔔 Remnawave Backup\n📅 Date: %s\n📦 Archive contents:\n%s" "$BACKUP_DATE" "$CONTENTS")

# The token (part of the URL) and proxy credentials reach curl through a config
# on stdin rather than argv, where any local user could read them with `ps`
curl_config() {
    local v
    v=$(printf '%s' "https://api.telegram.org/bot$TELEGRAM_BOT_TOKEN/sendDocument" | sed 's/\\/\\\\/g; s/"/\\"/g')
    printf 'url = "%s"\n' "$v"
    if [ -n "$TELEGRAM_BOT_PROXY" ]; then
        v=$(printf '%s' "$TELEGRAM_BOT_PROXY" | sed 's/\\/\\\\/g; s/"/\\"/g')
        printf 'proxy = "%s"\n' "$v"
    fi
}

# Returns non-zero on a curl error or when Telegram answers "ok": false
send_telegram() {
    local file="$1"
    local caption="$2"
    local topic_args=()
    [ -n "$TELEGRAM_TOPIC_ID" ] && topic_args=(--form-string "message_thread_id=$TELEGRAM_TOPIC_ID")
    rm -f "$RESPONSE_FILE"
    curl_config | curl -s -K - \
        --form-string "chat_id=$TELEGRAM_CHAT_ID" \
        "${topic_args[@]}" \
        -F "document=@$file" \
        --form-string "caption=$caption" \
        -o "$RESPONSE_FILE" || return 1
    grep -q '"ok":true' "$RESPONSE_FILE" 2>/dev/null
}

if [ "$ARCHIVE_SIZE" -gt "$MAX_SIZE_MB" ]; then
    echo "Archive size ($ARCHIVE_SIZE MB) exceeds $MAX_SIZE_MB MB, splitting into parts..."
    split -b 49m "$ARCHIVE_NAME" "$WORK_DIR/part_"
    PARTS=("$WORK_DIR"/part_*)
    PART_COUNT=${#PARTS[@]}
    for i in "${!PARTS[@]}"; do
        PART_FILE="${PARTS[$i]}"
        PART_NUM=$((i + 1))
        PART_MESSAGE=$(printf "🔔 Remnawave Backup (Part %d of %d)\n📅 Date: %s\n📦 Archive contents:\n\n%s" "$PART_NUM" "$PART_COUNT" "$BACKUP_DATE" "$CONTENTS")
        if ! send_telegram "$PART_FILE" "$PART_MESSAGE"; then
            echo "Error sending part $PART_NUM:"
            cat "$RESPONSE_FILE" 2>/dev/null; echo
            keep_local_copy
            exit 1
        fi
        echo "Part $PART_NUM of $PART_COUNT sent successfully"
    done
else
    if ! send_telegram "$ARCHIVE_NAME" "$MESSAGE"; then
        echo "Error sending archive to Telegram:"
        cat "$RESPONSE_FILE" 2>/dev/null; echo
        keep_local_copy
        exit 1
    fi
    echo "Archive successfully sent to Telegram"
fi
EOF

chmod 700 "$BACKUP_SCRIPT"

echo -e "${GREEN}====================================================${NC}"
echo -e "${GREEN}   Backup script created successfully at: $BACKUP_SCRIPT${NC}"
echo -e "${GREEN}====================================================${NC}"
echo -e "${BLUE}To run it, use: ${YELLOW}$BACKUP_SCRIPT${NC}"
echo -e "${BLUE}To add to crontab, run '${YELLOW}crontab -e${BLUE}' and add, e.g.:${NC}"
echo -e "${YELLOW}0 */2 * * * $BACKUP_SCRIPT${NC}"
