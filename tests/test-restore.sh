#!/usr/bin/env bash
# Restore safety: path pinning, staging + real rollback, honest exit status,
# Telegram bot import ordering. Runs the real restore functions from
# remnawave.sh against a fake /opt in a sandbox with docker/tar stubbed.
# shellcheck disable=SC2034
. "$(cd "$(dirname "$0")" && pwd)/lib/harness.sh"
SUITE_NAME="restore"

RESTORE_FUNCS='restore_stop_app_services|restore_abs_path|restore_path_is_inside|restore_resolve_target_dir|resolve_db_container|resolve_db_volume|restore_read_pg_creds|restore_wait_pg_ready|restore_confirm_without_safety_dump|get_db_service_name|ensure_db_volume_pg_compatibility|log_restore_operation|check_system_resources|validate_sql_integrity|validate_extracted_backup|create_safety_backup|rollback_from_safety_backup|restore_full_rollback|restore_telegram_bots|restore_from_backup|restore_full_from_archive|restore_database_only|restore_database_in_existing_installation'

eval "$(awk -v names="^(${RESTORE_FUNCS})\\\\(\\\\) \\\\{$" '
    $0 ~ names { inside = 1 }
    inside { print }
    inside && $0 == "}" { inside = 0 }
' "$SCRIPT_UNDER_TEST")"

for fn in ${RESTORE_FUNCS//|/ }; do
    declare -F "$fn" >/dev/null || { echo "FATAL: $fn not found in remnawave.sh" >&2; exit 1; }
done

# --- boundaries that are not under test ----------------------------------------
check_system_requirements_for_restore() { return 0; }
verify_restore_integrity() { return "${STUB_INTEGRITY:-0}"; }
get_panel_version() { echo "unknown"; }
check_version_compatibility() { return "${STUB_VERSION_RC:-0}"; }
sleep() { :; }
free() { echo "Mem: 0 0 0 0 0 4000"; echo "Mem: 0 0 0 0 0 4000"; }
SCRIPT_VERSION="6.8.1"
NODE_IP="203.0.113.1"

REAL_TAR="$(command -v tar)"

install_restore_stubs() {
    cat > "$SANDBOX/bin/docker" <<'STUB'
#!/usr/bin/env bash
echo "[$(basename "$PWD")] $*" >> "$DOCKER_LOG"
if [ "$1" = "compose" ]; then
    shift
    case "$1" in
        ps)
            if [ "$2" = "-q" ]; then
                [ -f "$SANDBOX/running" ] && echo "cid0123456789"
            fi
            exit 0 ;;
        down|stop) rm -f "$SANDBOX/running"; exit 0 ;;
        up) touch "$SANDBOX/running"; exit 0 ;;
        config) exit 1 ;;
        *) exit 0 ;;
    esac
fi
case "$1" in
    inspect)
        case "$*" in
            *Health.Status*) echo "healthy" ;;
            *"{{.Name}}"*) echo "/remnawave-db" ;;
        esac
        exit 0 ;;
    volume)
        [ "$2" = "inspect" ] && exit 1
        exit 0 ;;
    ps)
        printf '%b\n' "${STUB_CONTAINERS:-}"
        exit 0 ;;
    exec)
        case "$*" in
            *pg_isready*) exit 0 ;;
            *pg_dump*)
                [ "${STUB_PGDUMP_FAIL:-0}" = "1" ] && exit 1
                printf -- '-- PostgreSQL database dump\n-- SAFETY DUMP of current data\nCREATE TABLE users (id int);\n'
                exit 0 ;;
            *"ON_ERROR_STOP=on"*)
                cat > "$SANDBOX/imported.sql"
                [ "${STUB_IMPORT_FAIL:-0}" = "1" ] && { echo "ERROR: relation broken" >&2; exit 3; }
                exit 0 ;;
            *"SELECT COUNT"*) echo " 5"; exit 0 ;;
            *" -i "*psql*)
                # rollback / bot imports read the dump from stdin
                cat > "$SANDBOX/stdin-import-$(date +%s%N).sql"
                exit 0 ;;
            *) exit 0 ;;
        esac ;;
