# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project Overview

ADAM Deployment System — a set of Bash scripts that automate deployment of the ADAM school management application. A cron job runs `deploy.sh` every 5 minutes, pulling the latest GitHub release and performing atomic symlink-based deployments.

## Repository Structure

- **`deploy.sh`** — Main deployment orchestrator (cron-driven). Loads `lib/`, then `main "$@"` as its last line (git pull may replace the file under a running process). The steps are in `lib/release.sh`: fetch latest GitHub release, download the release's build (`adam-<tag>.tar.gz`, checked against its `.sha256`, `vendor/` and the browser scripts included; `REQUIRE_BUILD=1` in `deploy.sh` refuses a release without a build, and 0 would install GitHub's tarball with `composer install`, which has no browser scripts), atomic symlink swap, OPcache reset, prune. Before the lock check it warns about (and reports) a stale clone and follows `DEPLOY_BRANCH`. Each run checks GitHub up to five times, a minute apart (`run_checks`), holding `deploy.mutex` only during a check, and stops once it has deployed or failed. The check sends the cached ETag (`$APP_BASE_DIR/release-cache/`); a 304 reuses the cached answer and still goes through the tag check, which is what retries a failed release. A check with nothing to do writes nothing to the log, only `last_check` in `$APP_BASE_DIR/deploy-status`. A failed release is retried after 5, 10, 20, then every 60 minutes (`DEPLOY_NOW=1`, set by `adam-deploy deploy`, skips that). GitHub not answering the check (000, 429, 5xx) is a failure only after `GITHUB_GRACE_SECONDS` (30 minutes, counted from `github_down_since` in `deploy-status`) or under `DEPLOY_NOW=1`; until then it is one log line. A failure is reported to BugSnag once a day per step and release. Exit codes: 0 deployed/current/backing off/GitHub briefly down/manually locked, 99 another run holds `deploy.mutex`, otherwise the failing step's.
- **`provision/04-deploy-agent.sh`** (was `install.sh`) — Sets up the deployment agent: `deploy.conf`, the token (asked without echo), jq, cachetool (pinned version and SHA-256), `/usr/local/bin/reset_opcache.sh`, the sudoers rule, the log and its rotation, the cron line. Idempotent: re-running it is the repair for drift. It never chowns under `APP_BASE_DIR` (configs/ has the web server's group).
- **`bin/adam-deploy`** — The operator's command: `status`, `inventory`, `console`, `lock`, `unlock`, `deploy`, `rollback`, `sync-configs`, `branch`, `tune`, `school:restore`. Commands are `noun:verb` when they act on something; each has a line in `COMMANDS` (help) and a `cmd_<name>` function (`:` and `-` become `_`). It refuses root except where the command needs it (`school:restore`, `tune apply`). Tested in `tests/deploy-test.sh`.
- **`lib/inventory.sh`**, **`tools/fleet-gate.sh`**, **`provision/05-fleet-access.sh`** — The ADAM console's access. `adam-deploy inventory` prints JSON without secrets; adam-ping reads it (`app/Hosts/Inventory.php`), so only add keys, and raise `protocol` for anything else, after adam-ping accepts it. The gate is the forced command of the account `adam-fleet`: it compares the request with a fixed list and never evaluates it. Root owns the gate, the key file and the sudoers rule, so a change to the gate needs `05-fleet-access.sh` run again on each server (`check_drift` says so). The inventory's `requests` comes from the installed gate, so the console offers only what it accepts.
- **`lib/console.sh`**, **`tools/school-config.php`** — The console's other requests (`adam-deploy console <request>`): `deploy`, `lock`, `unlock`, `rollback`, `config:show`, `config:set`. Details arrive as `name=value` lines on standard input, never as arguments, so the gate and the sudoers rule list exact words (`tests/inventory-test.sh` compares the two lists). `school-config.php` holds the list of settings the console may change and the list whose values it may see; anything else is only "set" or "empty". Never add a password, path, database setting or protection switch to the first. Tested in `tests/console-test.sh`.
- **`deploy.conf`** / **`deploy.dist.conf`** — Runtime config (gitignored) and its template. Key vars: `GITHUB_REPO`, `TOKEN_PATH`, `APP_BASE_DIR`, `KEEP_RELEASES`, `FPM_USER`. Optional, each defaulting to the value the scripts used before it existed: `WEB_DATA_DIR`, `FPM_GROUP`, `DEPLOY_LOG_FILE`, `DEPLOY_BRANCH`, `BUGSNAG_API_KEY` (see `lib/config.sh`). A script reads a path or user name from here, never writes it in again.
- **`sync-configs.sh`** — Keeps school configuration files (`config.ini`, `config.<host>.ini`) in `$APP_BASE_DIR/configs` and links them into a release. Collects ordinary files from the live release first (they are newer than the shared copy), and removes links whose file has gone. Safe to re-run; also the repair command for `live`.
- **`fetch-secrets.sh`** — Called by `deploy.sh` with the release JSON on stdin: downloads the release's `secrets.ini` asset (Google, Entra and Slack secrets shared by every school) into the new release, validates it, and replaces the copy carried from the live release. A failed download or a bad file aborts the deploy. A release with no asset keeps the carried file; with `REQUIRE_SECRETS=1` (set in `deploy.sh`) and nothing carried, the deploy aborts. Never prints a value. Plan: `docs/superpowers/plans/2026-11-07-shared-secrets-rotation.md` in phinor/adam.
- **`tools/reset_opcache.sh`** — Finds the PHP-FPM socket and clears OPcache via cachetool. The provisioning script installs it as `/usr/local/bin/reset_opcache.sh`, which `deploy.sh` runs through sudo and compares with this copy.
- **`provision/03-wkhtmltopdf.sh`** — wkhtmltopdf installer with checksum validation.
- **Compatibility stubs** — `install.sh`, `install-wkhtmltopdf.sh` and `serverconfig/*.sh` print the new path and `exec` it. Remove them all in one commit after 2027-02-18.
- **`move-database.sh`** — Moves one school's local MySQL database to db1/db2 (run as root on the school's server). Closes the school, copies, verifies row counts, repoints the configuration, runs `schema:refresh`. Resumable by step.
- **`restore-school-backup.sh`** — Restores an ADAM backup (`.sql` or `.sql.gz`) into a school's database (run as root on the school's server). Closes the school, imports, finishes queued jobs and pauses unsent messages the dump brought back (only when it holds `queue_work` / `messages`), runs `schema:migrate`, `schema:refresh` and `schema:status`, reopens. Not resumable by step: a re-run repeats the whole restore. See "Restoring a school's backup" in README.md.
- **`move-school.sh`** / **`migrate-source.sh`** — Move a school to another web server. `move-school.sh` runs on the destination; it calls `migrate-source.sh` (the source's half) over SSH with sudo. Resumable by step; `--abort` works until the DNS step. See "Moving a school" in README.md.
- **`rsync-sender.sh`** — Installed on the source by `migrate-source.sh prepare` as `rsync-sender`: the only rsync the move may run as root there. It allows only sender options and the school's own folders.
- **`lib/`** — Shared Bash functions: `release.sh` (deploy.sh's steps; `run_step` names the step for a failure report; `run_checks`/`run_check`: errexit is turned off around the call, never `||`, under which Bash ignores errexit in every step), `configs.sh` (`sync_configs`) and `secrets.sh` (`carry_release_ini`, `fetch_release_secrets`): their bodies are subshells with errexit, so call them as plain commands, never in `if`/`||`; `sync-configs.sh` and `fetch-secrets.sh` are thin wrappers. `report.sh` (BugSnag), `status.sh` (`deploy-status`), `clone.sh` (stale clone, `DEPLOY_BRANCH`, drift of root-owned files), `config.sh` (`load_config`, deploy.sh's loader, which evaluates only `NAME=value` lines; `config_value`, which reads one value without evaluating it, for scripts run as root), `common.sh` (logging, `deploy.conf` loading, ini helpers, `with_deploy_lock`, `install_into_configs`), `maintenance.sh` (close/open a school, carry locks across releases, find the `deploy.sh` cron runs), `mysql.sh` (connections, TLS, grants, waiting for requests to drain).
- **Root and the deploy user's folders** — The move scripts run as root, but `APP_BASE_DIR` and `configs/` belong to the deploy user. Root never writes, chowns or chmods there except through `install_into_configs` (or as the deploy user, with `sudo -u`); `deploy.mutex` is opened read-only and must exist; logs and state go to the root-owned `/var/log/adam-migrate/`.
- **`tests/*-test.sh`** — Plain Bash tests for the scripts and `lib/`. `deploy-test.sh` runs the real `deploy.sh` with curl, composer, php and sudo faked on PATH; `branch-test.sh` uses a local bare repository as origin.
- **`docs/school-move-rehearsal.md`** — Checklist for rehearsing a school move on scratch machines.
- **`provision/`** — Run once, as root, in order on a new server:
  - `01-base.sh` — OS hardening (users, SSH, UFW firewall, fail2ban)
  - `02-web.sh` — LAMP stack (Apache, PHP 8.4-FPM, MySQL, Composer)
  - `03-wkhtmltopdf.sh`, `04-deploy-agent.sh`, `05-fleet-access.sh` — see above
  - `new-school.sh` — Per-school ADAM instance (directories, vhost, database, SSL). Writes the configuration into `configs/` and links it into `live`, holding `deploy.mutex` while it does
- **`templates/`** — Files the provisioning scripts write, filled by `render_template` (`lib/common.sh`): `{{NAME}}` placeholders, values taken literally, a missing value is an error. `tests/common-test.sh` pins each template's placeholders.
- **`tools/tune.sh`** — Auto-tunes MySQL/PHP-FPM based on detected RAM/CPU. Modes: `report`, `apply`, `revert`.

## Deployment Architecture

```
Cron (*/5) → git pull → deploy.sh
  1. Load deploy.conf; check the clone (stale? DEPLOY_BRANCH?)
  2. Up to five checks, a minute apart, each:
  3. Check locks (deploy.lock = manual pause, deploy.mutex = flock race guard)
  4. Fetch latest release from GitHub API with If-None-Match (304 → cached answer)
  5. Compare the release's tag with current.txt → skip quietly if unchanged, or if a failed release is backing off
  5. Download the build adam-{tag}.tar.gz and check its .sha256 (a release with no build is refused)
     → extract to releases/tmp-{tag}-{ts}/
  6. Copy non-configuration .ini files (secrets.ini) from previous release, fetch the release's secrets.ini asset
     (fetch-secrets.sh), apply override/ files,
     link school configurations from configs/ (sync-configs.sh), run migrations
  7. Atomic move to releases/{tag}/, refresh configuration links, symlink live → releases/{tag}/
  8. Reset OPcache, update current.txt
  9. Prune old releases beyond KEEP_RELEASES (renamed to releases/tmp-pruned-* first; what cannot be deleted is a warning)
```

Runtime directory layout at `$APP_BASE_DIR`:
```
live/          → symlink to current release
releases/     → versioned release directories (by release tag)
override/      → site-specific file overrides copied into each release
configs/       → school configuration files, linked into each release (never inside releases/: pruning would delete it)
current.txt    → active release tag
deploy.mutex   → flock file
deploy.lock    → touch to pause deployments
```

## Common Commands

```bash
# The operator's command (linked as /usr/local/bin/adam-deploy by provision/04-deploy-agent.sh)
adam-deploy help
adam-deploy status
adam-deploy inventory               # JSON for the console
adam-deploy lock <reason> / adam-deploy unlock
adam-deploy deploy                  # deploy.sh now, in the foreground
adam-deploy rollback [<release>]    # then locks deployments
adam-deploy sync-configs            # repair the links in live
adam-deploy branch [<name>]         # DEPLOY_BRANCH
sudo adam-deploy school:restore <domain> <dump.sql|dump.sql.gz> [--yes]

# Server setup (run as root, in order)
sudo provision/01-base.sh
sudo provision/02-web.sh
sudo provision/03-wkhtmltopdf.sh
sudo provision/04-deploy-agent.sh    # also the repair for drift
sudo provision/05-fleet-access.sh --key "<public key>" --from <console's address>

# Add a new school instance
sudo provision/new-school.sh

# Performance tuning
tools/tune.sh report        # dry-run
sudo tools/tune.sh apply    # apply with backups
sudo tools/tune.sh revert   # restore from backups

# Restore a school's backup (see README.md, "Restoring a school's backup")
sudo ./restore-school-backup.sh <domain> <dump.sql|dump.sql.gz> [--yes]

# Move a school (see README.md, "Moving a school")
sudo ./move-database.sh <domain> <mysql-server>
sudo ./move-school.sh <domain> --from <user@source>

# Run all tests (as an ordinary user, not root)
tests/run.sh

# Lint, as CI does
git ls-files -z '*.sh' 'bin/*' | xargs -0 shellcheck -x   # ShellCheck 0.12 (pip install shellcheck-py), as CI

```

## Key Technical Details

- All scripts are Bash. No build system. Tests are plain Bash scripts in `tests/`, run by `tests/run.sh`.
- CI (`.github/workflows/ci.yml`) runs `bash -n`, ShellCheck (`.shellcheckrc`, and `tests/.shellcheckrc` for the tests) and
  `tests/run.sh` on every push and pull request. A change reaches `main` only through a pull request that CI has passed.
- Deployment uses `flock` for atomic locking (exit code 99 = already running).
- GitHub API authentication via PAT stored at `$TOKEN_PATH` (file permissions 600).
- PHP-FPM socket path is discovered dynamically, not hardcoded.
- `tune.sh` reads ADAM application config files to detect local vs remote database and adjusts MySQL buffer pool allocation accordingly.
- Timezone default is `Africa/Johannesburg`.
- A release's tag is a CalVer number `YY.MM.n` (from ADAM's `create-release.yml`), or a short commit hash for older
  releases. The scripts treat it as an opaque name: compared for equality with `current.txt`, used as the folder
  name and in `adam-<tag>.tar.gz`. Never parse or order releases by it; order is by folder time (`ls -t`).

