#!/bin/bash

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

echo -e "${GREEN}====================================================${NC}"
echo -e "${GREEN}   Welcome to Remnawave Backup Restore Script${NC}"
echo -e "${GREEN}====================================================${NC}"
echo -e "${BLUE}This script will restore your Remnawave backup.${NC}"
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

echo -e "${YELLOW}📍 Specify the directory where to restore the backup:${NC}"
echo -e "${BLUE}  1) /root/remnawave${NC}"
echo -e "${BLUE}  2) /opt/remnawave${NC}"
echo -e "${BLUE}  3) Enter manually${NC}"
echo -ne "Choose an option (1-3) [2]: "
read choice
choice=${choice:-2}

case $choice in
    1) RESTORE_PATH="/root/remnawave" ;;
    2) RESTORE_PATH="/opt/remnawave" ;;
    3) prompt_input "${YELLOW}Enter the path manually${NC}" RESTORE_PATH "" ;;
    *) RESTORE_PATH="/opt/remnawave" ;;
esac

mkdir -p "$RESTORE_PATH" || { echo -e "${RED}✖ Error: Could not create directory $RESTORE_PATH${NC}"; exit 1; }

echo -e "${YELLOW}📦 Specify the path to the backup archive (.tar.gz):${NC}"
echo -e "${BLUE}Example: /tmp/backup_20250401_112710.tar.gz${NC}"
prompt_input "${BLUE}Enter the path${NC}" BACKUP_ARCHIVE ""

echo -e "${BLUE}Checking archive path: $BACKUP_ARCHIVE${NC}"
if [ -z "$BACKUP_ARCHIVE" ] || [ ! -f "$BACKUP_ARCHIVE" ]; then
    echo -e "${RED}✖ Error: Backup archive not found at '$BACKUP_ARCHIVE'${NC}"
    exit 1
fi

# This script understands archives made by remnawave-backup.sh: db_backup.sql
# (optionally .gz) next to docker-compose.yml at the archive root. Backups made
# by remnawave.sh (one top-level directory with database.sql) are restored with
# `remnawave restore` — anything else is refused instead of "succeeding" blindly.
ARCHIVE_LIST=$(tar -tzf "$BACKUP_ARCHIVE" 2>/dev/null) || {
    echo -e "${RED}✖ Error: '$BACKUP_ARCHIVE' is not a readable .tar.gz archive${NC}"
    exit 1
}
DB_MEMBER=$(printf '%s\n' "$ARCHIVE_LIST" | grep -E '^(\./)?db_backup\.sql(\.gz)?$' | head -1)
if [ -z "$DB_MEMBER" ]; then
    if printf '%s\n' "$ARCHIVE_LIST" | grep -qE '^[^/]+/(database\.sql|backup-metadata\.json)$'; then
        echo -e "${RED}✖ Error: this archive was created by remnawave.sh, not by remnawave-backup.sh${NC}"
        echo -e "${BLUE}Restore it with: ${YELLOW}sudo remnawave restore --file $BACKUP_ARCHIVE${NC}"
    else
        echo -e "${RED}✖ Error: unrecognised archive layout (no db_backup.sql at the archive root)${NC}"
    fi
    exit 1
fi

echo -e "${YELLOW}🔧 Choose restore mode:${NC}"
echo -e "${BLUE}  1) Full restore (replace all files and database)${NC}"
echo -e "${BLUE}  2) Restore only database (keep existing files)${NC}"
echo -ne "Choose an option (1-2) [1]: "
read mode
mode=${mode:-1}

if ! command -v docker >/dev/null 2>&1; then
    echo -e "${YELLOW}⚠ Docker not found. Installing Docker...${NC}"
    curl -fsSL https://get.docker.com | sh
    if [ $? -ne 0 ]; then
        echo -e "${RED}✖ Error: Failed to install Docker${NC}"
        exit 1
    fi
    systemctl start docker
    systemctl enable docker
fi

if ! docker compose version >/dev/null 2>&1; then
    echo -e "${RED}✖ Error: Docker Compose V2 (docker compose) is required but not found.${NC}"
    echo -e "${BLUE}Please ensure you have a recent version of Docker installed.${NC}"
    exit 1
fi

if [ "$mode" = "1" ]; then
    echo -e "${BLUE}Extracting backup archive to $RESTORE_PATH...${NC}"
    tar -xzvf "$BACKUP_ARCHIVE" -C "$RESTORE_PATH"
    if [ $? -ne 0 ]; then
        echo -e "${RED}✖ Error: Failed to extract archive${NC}"
        exit 1
    fi
fi