esac
exit 0
STUB
    cat > "$SANDBOX/bin/tar" <<STUB
#!/usr/bin/env bash
if [ "\${STUB_TAR_EXTRACT_FAIL:-0}" = "1" ]; then
    for a in "\$@"; do
        case "\$a" in -x*|-*x*f*) [[ "\$a" == -*x* ]] && { echo "tar: Unexpected EOF in archive" >&2; exit 2; } ;; esac
    done
fi
exec "$REAL_TAR" "\$@"
STUB
    chmod +x "$SANDBOX/bin/docker" "$SANDBOX/bin/tar"
}

COMPOSE_YML='services:
    remnawave-db:
        image: postgres:17
        container_name: '"'"'remnawave-db'"'"'
        volumes:
            - remnawave-db-data:/var/lib/postgresql/data

    remnawave:
        image: remnawave/backend:2.1.0
        container_name: '"'"'remnawave'"'"'

volumes:
    remnawave-db-data:
        name: remnawave-db-data'

ENV_FILE_CONTENT='POSTGRES_USER=postgres
POSTGRES_PASSWORD=secret
POSTGRES_DB=postgres
APP_PORT=3000'

# Fresh sandbox: running install at $OPT/remnawave + a backup archive
setup_restore_case() {
    setup_sandbox
    install_restore_stubs
    unset STUB_IMPORT_FAIL STUB_PGDUMP_FAIL STUB_TAR_EXTRACT_FAIL STUB_INTEGRITY STUB_VERSION_RC STUB_CONTAINERS
    OPT="$SANDBOX/opt"
    TARGET="$OPT/remnawave"
    export RESTORE_SAFETY_DIR="$SANDBOX/restore_backups"
    APP_DIR="$TARGET"
    mkdir -p "$TARGET/backups" "$SANDBOX/incoming"
    printf '%s\n' "$COMPOSE_YML" > "$TARGET/docker-compose.yml"
    printf '%s\n' "$ENV_FILE_CONTENT" > "$TARGET/.env"
    echo old > "$TARGET/OLD_MARKER"
    echo "older archive" > "$TARGET/backups/old_backup.tar.gz"
    touch "$SANDBOX/running"

    local src="$SANDBOX/build/temp_20250101_000000"
    mkdir -p "$src"
    printf '%s\n' "$COMPOSE_YML" > "$src/docker-compose.yml"
    printf '%s\n' "$ENV_FILE_CONTENT" > "$src/.env"
    echo new > "$src/NEW_MARKER"
    printf -- '-- PostgreSQL database dump\nCREATE TABLE users (id int, name text);\nINSERT INTO users VALUES (1, %s);\n-- padding padding padding padding\n' "'restored'" > "$src/database.sql"
    "$REAL_TAR" -czf "$SANDBOX/incoming/backup.tar.gz" -C "$SANDBOX/build" temp_20250101_000000
}

# run_restore <dir to run from> <file> [name] [base] [database_only]
run_restore() {
    local dir="$1" file="$2" name="${3-remnawave}" base="${4-$OPT}" dbonly="${5:-false}"
    OUT=$(cd "$dir" && restore_from_backup "$file" "$name" "$dbonly" true true "$base" 2>&1 </dev/null)
    RC=$?
}

target_untouched() {
    [ -f "$TARGET/OLD_MARKER" ] && [ ! -e "$TARGET/NEW_MARKER" ]
}

echo "== $SUITE_NAME =="

# --- A1: path handling -----------------------------------------------------------

