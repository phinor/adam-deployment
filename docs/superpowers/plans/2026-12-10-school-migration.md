# Moving a school between servers: implementation plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Two operator scripts in adam-deployment, `move-database.sh` and `move-school.sh`, that move a school's local database to mysql1/mysql3 and a school's web side to another server, plus the `deploy.sh` and ADAM changes they depend on.

**Architecture:** Shared Bash libraries in `lib/` (ini editing, state, MySQL access, closing and opening a school). `move-database.sh` runs on the school's current server. `move-school.sh` runs on the destination and drives `migrate-source.sh` on the source over SSH, copying files with rsync in a warm pass and a final pass. ADAM gains `schema:refresh`, which rebuilds views and change-logging triggers on demand.

**Tech Stack:** Bash 5, rsync, OpenSSH, mysql/mysqldump clients, jq, flock, Apache 2 + certbot; PHP 8.4 / Pest for the ADAM task.

**Spec:** `docs/superpowers/specs/2026-12-10-school-migration-design.md` (this repository). Read it before any task; this plan does not repeat its reasoning.

## Global Constraints

- Every script: `#!/bin/bash`, `set -euo pipefail`, LF line endings. The checkout uses `core.autocrlf=true`, so Task 2 adds `.gitattributes` with `*.sh text eol=lf`; until then, a file checked out with CRLF is run as `bash <(tr -d '\r' < file)`.
- No test framework: tests are `tests/<name>-test.sh` in the style of `tests/sync-configs-test.sh` (`check`, `pass`, `fail`, a temporary folder, exit 1 on any failure). Run each with `bash tests/<name>-test.sh`; expected last line `All tests passed.`
- `bash -n` every script you touch (shellcheck is not installed).
- Fixed paths, taken from `new_school.sh`: data under `/var/webdata/adam/<school>/{docrep,backup}`, temp under `/var/webdata/temp/<school>/`, Apache sites in `/etc/apache2/sites-available/<domain>.conf`. `APP_BASE_DIR` comes from `deploy.conf` beside the scripts (default `/var/www/adam`).
- ADAM is always run as www-data: `sudo -u www-data php "$APP_BASE_DIR/live/adam" <command> --config=<domain>`. Tests replace this through `ADAM_CMD` (below).
- Test seams, environment variables read by `lib/`: `ADAM_CMD` (command prefix that runs ADAM), `APP_BASE_DIR`, `MIGRATE_WAIT_SECONDS` (default `2100`, 35 minutes), `MIGRATE_POLL_SECONDS` (default `5`).
- A school's new database password goes only into its configuration file: never echoed, logged or written to a state file.
- Destination folder modes: data folders `www-data:www-data` 750; keyring `0640` group www-data; configuration files as `sync-configs.sh` leaves them.
- ADAM task: the root `CLAUDE.md` of `/home/philip/dev/adam` applies (formatting, DI, `php adam build`, commit with the `committing` skill, branch from `origin/development`).

## Review Focus

