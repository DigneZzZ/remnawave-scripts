#!/usr/bin/env bash
# Restore safety: path pinning, staging + real rollback, honest exit status,
# Telegram bot import ordering. Runs the real restore functions from
# remnawave.sh against a fake /opt in a sandbox with docker/tar stubbed.
# shellcheck disable=SC2034
. "$(cd "$(dirname "$0")" && pwd)/lib/harness.sh"
SUITE_NAME="restore"

RESTORE_FUNCS='restore_abs_path|restore_path_is_inside|restore_resolve_target_dir|resolve_db_container|resolve_db_volume|restore_read_pg_creds|restore_wait_pg_ready|restore_confirm_without_safety_dump|get_db_service_name|ensure_db_volume_pg_compatibility|log_restore_operation|check_system_resources|validate_sql_integrity|validate_extracted_backup|create_safety_backup|rollback_from_safety_backup|restore_full_rollback|restore_telegram_bots|restore_from_backup|restore_full_from_archive|restore_database_only|restore_database_in_existing_installation'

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

finish_suite