setup_restore_case
run_restore "$SANDBOX/incoming" "./backup.tar.gz"
it "relative --file from another directory restores successfully"
assert_rc "$RC" 0
it "and the restored tree replaced the old one"
if [ -f "$TARGET/NEW_MARKER" ] && [ ! -e "$TARGET/OLD_MARKER" ]; then pass; else fail "target content not replaced" "$(ls -A "$TARGET")"; fi
it "and the backup SQL was imported"
assert_contains "$(cat "$SANDBOX/imported.sql" 2>/dev/null)" "'restored'"
it "and the pre-restore directory is cleaned up"
assert_eq "$(find "$OPT" -maxdepth 1 -name 'remnawave.pre-restore-*' | wc -l | tr -d ' ')" "0"
it "and the previous database dump is kept"
assert_eq "$(find "$OPT/backups" -name database_safety.sql | wc -l | tr -d ' ')" "1"
teardown_sandbox

setup_restore_case
mv "$SANDBOX/incoming/backup.tar.gz" "$TARGET/backups/backup.tar.gz"
run_restore "$TARGET" "backups/backup.tar.gz"
it "relative --file run from inside the install dir succeeds"
assert_rc "$RC" 0
it "reports completion"
assert_contains "$OUT" "Restore Completed!"
it "the backup archive inside the install dir survives the restore"
assert_file_exists "$TARGET/backups/backup.tar.gz"
it "older local backups are carried over into the restored install"
assert_file_exists "$TARGET/backups/old_backup.tar.gz"
teardown_sandbox

setup_restore_case
run_restore "$SANDBOX/incoming" "./missing.tar.gz"
it "a missing backup file fails before anything is stopped"
assert_rc "$RC" 1
it "and docker is never called"
assert_eq "$(wc -l < "$DOCKER_LOG" | tr -d ' ')" "0"
teardown_sandbox

setup_restore_case
run_restore "$SANDBOX/incoming" "$SANDBOX/incoming/backup.tar.gz" ""
it "an empty --name is refused"
assert_rc "$RC" 1
it "and the install dir is untouched"
if target_untouched && [ -f "$SANDBOX/running" ]; then pass; else fail "target or services changed"; fi
teardown_sandbox

it "--path / --name opt (=> /opt) is refused"
restore_resolve_target_dir opt / >/dev/null 2>&1
assert_rc "$?" 1
it "a name with a slash is refused"
restore_resolve_target_dir "../etc" /opt >/dev/null 2>&1
assert_rc "$?" 1
it "a relative, non-existing --path is refused"
restore_resolve_target_dir remnawave "nonexistent-rel-dir" >/dev/null 2>&1
assert_rc "$?" 1
it "a normal name/path resolves"
assert_eq "$(restore_resolve_target_dir remnawave /opt 2>/dev/null)" "/opt/remnawave"

# --- A2: failure propagates --------------------------------------------------------

setup_restore_case
export STUB_IMPORT_FAIL=1
run_restore "$SANDBOX/incoming" "$SANDBOX/incoming/backup.tar.gz"
it "a failed DB import makes restore return non-zero"
if [ "$RC" -ne 0 ]; then pass; else fail "rc=$RC"; fi
it "and never prints 'Restore Completed!'"
assert_not_contains "$OUT" "Restore Completed!"
it "and prints a failure banner"
assert_contains "$OUT" "Restore was not completed"

# --- A3: rollback after the swap ---------------------------------------------------
it "after the failed import the previous install dir is back"
if target_untouched; then pass; else fail "target not rolled back" "$(ls -A "$TARGET" 2>&1)"; fi
it "the failed restore is kept aside for inspection"
assert_eq "$(find "$OPT" -maxdepth 1 -name 'remnawave.failed-restore-*' | wc -l | tr -d ' ')" "1"
it "the database is re-imported from the full safety dump"
assert_contains "$(cat "$SANDBOX"/stdin-import-*.sql 2>/dev/null)" "SAFETY DUMP"
it "services that were running are started again"
assert_contains "$(tail -1 "$DOCKER_LOG")" "compose up -d"
teardown_sandbox