1. **A deployment on the source while the school is closed.** The school must stay closed. Pinned by Task 2's carry test and Task 4's "close takes deploy.mutex" test.
2. **A re-run after a failure part-way through.** Steps already done are skipped; the warm copy can repeat. Pinned by Task 3's state tests and Task 7's "re-run skips completed steps" test.
3. **A password containing `"`, `\`, `$` or `=`** in an existing configuration. `ini_get`/`ini_set` and the MySQL options file must round-trip it. Pinned in Tasks 3 and 5.
4. **`db_host` given as a name that resolves to the server itself** (mysql2 on school9). Counts as local. Pinned in Task 3.
5. **A configuration whose keys are written without spaces** (`settings[docrep_location]=...`). Read and rewritten like the spaced form. Pinned in Task 3.

---

### Task 1: ADAM `schema:refresh` command (repository `/home/philip/dev/adam`)

Work on a new branch `feature/schema-refresh` from `origin/development`, in a worktree per `docs/ai-worktrees.md`. This is its own pull request into `development`; it must be released before Task 6 runs on any server.

**Files:**
- Create: `classes/ADAM/Support/Database/SchemaRefreshCommand.php`
- Modify: `tests/Unit/Support/Cli/DeployContractTest.php` (dataset)
- Modify: `docs/ai-sibling-repositories.md` (adam-deployment row: add `schema:refresh`, `maintenance:enable/disable`, `secrets:generate`, `secrets:check`, `docrep:storage-status --json`, `health:check --deep` as used by the move scripts)
- Generated: `includes/methods_command.php`, `includes/command_help.php` (via `php adam build`)
- Test: `tests/classes/ADAM/Support/Database/SchemaRefreshCommandTest.php` (beside `PromotionHistoryTriggerTest.php`, which already drops and checks triggers against `adam_test`)

**Interfaces:**
- Produces: `php adam schema:refresh --config=<host>`. `public function refresh (): int` runs `SchemaVersion::runSchemaUpdateWork ()`, then `SchemaObjectsCheck::missingChangeLogging ()` and `missingViews ()`; prints `Schema objects refreshed.` and returns 0 when both are empty, otherwise prints each missing object on its own line (`Missing: the pupils_after_insert trigger`) and returns 1. The `#[Command ("schema:refresh")]` method calls `refresh ()` and exits with its result. `#[LicenceExempt]`. Applies no migration.

- [ ] **Step 1: Write the failing tests**

```php
test ('schema:refresh recreates a dropped change-logging trigger', function (): void {
    db ()->execute ("DROP TRIGGER IF EXISTS `pupils_after_insert`;");
    // In-process, never a `php adam` subprocess: a subprocess loads config.ini (adam_dev), not config.test.ini.
    ob_start ();
    $code = new SchemaRefreshCommand (new SchemaObjectsCheck (db ()))->refresh ();
    $out  = (string) ob_get_clean ();
    expect ($code)->toBe (0)
        ->and ($out)->toContain ('Schema objects refreshed.')
        ->and (new SchemaObjectsCheck (db ())->missingChangeLogging ())->toBe ([]);
});
```

Add to `DeployContractTest`'s dataset: `'schema:refresh (move-database.sh)' => ['schema:refresh', '--config=example.adam.co.za']`.

- [ ] **Step 2: Run them and see them fail**

Run: `vendor/bin/pest tests/Unit/Support/Cli/DeployContractTest.php tests/classes/ADAM/Support/Database/SchemaRefreshCommandTest.php`
Expected: FAIL (command does not exist).

- [ ] **Step 3: Implement `SchemaRefreshCommand`**

Final class, `SchemaObjectsCheck` injected through the constructor, instance command method in the pattern of `ADAM\Modules\DocumentRepository\StorageCommands`, with a `#[CommandHelp]` whose description states: runs the schema-update workers (views, change-logging procedure and triggers, seed data) without applying migrations; exit 1 when the procedure, a sentinel trigger or a sentinel view is still missing. Then `php adam build`.

- [ ] **Step 4: Run the tests, PHPStan and di:lint**

Run: the Step 2 command; `php vendor/bin/phpstan analyse -c phpstan.neon --memory-limit=4G`; `php adam di:lint`; `php adam translations:build --check`.
Expected: all pass.

- [ ] **Step 5: Commit** (one commit, `NEW:` prefix, per the `committing` skill), including the generated files and the docs change.

---

### Task 2: `deploy.sh` keeps maintenance locks across a deployment

Ships on its own: every source server needs it before a move.

**Files:**
- Create: `.gitattributes` (`*.sh text eol=lf`)
- Create: `lib/maintenance.sh`
- Modify: `deploy.sh` (step 6, after the second `sync-configs.sh` call, before `ln -sfn`)
- Test: `tests/maintenance-test.sh`