if [ -f "$RESTORE_PATH/docker-compose.yml" ]; then
    cd "$RESTORE_PATH" || { echo -e "${RED}✖ Error: Could not change to $RESTORE_PATH${NC}"; exit 1; }
    if [ "$mode" = "2" ]; then
        DB_TMP=$(mktemp -d) || exit 1
        if ! tar -xzf "$BACKUP_ARCHIVE" -C "$DB_TMP" "$DB_MEMBER"; then
            rm -rf "$DB_TMP"
            echo -e "${RED}✖ Error: Failed to extract db_backup.sql from archive${NC}"
            exit 1
        fi
        mv -f "$DB_TMP/$DB_MEMBER" "$RESTORE_PATH/$(basename "$DB_MEMBER")"
        rm -rf "$DB_TMP"
    fi
    if [ -f "$RESTORE_PATH/db_backup.sql.gz" ]; then
        gunzip -f "$RESTORE_PATH/db_backup.sql.gz" || { echo -e "${RED}✖ Error: Failed to decompress db_backup.sql.gz${NC}"; exit 1; }
    fi

    if [ -f "$RESTORE_PATH/.env" ]; then
        echo -e "${GREEN}✔ Found .env file, loading database credentials...${NC}"
        while IFS='=' read -r key value; do
            if [[ -z "$key" || "$key" =~ ^[[:space:]]*# ]]; then
                continue
            fi
            key=$(echo "$key" | tr -d '[:space:]')
            value=$(echo "$value" | tr -d '[:space:]')
            export "$key=$value"
        done < "$RESTORE_PATH/.env"
    else
        echo -e "${YELLOW}⚠ No .env file found in $RESTORE_PATH${NC}"
    fi

    if [ -z "$POSTGRES_USER" ] || [ -z "$POSTGRES_DB" ] || [ -z "$POSTGRES_PASSWORD" ]; then
        echo -e "${YELLOW}⚠ Database credentials not fully found in .env or environment. Please provide them.${NC}"
        prompt_input "${BLUE}Enter PostgreSQL username${NC}" POSTGRES_USER "${POSTGRES_USER:-postgres}"
        prompt_input "${BLUE}Enter PostgreSQL database name${NC}" POSTGRES_DB "${POSTGRES_DB:-remnawave}"
        prompt_input "${BLUE}Enter PostgreSQL password${NC}" POSTGRES_PASSWORD ""
    fi
    export PGPASSWORD="$POSTGRES_PASSWORD"

    echo -e "${BLUE}Starting database container...${NC}"
    docker compose up -d remnawave-db
    if [ $? -ne 0 ]; then
        echo -e "${RED}✖ Error: Failed to start remnawave-db${NC}"
        exit 1
    fi

    echo -e "${BLUE}Waiting for database container to be ready...${NC}"
    for _ in $(seq 1 60); do
        docker exec remnawave-db pg_isready -U "$POSTGRES_USER" >/dev/null 2>&1 && break
        sleep 1
    done

    if [ -f "$RESTORE_PATH/db_backup.sql" ]; then
        echo -e "${YELLOW}⚠ Warning: This will replace all data in the database '$POSTGRES_DB' as user '$POSTGRES_USER'.${NC}"
        echo -ne "${BLUE}Do you want to proceed? (y/N): ${NC}"
        read confirm
        if [ "$confirm" != "y" ] && [ "$confirm" != "Y" ]; then
            echo -e "${RED}✖ Restore aborted by user${NC}"
            exit 1
        fi

        # Safety dump of the current data before anything is dropped
        SAFETY_DUMP="${RESTORE_PATH%/}_pre_restore_$(date +%Y%m%d_%H%M%S).sql"
        echo -e "${BLUE}Saving current database to $SAFETY_DUMP...${NC}"
        if ! ( umask 077; docker exec remnawave-db pg_dump -U "$POSTGRES_USER" -d "$POSTGRES_DB" > "$SAFETY_DUMP" ) || [ ! -s "$SAFETY_DUMP" ]; then
            rm -f "$SAFETY_DUMP"
            echo -e "${RED}✖ Error: Could not dump the current database, nothing was changed${NC}"
            exit 1
        fi
        echo -e "${GREEN}✔ Current database saved: $SAFETY_DUMP${NC}"

        echo -e "${BLUE}Dropping existing schema in database '$POSTGRES_DB'...${NC}"
        docker exec remnawave-db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "DROP SCHEMA public CASCADE; CREATE SCHEMA public;"
        if [ $? -ne 0 ]; then
            echo -e "${RED}✖ Error: Failed to drop schema${NC}"
            docker compose logs remnawave-db
            exit 1
        fi

        echo -e "${BLUE}Restoring database dump...${NC}"
        docker exec -i remnawave-db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" --set ON_ERROR_STOP=on < "$RESTORE_PATH/db_backup.sql"
        if [ $? -ne 0 ]; then
            echo -e "${RED}✖ Error: Failed to restore database${NC}"
            docker compose logs remnawave-db
            echo -e "${BLUE}Putting the previous database back from $SAFETY_DUMP...${NC}"
            if docker exec remnawave-db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "DROP SCHEMA public CASCADE; CREATE SCHEMA public;" >/dev/null \
                && docker exec -i remnawave-db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" < "$SAFETY_DUMP" >/dev/null; then
                echo -e "${YELLOW}⚠ Previous database restored${NC}"
            else
                echo -e "${RED}✖ Could not put the previous database back; import $SAFETY_DUMP manually${NC}"
            fi
            exit 1
        fi
        echo -e "${GREEN}✔ Database restored successfully${NC}"

        echo -e "${BLUE}Stopping database container...${NC}"
        docker compose down
        if [ $? -ne 0 ]; then
            echo -e "${RED}✖ Error: Failed to stop containers${NC}"
            exit 1
        fi
    else
        echo -e "${RED}✖ Error: db_backup.sql was not extracted to $RESTORE_PATH${NC}"
        exit 1
    fi

    echo -e "${BLUE}Starting all containers (migrations will be applied automatically if needed)...${NC}"
    docker compose up -d
    if [ $? -ne 0 ]; then
        echo -e "${RED}✖ Error: Failed to start containers${NC}"
        exit 1
    fi
else
    echo -e "${RED}✖ Error: docker-compose.yml not found. Required for database restore.${NC}"
    exit 1
fi

echo -e "${GREEN}====================================================${NC}"
echo -e "${GREEN}   Backup restored successfully at: $RESTORE_PATH${NC}"
echo -e "${GREEN}   Containers are running.${NC}"
echo -e "${GREEN}====================================================${NC}"
echo -e "${BLUE}Check container status with: ${YELLOW}docker compose ps${NC}"