setup_restore_case
export STUB_TAR_EXTRACT_FAIL=1
run_restore "$SANDBOX/incoming" "$SANDBOX/incoming/backup.tar.gz"
it "a tar extraction failure returns non-zero"
if [ "$RC" -ne 0 ]; then pass; else fail "rc=$RC"; fi
it "and leaves the install dir intact"
if target_untouched; then pass; else fail "target changed" "$(ls -A "$TARGET" 2>&1)"; fi
it "and never stops the services"
assert_not_contains "$(cat "$DOCKER_LOG")" "compose down"
it "and leaves no staging directory behind"
assert_eq "$(find "$OPT" -maxdepth 1 -name 'remnawave.restore-work.*' | wc -l | tr -d ' ')" "0"
teardown_sandbox

setup_restore_case
echo "just a file" > "$SANDBOX/build/loose.txt"
"$REAL_TAR" -czf "$SANDBOX/incoming/flat.tar.gz" -C "$SANDBOX/build" loose.txt
run_restore "$SANDBOX/incoming" "$SANDBOX/incoming/flat.tar.gz"
it "an archive with an unexpected structure fails"
if [ "$RC" -ne 0 ]; then pass; else fail "rc=$RC"; fi
it "and leaves the install dir intact"
if target_untouched; then pass; else fail "target changed"; fi
teardown_sandbox

setup_restore_case
rm "$SANDBOX/build/temp_20250101_000000/database.sql"
mkdir -p "$SANDBOX/build/temp_20250101_000000/database-volume"
echo 17 > "$SANDBOX/build/temp_20250101_000000/database-volume/PG_VERSION"
"$REAL_TAR" -czf "$SANDBOX/incoming/volume.tar.gz" -C "$SANDBOX/build" temp_20250101_000000
run_restore "$SANDBOX/incoming" "$SANDBOX/incoming/volume.tar.gz"
it "a volume-type backup is refused with a pointer to restore-volume.sh"
assert_contains "$OUT" "restore-volume.sh"
it "and the install dir is intact"
if target_untouched; then pass; else fail "target changed"; fi
teardown_sandbox

setup_restore_case
echo "not a directory" > "$SANDBOX/blocker"
export RESTORE_SAFETY_DIR="$SANDBOX/blocker/restore_backups"
run_restore "$SANDBOX/incoming" "$SANDBOX/incoming/backup.tar.gz"
it "restore aborts when the pre-restore archive cannot be written"
if [ "$RC" -ne 0 ]; then pass; else fail "rc=$RC"; fi
it "and the install dir is intact"
if target_untouched && [ -f "$SANDBOX/running" ]; then pass; else fail "target or services changed"; fi
teardown_sandbox

# --- A6: no safety dump, no DROP ---------------------------------------------------

setup_restore_case
export STUB_PGDUMP_FAIL=1
run_restore "$SANDBOX/incoming" "$SANDBOX/incoming/backup.tar.gz"
it "a failed safety dump aborts the restore (no TTY to confirm)"
if [ "$RC" -ne 0 ]; then pass; else fail "rc=$RC"; fi
it "before any schema is dropped or services stopped"
log="$(cat "$DOCKER_LOG")"
if [[ "$log" != *"DROP SCHEMA"* ]] && [[ "$log" != *"compose down"* ]] && target_untouched; then pass; else fail "destructive step ran" "$log"; fi
teardown_sandbox

setup_restore_case
rm -f "$SANDBOX/running"
run_restore "$SANDBOX/incoming" "$SANDBOX/incoming/backup.tar.gz"
it "a stopped DB is started just to take the safety dump"
assert_contains "$(cat "$DOCKER_LOG")" "compose up -d remnawave-db"
it "and the restore then succeeds"
assert_rc "$RC" 0
teardown_sandbox