**Interfaces:**
- Produces: `carry_maintenance_locks <from-release-dir> <to-release-dir>` in `lib/maintenance.sh`: copies `.maintenance` and every `.maintenance.*` (`cp -p`) from the first folder into the second; removes from the second any `.maintenance*` that the first no longer holds; does nothing when the first is empty or missing. `migrate-source.sh inspect` detects the fix by `grep -q carry_maintenance_locks deploy.sh`.

- [ ] **Step 1: Write the failing tests** in `tests/maintenance-test.sh`: machine lock copied; `.maintenance.a.adam.co.za` copied with its contents; a stale `.maintenance.b` in the target removed when the source lacks it; empty `from` argument exits 0 and changes nothing; `deploy.sh` sources `lib/maintenance.sh` and calls `carry_maintenance_locks "$RESOLVED_LIVE_PATH" "$NEW_RELEASE_PATH"` after the second `sync-configs.sh` line and before `ln -sfn` (check line order with `grep -n`).
- [ ] **Step 2: Run** `bash tests/maintenance-test.sh`. Expected: FAIL.
- [ ] **Step 3: Implement** the function and the `deploy.sh` call (source with `"$SCRIPT_DIR/lib/maintenance.sh"`). `git add --renormalize .` after adding `.gitattributes`.
- [ ] **Step 4: Run** `bash tests/maintenance-test.sh`, `bash tests/sync-configs-test.sh`, `bash -n deploy.sh`. Expected: all pass.
- [ ] **Step 5: Commit.**

---

### Task 3: `lib/common.sh`

**Files:**
- Create: `lib/common.sh`
- Modify: `serverconfig/new_school.sh` (source `lib/common.sh`; delete its own `generate_password`, `log`, `error_exit`, colours)
- Test: `tests/common-test.sh`

**Interfaces (all Produces):**
- `log <message>`, `warn <message>`, `error_exit <message>` (exit 1), colour variables as in `new_school.sh`. `LOG_FILE` defaults to `$APP_BASE_DIR/migrations/<script>.log`.
- `generate_password` → 20 characters, as `new_school.sh` has it.
- `load_deploy_conf` → sets `APP_BASE_DIR` (unless already set) from `deploy.conf` beside the scripts; sets `CONFIGS_DIR=$APP_BASE_DIR/configs`, `LIVE_DIR=$APP_BASE_DIR/live`, `DEPLOY_MUTEX=$APP_BASE_DIR/deploy.mutex`.
- `adam <domain> <args...>` → runs `${ADAM_CMD:-sudo -u www-data php $LIVE_DIR/adam} <args...> --config=<domain>`.
- `ini_get <file> <key>` → prints the value of the first line whose key equals `<key>` after removing all whitespace from both (so `settings [ docrep_location ]` matches `settings[docrep_location]`); strips one pair of surrounding double quotes; exits 1 when absent.
- `ini_set <file> <section> <key> <value>` → replaces the matching line, or appends `<key> = <value>` after the `[<section>]` header (adding the section at the end if missing). Writes `<value>` in double quotes when it holds anything outside `[A-Za-z0-9_./:@-]`; inside quotes `"` and `\` are not allowed by PHP's ini parser, so a value containing `"` is refused (exit 1). Writes to `<file>.tmp.$$` beside the file and renames it, keeping mode, owner and group.
- `is_local_db_host <host>` → exit 0 for `localhost`, `127.*`, `::1`, an empty host, a host equal to `hostname`/`hostname -f`, or one that `getent ahosts` resolves to an address in `hostname -I` or `127.*`.
- `state_init <domain> <script>` (file `$APP_BASE_DIR/migrations/<domain>.<script>.state`, folder 0700), `step <name> <function> [args...]` (runs the function unless `<name>` is a line in the state file, then appends it), `state_reset`.