## Contract with ADAM core

These scripts depend on parts of the ADAM release they install. ADAM core (`phinor/adam`) pins the commands in
`tests/Unit/Support/Cli/DeployContractTest.php` and lists the whole contract in `docs/ai-sibling-repositories.md`.

- Commands: `php adam schema:migrate --all-tenants`, `cache:clear --all-tenants` and `queue:restart --all-tenants` in
  `deploy.sh`; `php adam schema:status --config=<host>` in `provision/new-school.sh`. The move and restore scripts
  also run `schema:refresh`, `maintenance:enable`/`maintenance:disable`, `secrets:generate`, `secrets:check`,
  `docrep:storage-status --json` and `health:check --deep`, each with `--config=<host>`; the test pins only some of
  these.
- Files: `adam` at the release root; `includes/current.txt`, which `deploy.sh` writes and ADAM reads as its release;
  the `.ini` files at the release root (`config.ini`, `config.<host>.ini`, `secrets.ini`); the install token that
  `new-school.sh` writes to the file `install_token_file` names in the school's configuration, as `FPM_USER` (ADAM
  reads it and deletes it once the database is installed; its web installer refuses to run without it).

`deploy.sh` carries on when one of those commands fails, so a mismatch breaks the fleet without stopping a deployment.
A push to `main` reaches every server within five minutes, and it must work with the release that is live and the one
it installs. To follow a renamed command, accept both names here first; ADAM renames it afterwards.