setup_restore_case
printf -- '-- PostgreSQL database dump\nCREATE TABLE users (id int);\nINSERT INTO users VALUES (42);\n-- padding padding padding padding padding\n' > "$SANDBOX/incoming/db.sql"
export STUB_IMPORT_FAIL=1
OUT=$(cd "$SANDBOX/incoming" && printf 'y\n' | restore_from_backup "db.sql" remnawave true true true "$OPT" 2>&1)
RC=$?
it "database-only: failed import returns non-zero"
if [ "$RC" -ne 0 ]; then pass; else fail "rc=$RC"; fi
it "database-only: the full safety dump (not a schema-only copy) is re-imported"
assert_contains "$(cat "$SANDBOX"/stdin-import-*.sql 2>/dev/null)" "SAFETY DUMP"
it "database-only: panel services are stopped before the schema is dropped"
stop_line=$(grep -n -F "compose stop" "$DOCKER_LOG" | head -1 | cut -d: -f1)
drop_line=$(grep -n -F "DROP SCHEMA" "$DOCKER_LOG" | head -1 | cut -d: -f1)
if [ -n "$stop_line" ] && [ -n "$drop_line" ] && [ "$stop_line" -lt "$drop_line" ]; then pass; else fail "stop=$stop_line drop=$drop_line" "$(cat "$DOCKER_LOG")"; fi
it "database-only: services are started again after the rollback"
assert_contains "$(tail -1 "$DOCKER_LOG")" "compose up -d"
teardown_sandbox

setup_restore_case
printf -- '-- PostgreSQL database dump\nCREATE TABLE users (id int);\nINSERT INTO users VALUES (42);\n-- padding padding padding padding padding\n' > "$SANDBOX/incoming/db.sql"
OUT=$(cd "$SANDBOX/incoming" && printf 'y\n' | restore_from_backup "db.sql" remnawave true true true "$OPT" 2>&1)
RC=$?
it "database-only: a successful import returns 0"
assert_rc "$RC" 0
it "database-only: no panel service runs while the schema is dropped"
stop_line=$(grep -n -F "compose stop" "$DOCKER_LOG" | head -1 | cut -d: -f1)
drop_line=$(grep -n -F "DROP SCHEMA" "$DOCKER_LOG" | head -1 | cut -d: -f1)
up_after=$(awk -v d="${drop_line:-0}" 'NR > d && /compose up -d$/ { print NR; exit }' "$DOCKER_LOG")
if [ -n "$stop_line" ] && [ -n "$drop_line" ] && [ "$stop_line" -lt "$drop_line" ] && [ -n "$up_after" ]; then pass; else fail "stop=$stop_line drop=$drop_line up=$up_after" "$(cat "$DOCKER_LOG")"; fi
teardown_sandbox

# --- A7: restore under another name ------------------------------------------------

setup_restore_case
run_restore "$SANDBOX/incoming" "$SANDBOX/incoming/backup.tar.gz" newpanel
it "restoring under another name uses the compose container_name for the DB"
log="$(cat "$DOCKER_LOG")"
if [[ "$log" == *"exec -e PGPASSWORD=secret remnawave-db psql"* ]] && [[ "$log" != *"newpanel-db"* ]]; then pass; else fail "wrong DB container" "$(grep -m3 exec "$DOCKER_LOG")"; fi
it "and succeeds"
assert_rc "$RC" 0
teardown_sandbox

# --- A8: version check aborts before anything is stopped ----------------------------

setup_restore_case
echo '{"app_name":"remnawave","panel_version":"1.0.0"}' > "$SANDBOX/build/temp_20250101_000000/backup-metadata.json"
"$REAL_TAR" -czf "$SANDBOX/incoming/backup.tar.gz" -C "$SANDBOX/build" temp_20250101_000000
export STUB_VERSION_RC=2
run_restore "$SANDBOX/incoming" "$SANDBOX/incoming/backup.tar.gz"
it "declining the version-incompatibility prompt aborts"
if [ "$RC" -ne 0 ]; then pass; else fail "rc=$RC"; fi
it "without stopping services or touching the install dir"
if target_untouched && [[ "$(cat "$DOCKER_LOG")" != *"compose down"* ]]; then pass; else fail "services stopped or target changed"; fi
teardown_sandbox

# --- A4: Telegram bot import ordering ----------------------------------------------