- [ ] **Step 1: Write the failing tests**, including the Review Focus cases: a password with `$`, `=`, `!`, `@`, `^` round-trips through `ini_set` then `ini_get`; a value containing `"` is refused and the file is unchanged; `settings[docrep_location]=/x/` is read by key `settings [ docrep_location ]` and rewritten in place (line count unchanged); `ini_set` keeps mode 640; `is_local_db_host` with `$(hostname)` → 0, with `mysql1.invalid` → 1; `step` runs a function once across two calls; `state_reset` lets it run again.
- [ ] **Step 2: Run** `bash tests/common-test.sh`. Expected: FAIL.
- [ ] **Step 3: Implement** `lib/common.sh` and the `new_school.sh` change.
- [ ] **Step 4: Run** `bash tests/common-test.sh`, `bash -n serverconfig/new_school.sh`. Expected: pass.
- [ ] **Step 5: Commit.**

---

### Task 4: Closing and opening a school (`lib/maintenance.sh`)

**Files:**
- Modify: `lib/maintenance.sh`
- Test: `tests/maintenance-test.sh`

**Interfaces:**
- Consumes: `adam`, `ini_get`, `log`, `error_exit` (Task 3).
- Produces:
  - `school_close <domain> <reason>`: holds `flock "$DEPLOY_MUTEX"` (blocking) while running `adam <domain> maintenance:enable "<reason>"`; then waits until `queue_worker_idle <domain>` and `cron_idle <domain>` both succeed, printing what it waits for every minute; after `MIGRATE_WAIT_SECONDS` without both, exits 1 with a message naming what is still running (the school stays closed).
  - `queue_worker_idle <domain>`: lock file is `<dir_temp>queue-worker-<db_name>.lock` (`dir_temp`, `db_name` read from `$CONFIGS_DIR/config.<domain>.ini`); idle when the file is missing or `flock -n` on it succeeds.
  - `cron_idle <domain>`: idle when `pgrep -f -- "cron.php --config=<domain>"` finds nothing.
  - `school_open <domain>`: `adam <domain> maintenance:disable`.
  - `mirrored_database <db_name>`: exit 0 when `"<db_name>"` appears in `$LIVE_DIR/database/db_mirrors.php`.

- [ ] **Step 1: Write the failing tests**: close with a fake `ADAM_CMD` that records its arguments → `maintenance:enable` called with the reason and `--config=`; close waits while a background `flock` holds the queue lock and returns once it is released (`MIGRATE_POLL_SECONDS=1`); close fails after `MIGRATE_WAIT_SECONDS=2` while a process started as `exec -a "php cron.php --config=x.test" sleep 30` runs; close blocks while another process holds `deploy.mutex` and proceeds when it is released; `mirrored_database adam_stpeters_ap` → 0 against a copy of ADAM's `db_mirrors.php` fixture, `adam_other` → 1.
- [ ] **Step 2: Run** `bash tests/maintenance-test.sh`. Expected: new cases FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** `bash tests/maintenance-test.sh`. Expected: pass.
- [ ] **Step 5: Commit.**

---

### Task 5: MySQL access without an administrator login (`lib/mysql.sh`)

**Files:**
- Create: `lib/mysql.sh`
- Test: `tests/mysql-test.sh`

