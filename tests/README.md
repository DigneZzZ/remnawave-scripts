# tests

Plain-shell test suites (no bats required — `bash tests/run-tests.sh` is enough).

GitHub Actions runs Bash syntax checks, ShellCheck at error severity, and this
suite on Ubuntu 22.04 and 24.04 for pull requests and pushes to `main`.

```bash
bash tests/run-tests.sh            # everything
bash tests/test-caddy-safety.sh    # one suite
```

## How they load the code under test

Production code is read straight out of `remnawave.sh`; nothing is copied. The
script marks the regions the tests need:

```bash
# ===== TESTABLE-BLOCK: <name> =====
...
# ===== END TESTABLE-BLOCK: <name> =====
```

`load_blocks <name>...` in `lib/harness.sh` extracts and sources them. Marker
matching (rather than brace matching) is deliberate: the Caddyfile templates are
heredocs full of lines that are a bare `}` in column 0.

Blocks: `managed-files`, `caddyfile-template`, `caddy-safety`, `caddyfile-migration`,
`cli-help-dispatch`.

## Suites

| Suite | Covers |
|---|---|
| `test-managed-files.sh` | ownership marker, sha256 sidecar, backup rotation, the guarded-write decision table |
| `test-caddy-safety.sh` | domain collection, catch-all opt-in, validate-before-reload, health check, automatic rollback (also after an interactive "y" replace), the installer's one-off-container validation, restart-loop detection and snapshot restore, and the 11.09 incident replayed through `migrate_caddyfile` |
| `test-cli-help.sh` | `<command> --help` prints help and never runs the command (runs the real script with `docker`/`curl` stubbed), `-n` still reaches `up`/`restart`, `caddy <sub> --help` shows the Caddy help, `--name` needs a letter, and an inactive UFW is not reported as blocking 80/443 |
| `test-no-unguarded-writes.sh` | structural scan: every write to a managed config path must be gated |
| `test-remnanode-version.sh` | old package-based and new bundled node versions, menu/status output with built-in or external Xray, and missing metadata |
| `test-remnanode-safety.sh` | RemnaNode and the standalone Xray updater: bounded, non-fatal IP lookup; checksum-verified, test-run Xray swap with `xray.bak` rollback; set -e-safe volume counting; pull retry status; running-only status; per-command `--help`/`-n`; `.env` permissions; node-service-only compose edits |
| `test-wtm.sh` | `wtm.sh`: temporary DNS restored on early failure / signal / success (incl. IPv6-only resolvers and the wtm-owned backup), `Table = off` + rp_filter in the wg-quick profile, service restart on reinstall, Tor DNSPort checked over UDP with exact address match, `Account type` parsing, `install-all` independence, confirmed removal that keeps `/var/lib/tor`, `degraded` WARP state, license-key escaping and rollback |
| `test-selfsteal-server-choice.sh` | the installer's Caddy/Nginx question: Enter/1/2, retry on bad input, and no prompt with `--caddy`/`--nginx`, `--force`, no TTY or an existing install |
| `test-selfsteal-acme.sh` | selfsteal Nginx certificates (#59): webroot / standalone / TLS-ALPN selection, `--standalone` never with `--alpn`, no port walk on account/rate-limit/DNS errors, one fallback port on a bind error, the tagged 443 redirect (creation failure aborts, removed on failure and SIGTERM, leftovers swept, IPv6 twin), stale-AAAA stop, `RENEW_SKIP` install, classified error with the real acme.sh line, the cron wrapper (per-domain redirects, cleanup on failure, rc 2 = success, flock, umask), crontab edits that keep unrelated lines, `Le_Webroot` migration with reload hook, the installed key/certificate pair surviving failed issuances, stale RSA directories and a failing `--install-cert`, removal of the untagged 443 redirects of <= 2.12.0, firewall ACCEPT detection. `ACME_SH_REAL=/path/to/acme.sh` runs `--install-cert` through the real acme.sh, offline. Stubs `acme.sh`, `iptables`, `ss`, `dig`, `ip`, `docker`, `curl`, `crontab`, `flock` |
| `test-netbird.sh` | `netbird.sh`: install detection after removal (bash hash), in-place `update` that never removes NetBird, `init` not forcing a reinstall, errexit inside menu/init/ansible wrappers, UFW `Status: inactive`, menu exit on EOF without `TERM`, `--setup-key-file`, quiet-mode logging, `init <cmd>` rejection |
| `test-restore.sh` | restore safety: relative `--file` (also run from inside the install dir), `--name`/`--path` validation, failure propagates (no "Restore Completed!", non-zero exit), staging extraction leaves the install intact on tar/structure/volume-backup errors, real rollback (old dir back + full safety-dump re-import + services restarted), no DROP without a safety dump, compose `container_name` under another name, version-check abort, Telegram bot DB started before import (no `down -v`/`rm -f`), panel services stopped before DROP SCHEMA in database-only restores (and started again after rollback), `restore.sh` cleanup of the extracted `db_backup.sql`, `remnawave-backup.sh` never copying a stale dump over the fresh one, compose-resolved DB names in the generated backup / `restore-volume.sh`, `.env` secret parsing (CR, matching quotes) |

The RemnaNode suite loads functions directly from `remnanode.sh`. It runs the real
version parser in Node.js with fixture files and replaces only the Docker boundary;
it does not start or modify containers. This suite needs Node.js on the test host
and reports a skip when it is unavailable.

The NetBird suite evals every function from `netbird.sh` and runs each case with a
hermetic `PATH` (stubs for `netbird`, `apt-get`, `dpkg-query`, `curl`, `ufw`, ... plus
basic coreutils only), so a real NetBird or package manager on the test host is
never touched.

`docker` and `curl` are stubbed through a `PATH` shim per sandbox, driven by
`STUB_CADDY_RUNNING`, `STUB_VALIDATE_EXIT` (exec and one-off `run`),
`STUB_RELOAD_EXIT`, `STUB_DEAD_DOMAINS`, `STUB_DEAD_AFTER_RELOAD` and
`STUB_INSPECT_SEQ` (successive `docker inspect` answers, `|`-separated).

## Seeing a suite fail

`test-no-unguarded-writes.sh` takes an optional path, so it can be pointed at the
revision that caused the outage:

```bash
git show <pre-fix-rev>:remnawave.sh > /tmp/old.sh
bash tests/test-no-unguarded-writes.sh /tmp/old.sh   # reports all 15 unguarded writes
```