setup_restore_case
BOTS="$SANDBOX/bot-target"
mkdir -p "$BOTS/telegram-bots/remnawave-telegram-shop/volumes"
printf 'CREATE TABLE orders (id int);\n' | gzip > "$BOTS/telegram-bots/remnawave-telegram-shop/bot-database.sql.gz"
echo data > "$SANDBOX/build/vol.txt"
"$REAL_TAR" -czf "$BOTS/telegram-bots/remnawave-telegram-shop/volumes/shop-data.tar.gz" -C "$SANDBOX/build" vol.txt
export STUB_CONTAINERS='remnawave-telegram-shop\nremnawave-telegram-shop-db'
OUT=$(printf 'y\n' | restore_telegram_bots "$BOTS" remnawave 2>&1)
RC=$?
log="$(cat "$DOCKER_LOG")"
line_of() { grep -n -F -- "$1" "$DOCKER_LOG" | head -1 | cut -d: -f1; }
it "bot restore never removes containers or volumes"
if [[ "$log" != *"down -v"* ]] && [[ "$log" != *"rm -f"* ]] && [[ "$log" != *"volume rm"* ]]; then pass; else fail "destructive docker call" "$log"; fi
it "bot DB is started before the dump is imported"
db_start=$(line_of "start remnawave-telegram-shop-db")
db_import=$(line_of "exec -i remnawave-telegram-shop-db psql")
bot_start=$(grep -n -E '\] start remnawave-telegram-shop$' "$DOCKER_LOG" | head -1 | cut -d: -f1)
if [ -n "$db_start" ] && [ -n "$db_import" ] && [ "$db_start" -lt "$db_import" ]; then pass; else fail "start=$db_start import=$db_import" "$log"; fi
it "the bot itself starts only after the import"
if [ -n "$bot_start" ] && [ "$db_import" -lt "$bot_start" ]; then pass; else fail "import=$db_import bot=$bot_start"; fi
it "the dump really reached psql"
assert_contains "$(cat "$SANDBOX"/stdin-import-*.sql 2>/dev/null)" "CREATE TABLE orders"
it "bot restore reports success"
assert_rc "$RC" 0
teardown_sandbox

it "generated restore-volume.sh wipes the volume in place instead of volume rm + merge"
rv="$(awk '/<< .RESTORE_SCRIPT_EOF.$/{f=1;next} /^RESTORE_SCRIPT_EOF$/{f=0} f' "$SCRIPT_UNDER_TEST" | grep -v '^[[:space:]]*#')"
if [[ "$rv" == *"find /target -mindepth 1 -delete"* ]] && [[ "$rv" != *"volume rm"* ]] && [[ "$rv" != *"down -v"* ]] && [[ "$rv" != *"rm -f \"\$container\""* ]]; then pass; else fail "restore-volume.sh still destructive/merging"; fi
it "generated backup script dumps the bot DB without a TTY and checks the pipe"
bk="$(awk '/<<.BACKUP_SCRIPT_EOF.$/{f=1;next} /^BACKUP_SCRIPT_EOF$/{f=0} f' "$SCRIPT_UNDER_TEST")"
if [[ "$bk" == *"set -o pipefail; docker exec \"\$bot_db_container\" pg_dumpall"* ]] && [[ "$bk" != *"docker exec -t"* ]]; then pass; else fail "pg_dumpall still via -t / unchecked pipe"; fi

# --- restore.sh (standalone, for remnawave-backup.sh archives) -----------------

# run_restore_sh <mode> : drives the interactive prompts (path, archive, mode, y)
run_restore_sh() {
    OUT=$(cd "$SANDBOX" && printf '3\n%s\n%s\n%s\ny\n' "$TARGET" "$SANDBOX/incoming/rb.tar.gz" "$1" \
        | bash "$REPO_ROOT/restore.sh" 2>&1)
    RC=$?
}