**Interfaces:**
- Consumes: `log`, `warn`, `error_exit`.
- Produces:
  - `mysql_options <name> <host> <user> <password> [<database>]`: writes `[client]` options (`host`, `user`, `password` in double quotes, `database`) to `$MYSQL_TMP/<name>.cnf`, mode 0600; `$MYSQL_TMP` is a `mktemp -d` folder removed by an EXIT trap. Prints the path. Every later call uses `mysql --defaults-extra-file=<path>`.
  - `mysql_try_login <options-file>` → exit 0 on success; on failure saves the client's error text in `MYSQL_LAST_ERROR`.
  - `mysql_seen_address <error-text>` → prints `<address>` from `Access denied for user '<user>'@'<address>'`; exit 1 when absent.
  - `mysql_grant_address <options-file>` → tries a login; prints the seen address if the refusal names one, else prompts with the first address from `hostname -I` as the default.
  - `print_sql_and_wait <options-file> <sql>`: prints the SQL between rulers with "Run this on <host> as an administrator", then loops on Enter until `mysql_try_login` succeeds, printing the error each time.
  - `mysql_connection_encrypted <options-file>` → exit 0 when `SHOW SESSION STATUS LIKE 'Ssl_cipher'` has a non-empty value. All connections pass `--ssl-mode=PREFERRED` (MySQL client) — detect a MariaDB client and use `--ssl` instead.
  - `base_tables <options-file> <db>` → base table names, one per line, sorted (`information_schema.TABLES`, `TABLE_TYPE = 'BASE TABLE'`).
  - `table_counts <options-file> <db>` → `<table> <COUNT(*)>` lines, sorted.

- [ ] **Step 1: Write the failing tests** (no server needed): options file is 0600 and its password line round-trips a password containing `$`, `!`, `\` and `#`; `mysql_seen_address "ERROR 1045 (28000): Access denied for user 'adam_x'@'102.130.112.19' (using password: YES)"` → `102.130.112.19`; text without the pattern → exit 1; the temp folder is gone after the test's subshell exits.
- [ ] **Step 2: Run** `bash tests/mysql-test.sh`. Expected: FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** `bash tests/mysql-test.sh`. Expected: pass. If the development machine's MySQL accepts a login (`config.test.ini` credentials), also check `base_tables` and `table_counts` against `adam_test` by hand and note the result in the commit message.
- [ ] **Step 5: Commit.**

---

### Task 6: `move-database.sh`

**Files:**
- Create: `move-database.sh`
- Test: `tests/move-database-test.sh` (argument handling and refusals only)

**Interfaces:**
- Consumes: Tasks 3–5.
- Produces: `sudo ./move-database.sh <domain> <mysql-server> [--name <db-and-user-name>] [--restart]`.

Steps, each wrapped in `step` (Task 3), in the spec's order. Refusals, all before anything changes: not root; no `$CONFIGS_DIR/config.<domain>.ini`; `db_host` not local; `mirrored_database` true; `adam <domain> help` does not list `schema:refresh`; target holds any table; target MySQL version (`SELECT VERSION()`, compare major.minor) older than the source's. Dump command:

```
mysqldump --defaults-extra-file=<src> --single-transaction --skip-triggers --no-tablespaces --hex-blob \
          [--set-gtid-purged=OFF when the client supports it] <db> <base tables...> \
  | mysql --defaults-extra-file=<dst> --compress <db>
```

The new password is set once (`generate_password`), kept in a variable, written into a 0600 file in `$APP_BASE_DIR/migrations/` until the configuration is rewritten (so a re-run after a failure reuses it), then deleted. The configuration copy goes to `$CONFIGS_DIR/replaced/config.<domain>.ini.<timestamp>`. Unencrypted target connection: prompt, and only `yes` carries on. After opening, `health:check --deep` failing prints its output and a warning; the script still exits 0. Last, print the clean-up SQL (`DROP DATABASE`, `DROP USER` for the local database).

- [ ] **Step 1: Write the failing tests** with `APP_BASE_DIR` pointing at a temporary layout and a fake `ADAM_CMD`: unknown option → exit 2 and usage; missing configuration → exit 1 naming the file; `db_host = mysql1.invalid` → exit 1 saying the database is not local; `db_name` in a fixture `db_mirrors.php` → exit 1 naming St Peter's-style mirroring; fake `help` output without `schema:refresh` → exit 1 naming the ADAM release needed. Run as non-root with a `MOVE_ALLOW_NON_ROOT=1` test switch.
- [ ] **Step 2: Run** `bash tests/move-database-test.sh`. Expected: FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** the test and `bash -n move-database.sh`. Expected: pass.
- [ ] **Step 5: Commit.**

---

### Task 7: `migrate-source.sh`

**Files:**
- Create: `migrate-source.sh`
- Test: `tests/migrate-source-test.sh`

**Interfaces:**
- Consumes: Tasks 3–4.
- Produces: `sudo migrate-source.sh <subcommand> <domain> [args]`, output `key=value` lines, first line `protocol=1`. Subcommands and their output:
  - `inspect`: `protocol`, `config` (path), `keyring` (path or empty), `db_host`, `db_name`, `db_local` (`yes`/`no`), `store_<documents|thumbnails|staging|exports>_root` (empty when not local) and `_disk`, `document_disks` (number of distinct disks in `documents`, from `docrep:storage-status --json`), `storage_keys` (`yes` when a line of the configuration starts with `storage` before `[`), `backup_dir`, `temp_dir`, `school_folder` (`<school>` when the documents root is `/var/webdata/adam/<school>/docrep/`, else empty), `aliases` (space-separated `ServerAlias` names from `/etc/apache2/sites-available/<domain>*.conf`), `release` (`$APP_BASE_DIR/current.txt`), `locks_carried` (`yes`/`no`), `mirrored` (`yes`/`no`), `warning` (repeatable).
  - `keyring`: runs `secrets:generate` unless the keyring file exists, then `secrets:check`; prints `keyring=<path>`. Exit 1 if either fails.
  - `prepare <ssh-user>`: writes `/etc/sudoers.d/adam-migrate` (0440) granting `<ssh-user> ALL=(root) NOPASSWD: <rsync path> --server --sender *, <absolute path of migrate-source.sh> *`, checked with `visudo -cf` before it is moved into place.
  - `close`: `school_close <domain> "Moving to a new server"`. `reopen`: `school_open`.
  - `retire <destination-name>`: comments the school's www-data crontab line with `# moved to <destination-name> <date>: `; `a2dissite` each `<domain>*.conf` and reloads Apache; moves configuration and keyring to `$CONFIGS_DIR/retired/<YYYY-MM-DD>/`; runs `sync-configs.sh "$CONFIGS_DIR" "$LIVE_DIR" "$LIVE_DIR"` while holding `deploy.mutex`; removes the sudoers file.
  - `finish`: removes the sudoers file (no error when absent).

- [ ] **Step 1: Write the failing tests** against a temporary `APP_BASE_DIR` with a fake `ADAM_CMD` that prints canned `docrep:storage-status --json` (two local stores, one remote) and a fake sites folder (`MIGRATE_APACHE_DIR` seam): `inspect` output lines for every key; `school_folder` empty for a non-standard documents root; `storage_keys=yes` for a configuration with `storage[disks.offsite.driver] = s3`; `aliases` read from a fixture site with two `ServerAlias` lines; `locks_carried=no` against a `deploy.sh` without the call; unknown subcommand → exit 2. `prepare`, `retire`, `finish` are checked by hand in Task 9 (they need root).
- [ ] **Step 2: Run** `bash tests/migrate-source-test.sh`. Expected: FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** the test and `bash -n migrate-source.sh`. Expected: pass.
- [ ] **Step 5: Commit.**

---

### Task 8: `move-school.sh`

**Files:**
- Create: `move-school.sh`
- Test: `tests/move-school-test.sh` (refusals, state and parsing only)

**Interfaces:**
- Consumes: Tasks 3–5 and 7's `key=value` protocol.
- Produces: `sudo ./move-school.sh <domain> --from <ssh-destination> [--school <folder>] [--abort] [--restart]`.