setup_restore_sh_case() {
    setup_restore_case
    mkdir -p "$SANDBOX/rb"
    printf '%s\n' "$COMPOSE_YML" > "$SANDBOX/rb/docker-compose.yml"
    printf '%s\n' "$ENV_FILE_CONTENT" > "$SANDBOX/rb/.env"
    printf -- '-- PostgreSQL database dump\nCREATE TABLE users (id int);\nINSERT INTO users VALUES (7);\n' > "$SANDBOX/rb/db_backup.sql"
    "$REAL_TAR" -czf "$SANDBOX/incoming/rb.tar.gz" -C "$SANDBOX/rb" .
}

setup_restore_sh_case
run_restore_sh 2
it "restore.sh (database only) succeeds"
assert_rc "$RC" 0
it "restore.sh imports the archive's dump"
assert_contains "$(cat "$SANDBOX/imported.sql" 2>/dev/null)" "VALUES (7)"
it "restore.sh removes the extracted db_backup.sql from the compose dir"
assert_file_missing "$TARGET/db_backup.sql"
it "restore.sh stops the panel services before dropping the schema"
stop_line=$(grep -n -F "compose stop" "$DOCKER_LOG" | head -1 | cut -d: -f1)
drop_line=$(grep -n -F "DROP SCHEMA" "$DOCKER_LOG" | head -1 | cut -d: -f1)
if [ -n "$stop_line" ] && [ -n "$drop_line" ] && [ "$stop_line" -lt "$drop_line" ]; then pass; else fail "stop=$stop_line drop=$drop_line" "$(cat "$DOCKER_LOG")"; fi
it "restore.sh starts everything again at the end"
assert_contains "$(tail -1 "$DOCKER_LOG")" "compose up -d"
teardown_sandbox

setup_restore_sh_case
export STUB_IMPORT_FAIL=1
run_restore_sh 2
it "restore.sh: a failed import exits non-zero"
if [ "$RC" -ne 0 ]; then pass; else fail "rc=$RC"; fi
it "restore.sh: the previous database is put back"
assert_contains "$OUT" "Previous database restored"
it "restore.sh: the stopped services are started again after the rollback"
assert_contains "$(tail -1 "$DOCKER_LOG")" "compose up -d"
it "restore.sh: the extracted dump is removed on failure too"
assert_file_missing "$TARGET/db_backup.sql"
teardown_sandbox

setup_restore_sh_case
run_restore_sh 1
it "restore.sh (full) succeeds and leaves no db_backup.sql in the compose dir"
if [ "$RC" -eq 0 ] && [ ! -e "$TARGET/db_backup.sql" ]; then pass; else fail "rc=$RC" "$(ls -A "$TARGET")"; fi
teardown_sandbox

# --- remnawave-backup.sh "entire folder": a stale dump never replaces the fresh one

it "remnawave-backup.sh entire-folder copy skips db_backup.sql* and backups/"
setup_sandbox
loop="$(awk '/^if \[ "\$BACKUP_ENTIRE_FOLDER" = "true" \]; then$/{f=1;next} f && /^    done$/{print; exit} f' "$REPO_ROOT/remnawave-backup.sh")"
COMPOSE_PATH="$SANDBOX/panel"; BACKUP_DIR="$SANDBOX/out"
mkdir -p "$COMPOSE_PATH/backups" "$BACKUP_DIR"
echo stale > "$COMPOSE_PATH/db_backup.sql"; echo stale > "$COMPOSE_PATH/db_backup.sql.gz"
echo compose > "$COMPOSE_PATH/docker-compose.yml"; echo old > "$COMPOSE_PATH/backups/a.tar.gz"
echo fresh > "$BACKUP_DIR/db_backup.sql"
eval "$loop"
if [ "$(cat "$BACKUP_DIR/db_backup.sql")" = fresh ] && [ ! -e "$BACKUP_DIR/db_backup.sql.gz" ] \
    && [ ! -e "$BACKUP_DIR/backups" ] && [ -f "$BACKUP_DIR/docker-compose.yml" ]; then pass
else fail "copy loop result wrong" "$(ls -A "$BACKUP_DIR"; cat "$BACKUP_DIR/db_backup.sql")"; fi
teardown_sandbox