How it reaches the source: `remote_tty <args>` = `sudo -u "$SUDO_USER" ssh -t <from> sudo <helper> <args>` (only for `prepare`); `remote <args>` = `sudo -u "$SUDO_USER" ssh <from> sudo -n <helper> <args>`. `<helper>` is `<deploy-dir>/migrate-source.sh`, where `<deploy-dir>` is read from the source user's crontab line containing `deploy.sh` (`cd <dir> &&`), falling back to `~/deploy`. rsync runs as root here with `-e "sudo -u $SUDO_USER ssh"` and `--rsync-path="sudo -n rsync"`, `-aH --info=progress2`; the final pass adds `--delete`. Order of steps: `prepare`, `inspect`, then the spec's steps 1–17 (the spec's step 3 becomes `keyring` here, since `prepare` already ran). Parse `inspect` output into an associative array; refuse when `protocol` ≠ 1, `db_local=yes` (name `move-database.sh`), `locks_carried=no`, `storage_keys=yes`, `document_disks` > 1, `mirrored=yes`, `release` differs from this server's `current.txt`, or the destination already has the configuration or site and the state file did not create them. Free space: `du -sb` of the source folders (via `remote`) against `df -B1 --output=avail /var/webdata`, with 10 % to spare. `--abort` is allowed until the step `dns` is in the state file: runs `remote reopen`, `remote finish`, and removes the destination's configuration link and file, keyring, Apache site and maintenance lock that the state file records; it leaves copied data in place and says where. Database access from here (spec step 2): `mysql_options` with the school's credentials, `mysql_try_login`; on refusal `mysql_grant_address` then `print_sql_and_wait` with `CREATE USER '<user>'@'<address>' IDENTIFIED BY '<password>'; GRANT ALL ON \`<db>\`.* TO '<user>'@'<address>';`. When `db_host` does not answer at all (no MySQL error number in `MYSQL_LAST_ERROR`), prompt for an address that does and record it for step 6's rewrite. Certbot follows `new_school.sh` step 7 (including the Cloudflare rule reminder when there is an alias) and loops on failure with "DNS has not reached this server yet". Cron line as `new_school.sh` writes it. The last output is the spec's step 17: rollback and clean-up commands, with the source's host, paths and date filled in.

- [ ] **Step 1: Write the failing tests**: an `inspect` fixture with `db_local=yes` → exit 1 naming `move-database.sh`; `locks_carried=no` → exit 1 naming the source's `deploy.sh`; `protocol=2` → exit 1; `release` mismatch → exit 1 naming both; `--abort` when the state file holds `dns` → exit 1 saying the move is past the DNS switch; a re-run with `prepare`, `inspect` and `warm_copy` in the state file skips them (fake `remote` and `rsync` through `MOVE_REMOTE_CMD` / `MOVE_RSYNC_CMD` seams that log calls).
- [ ] **Step 2: Run** `bash tests/move-school-test.sh`. Expected: FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** every `tests/*-test.sh` and `bash -n` on every script. Expected: all pass.
- [ ] **Step 5: Commit.**

---

### Task 9: Documentation and rehearsal

**Files:**
- Modify: `CLAUDE.md` (repository structure and common commands: the three scripts, `lib/`, tests), `README.md` (a "Moving a school" section: database first, then web; the SSH and sudo prerequisites; clean-up after a few weeks)
- Create: `docs/school-move-rehearsal.md` (the checklist below, with results filled in)

- [ ] **Step 1: Update `CLAUDE.md` and `README.md`.**
- [ ] **Step 2: Write the rehearsal checklist**: two scratch machines built with `install_base.sh` + `install_web.sh`, one scratch school made with `new_school.sh` on a local database, a few documents and one legacy key folder. Run `move-database.sh` to mysql1 into a scratch database name; then `move-school.sh` to the second machine; then `--abort` on a second run before DNS; check `prepare`/`retire`/`finish` leave no sudoers file; check that a `deploy.sh` run on the source while closed keeps the school closed. Record each result.
- [ ] **Step 3: Commit** the documentation. The rehearsal itself is run with the operator; its results are committed in the same file afterwards.