it "generated backup script never lets a stale database.sql in \$APP_DIR replace the fresh dump"
if [[ "$bk" == *"--exclude='/database.sql'"* ]] && [[ "$bk" == *"--exclude='/database-volume/'"* ]]; then pass; else fail "rsync copies database.sql over the fresh dump"; fi

# --- generated backup script / restore-volume.sh: names from the compose file ----

it "generated backup script resolves the DB container and volume from docker-compose.yml"
if [[ "$bk" == *'db_container=$(compose_db_container)'* ]] && [[ "$bk" != *'db_container="${APP_NAME}-db"'* ]] \
    && [[ "$bk" == *'db_volume=$(compose_db_volume)'* ]] && [[ "$bk" != *'db_volume="${APP_NAME}-db-data"'* ]]; then pass; else fail "hardcoded \${APP_NAME}-db names left"; fi
it "generated restore-volume.sh resolves them the same way"
if [[ "$rv" == *'DB_CONTAINER=$(compose_db_container)'* ]] && [[ "$rv" == *'DB_VOLUME=$(compose_db_volume)'* ]]; then pass; else fail "restore-volume.sh still hardcodes names"; fi

setup_sandbox
eval "$(printf '%s\n' "$rv" | awk '/^compose_db_container\(\) \{$/,/^}$/' )"
eval "$(printf '%s\n' "$rv" | awk '/^compose_db_volume\(\) \{$/,/^}$/' )"
APP_NAME=newpanel; APP_DIR="$SANDBOX/newpanel"; mkdir -p "$APP_DIR"
it "runtime resolver: falls back to \${APP_NAME}-db without a compose file"
assert_eq "$(compose_db_container) $(compose_db_volume)" "newpanel-db newpanel-db-data"
printf '%s\n' "$COMPOSE_YML" > "$APP_DIR/docker-compose.yml"
it "runtime resolver: a panel restored as 'newpanel' keeps remnawave-db / remnawave-db-data"
assert_eq "$(compose_db_container) $(compose_db_volume)" "remnawave-db remnawave-db-data"
teardown_sandbox

it "generated backup script version is bumped so existing installs regenerate it"
assert_contains "$bk" 'BACKUP_SCRIPT_VERSION="1.7.1"'

# --- install: secrets reused from an existing .env --------------------------------

eval "$(awk '/^env_file_value\(\) \{$/{f=1} f{print} f && $0=="}"{exit}' "$SCRIPT_UNDER_TEST")"
setup_sandbox
printf 'APP_SECRET="abc\x27def"\r\nJWT_AUTH_SECRET=\x27q"x\x27\r\nWEBHOOK_SECRET_HEADER=plain\r\nODD="half\n' > "$SANDBOX/.env"
it "env value: CR removed and matching double quotes stripped, inner quote kept"
assert_eq "$(env_file_value "$SANDBOX/.env" APP_SECRET)" "abc'def"
it "env value: matching single quotes stripped, inner double quote kept"
assert_eq "$(env_file_value "$SANDBOX/.env" JWT_AUTH_SECRET)" 'q"x'
it "env value: unquoted CRLF value loses only the CR"
assert_eq "$(env_file_value "$SANDBOX/.env" WEBHOOK_SECRET_HEADER)" "plain"
it "env value: an unmatched quote is left alone"
assert_eq "$(env_file_value "$SANDBOX/.env" ODD)" '"half'
it "env value: a missing key is empty"
assert_eq "$(env_file_value "$SANDBOX/.env" NOPE)" ""
teardown_sandbox
it "install reuses secrets through env_file_value (no blanket quote stripping)"
if [ "$(grep -c 'env_file_value "$ENV_FILE" \(APP_SECRET\|JWT_AUTH_SECRET\|WEBHOOK_SECRET_HEADER\)' "$SCRIPT_UNDER_TEST")" = 3 ]; then pass; else fail "secret reuse not via env_file_value"; fi

finish_suite
