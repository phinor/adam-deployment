# Moving a school between servers: design

Date: 2026-12-10. Status: draft for approval.

## Why

Two moves have to become routine:

1. **Off the Virtuozzo containers onto cloud machines.** The small containers kill MySQL for lack of
   memory (school1, school2, school10, school12, school13 and school14 since November), and the
   container platform itself is being left. Every school on a container has to move, one at a time,
   the same way each time.
2. **From a school's own server onto our cloud.** Self-hosted schools run this repository's scripts to
   deploy ADAM, so their layout is ours, except that some keep the document repository elsewhere. Their
   server will accept inbound SSH from the destination for the day of the move.

Most schools on the containers keep their database on the web server itself. Moving the database to
mysql1 or mysql3 first, while the school stays where it is, makes the web move small: only files and
configuration travel, and the database does not move a second time.

## Goals

- **`move-database.sh`**, run on the server that hosts a school and its database: moves that database to
  one of ADAM's MySQL servers, creating the database and a user with a random password there, and points
  the school's configuration at it.
- **`move-school.sh`**, run on the destination web server: moves a school whose database is already on one
  of ADAM's MySQL servers. It creates the Apache site, copies the configuration and the keys, closes the
  school on the source, copies the document repository, and opens the school on the destination.
- A failed run can be run again and carries on. A move can be abandoned up to the DNS switch, and the
  source then serves the school exactly as before (with a keyring, if it lacked one: see below).
- Downtime is minutes, not hours: the bulk of the files is copied while the school is still open.
- A school still on the old key folder (`{docrep_location}/crypto/`) arrives with a keyring.

## Non-goals

- Moving a database that is on the web server as part of the web move. `move-school.sh` refuses and names
  `move-database.sh`.
- Deleting anything on the source: data, the old database, the configuration, the Apache site. Both
  scripts print the clean-up commands to run once the school has run on its new home for a while.
- Changing DNS or Cloudflare. The script stops and asks the operator to do it.
- Moving a school whose documents are on a remote disk (S3): the remote disk is not copied; the script
  copies only stores on local disk and says which it skipped.
- A pack-and-unpack transfer for a source that cannot accept SSH. It can be added later beside this.

## Anti-goals

- **Two copies of a school open at once.** If both servers serve the school, documents uploaded on one are
  missing on the other, and the database receives writes from both. Every step that opens the destination
  happens only after the source is closed, and the source stays closed after the move.
- **A move that ends with the source quietly reopened.** See "The maintenance lock does not survive a
  deployment" below.
- **Credentials left behind.** A school's new database password is written only to its configuration file,
  never to the log or the state file.

## Constraints found in the code

- **A school's configuration is `config.<domain>.ini`** in `$APP_BASE_DIR/configs` (mode 2750, group
  www-data), linked into every release by `sync-configs.sh`. Editing the link in `live` with `sed -i`
  replaces the link with an ordinary file, so the scripts edit the file in `configs/`, write beside it and
  rename.
- **The keyring is `keyring.<domain>.ini` beside the configuration**, mode 0640, group www-data. Without one,
  ADAM reads keys from `{docrep_location}/crypto/sha1(name)`. `php adam secrets:generate --config=<domain>`
  creates the keyring and imports those legacy keys as version 1, so everything encrypted before still
  decrypts. It also writes a row to the school's `tenant_keyring` table; from then on, in production, a
  missing keyring file is refused. Because the database is shared by source and destination, a keyring
  generated on the destination would make the source refuse the school, so an abort or rollback could not
  reopen it. **The keyring is therefore generated on the source, while the school is still open**, and the
  destination copies the file. The source then runs on its keyring like any converted school, and an abort
  or rollback needs nothing more. (Decided by Claude after review.)
- **Legacy key files are mode 0600, owner www-data** (`LegacyKeyFolder` writes through `tempnam ()`), so
  the admin user cannot read them through the www-data group. Copying the document repository therefore
  needs root on the source.
- **The document repository's folder may be set in the configuration file or, failing that, in the
  database.** `php adam docrep:storage-status --config=<domain> --json` reports the resolved root of each of
  the four stores (documents, thumbnails, staging, exports) and whether its disk is local. That is the only
  source the scripts trust for those folders. Staging lives under the documents root
  (`externalupload/`) and is copied with it; thumbnails and exports regenerate and are not copied.
- **Other folders come from the configuration file**: `cron_backup_location` (copied: the school's backup
  history) and `dir_temp` (not copied).
- **Database users are bound to the web server's IP address**: `'adam_<school>'@'<web server IP>'`. A new
  web server needs its own grant on the MySQL server before the school can run there.
- **ADAM creates its own views, triggers and the `changelog_store` procedure** when they are missing
  (decided 2026-12-10: they are not transferred). Only base tables are copied, which also avoids the
  `DEFINER` naming the local user. But `schema:migrate` rebuilds them only after applying a migration
  (`SchemaVersion::runSchemaUpdateWork ()`), never when the schema is up to date; otherwise only the daily
  cron job and `Data`'s rescue after a failed query do. Opening a school before the triggers exist would
  leave its changes out of the change log. No command runs that rebuild today, so this work adds one to
  ADAM (below). Schools already on mysql1 show that the school's own user may create triggers there.
- **St Peter's three databases mirror each other.** `database/db_mirrors.php` makes `adam_stpeters_boys` and
  `adam_stpeters_girls` views onto tables in `adam_stpeters_ap`. Moved one at a time, the views break. Both
  scripts refuse a database whose name appears in the live release's `database/db_mirrors.php`, as a
  mirror or as a source. (The school's own MySQL user cannot see other databases' views, so
  `information_schema` cannot answer this.) St Peter's is moved by hand, as a group.
- **The per-school maintenance lock is a file in the release directory** (`.maintenance.<domain>`,
  `MaintenanceLock::lockDirectory ()` is `base_path ()`). Cron and the queue worker both stop while it is
  present; the worker finishes its current job first. **A cron run already under way does not stop**:
  `CronRunner` checks the lock only when a run starts, holds no lock file, and may run up to 15 minutes
  (30 at most). Closing a school therefore waits for both (below).
- **Command-line commands ignore the maintenance lock.** `deploy.sh` runs `schema:migrate`, `cache:clear`
  and `queue:restart` with `--all-tenants` on every deployment, so a school whose configuration stays on
  the source after a move is migrated by whatever release the source runs.
- **The maintenance lock does not survive a deployment.** `deploy.sh` builds each release from a tarball and
  carries over only `.ini` files, so the next deployment on the source, within five minutes, reopens a
  school closed for a move. This is a bug today for any restore, and this work fixes it (below).
- **Cloudflare custom hostnames** need the custom origin name as a `ServerAlias` and on the certificate
  (`new_school.sh` handles this for a new school). For a move, the alias is read from the source's Apache
  site.

## Approaches considered

- **A. The destination pulls over SSH (chosen).** The destination logs into the source with the
  operator's key, runs a helper from the source's own copy of this repository for the source's steps, and
  copies files with rsync. rsync allows a warm copy while the school is open and a short final copy while
  it is closed. It needs SSH from the destination to the source, which self-hosted schools will allow for
  the move.
- **B. The source packs an archive, the destination unpacks it.** No SSH between machines, but the school
  is closed for the whole pack, transfer and unpack, and the source needs free space equal to the
  document repository. Not built now; it can be added beside A for a source that refuses SSH.

## Design

Cloud machines run Apache, built by `install_web.sh` (decided 2026-12-10).

### Shared pieces

- `lib/common.sh`: logging, `error_exit`, colours, `generate_password` (moved out of `new_school.sh`,
  which then sources it), reading and rewriting one key of an ini file in place (write beside, rename),
  and the state file helpers.
- **The operator creates databases and users by hand** (decided 2026-12-10: the scripts have no MySQL
  administrator login). A script that needs a database or a grant prints the SQL, as `new_school.sh` does,
  waits for Enter, then checks the result by logging in with the school's own credentials, and prints the
  SQL again if that fails. The SQL uses `CREATE DATABASE` and `CREATE USER` without `IF NOT EXISTS`, so a
  name already taken on the shared server fails where the operator can see it.
- **What the MySQL server sees as our address**: before printing the SQL, the script tries the school's
  login once. MySQL's refusal names the address it saw (`Access denied for user 'x'@'<address>'`); that
  address goes into the printed grant. If the attempt does not reach the server at all, the script offers
  the first address from `hostname -I` and lets the operator change it.
- `lib/mysql.sh`: writes the school's credentials to a 0600 options file in a private temporary folder,
  removed on exit (trap); every `mysql`/`mysqldump` call uses `--defaults-extra-file`, so no password is on
  a command line or in `ps`.
- **TLS**: undecided whether mysql1 and mysql3 offer it. Every connection to them uses
  `--ssl-mode=PREFERRED`, and `move-database.sh` reports whether its connection was encrypted
  (`Ssl_cipher`). An unencrypted connection needs the operator to type `yes` to carry on. Before the first
  self-hosted school, check mysql1 and mysql3 for TLS; if they offer it, that school's configuration gets
  `db_secure` and `db_ca`.
- **"Local database"** means `db_host` is `localhost`, `127.0.0.1`, `::1`, or a name or address that
  resolves to one of the server's own addresses (`hostname -I`, `hostname -f`). mysql2, an alias of
  school9, counts as local on school9.
- **State file**: `$APP_BASE_DIR/migrations/<domain>.<script>.state`, one completed step per line. A step
  already listed is skipped on a re-run. `--restart` clears it.

### `move-database.sh <domain> <mysql-server>` (run on the source, as root)

1. **Check.** The configuration `configs/config.<domain>.ini` exists and its database is local. The
   database and user names on the target are the current ones unless `--name` is given.
2. **Create**: generate a new random password and print the SQL for the operator to run on
   `<mysql-server>`: the database (`utf8mb4`, `utf8mb4_unicode_ci`) and the user
   `'<user>'@'<our address>'`, granted `ALL` on that database only. Then log in as that user, and refuse
   if the database holds any table or the target's MySQL version is older than the source's.
3. **Close the school**: `sudo -u www-data php live/adam maintenance:enable --config=<domain>`, then wait
   until the school's queue worker lock is free (at most 10 minutes; refuse to carry on otherwise).
4. **Copy**: `mysqldump --single-transaction --skip-triggers --hex-blob` of the base tables only (listed
   from `information_schema.TABLES` where `TABLE_TYPE = 'BASE TABLE'`; no views, routines or events), piped
   into `mysql` on the target over a compressed connection. No dump is written to disk.
5. **Verify**: the same base tables exist on both sides, with the same exact row counts (`COUNT(*)` per
   table).
6. **Point the configuration at the new database**: keep a copy in `configs/replaced/`, then rewrite
   `db_host`, `db_name`, `db_user` and `db_pass` in `configs/config.<domain>.ini`. Run
   `php adam schema:status --config=<domain>` as www-data and require "Schema is up to date".
   Then `php adam schema:refresh --config=<domain>` creates the views, triggers and procedure; it exits
   non-zero if any is still missing, and the school stays closed.
7. **Open the school**: `maintenance:disable --config=<domain>`, then `health:check --deep
   --config=<domain>`. Its deep checks run only for an open school, so it runs after opening; a failure is
   reported to the operator, who decides whether to close the school again.
8. **Print** the commands to drop the local database and user once the school has run on the new server
   for a while. The local database is left as it is, so pointing the configuration back is a rollback until
   the school writes anything new.

### `migrate-source.sh` (the source's half; run on the source by `move-school.sh` over SSH)

A helper in this repository, so the destination never guesses the source's layout or ADAM version. Every
subcommand takes the domain and prints `key=value` lines that `move-school.sh` reads, plus a
`protocol=1` line both sides check.

- `inspect`: configuration path; keyring path if any; each store's root and whether it is local (from
  `docrep:storage-status --json`); `cron_backup_location`; whether the database is local; the `ServerAlias`
  names of the school's Apache sites; the ADAM release (`current.txt`); whether this repository's
  `deploy.sh` carries maintenance locks (below); free-form warnings.
- `keyring`: if the school has no keyring, `secrets:generate --config=<domain>` as www-data, then
  `secrets:check --config=<domain>`; prints the keyring path. Runs while the school is open.
- `prepare`: installs `/etc/sudoers.d/adam-migrate`, letting the SSH user run `rsync --server --sender`
  and this helper as root without a password, so rsync can read root-only files. Run once, interactively,
  with the operator's sudo password.
- `close`: `maintenance:enable --config=<domain>`, then waits until the school's queue worker lock is free
  and no `cron.php` process for `--config=<domain>` is running (found with `pgrep -f`). It shows what it
  is waiting for. It waits at most 35 minutes, past cron's 30-minute hard limit, then refuses to carry on.
  `move-database.sh` closes the school the same way.
- `reopen`: `maintenance:disable --config=<domain>` (the rollback before the DNS switch).
- `retire`: comments out the school's line in www-data's crontab with a marker naming the date and the
  destination; disables the school's Apache sites; moves `config.<domain>.ini` and `keyring.<domain>.ini`
  into `configs/retired/<date>/` and runs `sync-configs.sh` on `live`, so the link goes and no later
  deployment on the source touches the school's database. The maintenance lock stays. Removes the sudoers
  file. (Decided by Claude after review.)
- `finish`: removes the sudoers file. Also run by `move-school.sh` on any exit after `prepare`.

### `move-school.sh <domain> --from <ssh-destination>` (run on the destination, as root)

`<ssh-destination>` is anything `ssh` accepts (`adamadmin@school13.adam.co.za`, or a `~/.ssh/config`
alias, which is how per-host ports are handled). SSH runs as the operator (`$SUDO_USER`), with their key.

1. **Inspect** the source (`migrate-source.sh inspect`). Refuse when: the database is local (name
   `move-database.sh`); the source's `deploy.sh` does not carry maintenance locks; the protocol differs;
   the destination already has a configuration or Apache site for the domain and no state file says this
   move created them; the destination's ADAM release differs from the source's (both should be on the
   latest; a different release could migrate the shared database early); the configuration declares any
   `storage[...]` key, or `docrep:storage-status` records documents on more than one disk (such a school
   is moved by hand). Check free space on the destination against the size of the folders to copy.
2. **Database access from here.** Try the school's own login from the destination. If `db_host` does not
   answer from here at all (a private address, say), ask for the address that does and rewrite `db_host`
   in step 6. If it answers but refuses the login, print the SQL that creates `'<user>'@'<our address>'`
   with the same password and the same grant, and wait as above. The source's grant stays, for a
   rollback.
3. **Prepare the source**: `migrate-source.sh keyring`, then `migrate-source.sh prepare` (interactive).
4. **Folders** on the destination, in the standard layout: `/var/webdata/adam/<school>/{docrep,backup}`
   and `/var/webdata/temp/<school>`, owned by www-data, mode 750. `<school>` is the source's folder name
   when it follows the standard layout, otherwise asked for.
5. **Warm copy** while the school is open: `rsync -aH` of the documents root and the backup folder into the
   new folders. Owners are mapped by name, not number, so a different www-data uid is harmless.
   Thumbnails and exports are not copied. Can be repeated; each run sends only changes.
6. **Configuration**: copy the source's configuration and keyring into `configs/`, keyring at 0640 group
   www-data. Rewrite `installdir`, `dir_temp`, `cron_backup_location` and `docrep_location` to the
   destination's folders. `docrep_location` is always written to the file, even when the source took it
   from the database: the file wins over the database, so the database value need not change and the
   source keeps its own. Link into `live` with `sync-configs.sh` while holding `deploy.mutex`.
7. **Close the destination copy** before anything can reach it: `maintenance:enable --config=<domain>` on
   the destination.
8. **Apache site** as `new_school.sh` writes it, with the source's `ServerAlias` names. HTTP only for now.
9. **Close the source** (`migrate-source.sh close`). From here the school is down.
10. **Final copy**: rsync again with `--delete`, so files deleted since the warm copy go too.
11. **Keyring**: copy the source's keyring again (it is unchanged unless a release added a key), then
    `secrets:check --config=<domain>` on the destination.
12. **Checks** (all while closed): `schema:status` reports up to date; `docrep:storage-status --verify --json` finds every
    document; the document count matches the source's.
13. **DNS**: stop and ask the operator to point the school's DNS (and the custom origin, if any) at this
    server. For a custom origin, remind them of the temporary Cloudflare rule `new_school.sh` describes.
    Up to here, `--abort` reopens the source and removes what this run created on the destination.
14. **Certificate**: `certbot --apache --cert-name <domain>` with every name. If it fails, DNS has not
    moved yet: ask again. The school is closed on both servers throughout, so the minutes before the
    certificate exists cost nothing.
15. **Cron** on the destination (www-data crontab, as `new_school.sh` writes it); `migrate-source.sh
    retire` on the source.
16. **Open** the school on the destination (`maintenance:disable --config=<domain>`), run
    `health:check --deep --config=<domain>` and report its result, and run `migrate-source.sh finish`.
17. **Print** the rollback (point DNS back; move the configuration and keyring back out of
    `configs/retired/` and run `sync-configs.sh`; enable the Apache sites; rsync the documents back;
    reopen the source) and the clean-up commands for the source: delete `configs/retired/<date>/`, the
    Apache sites and certificate, the data folders, and the source's database grant.

### The maintenance lock does not survive a deployment (fix to `deploy.sh`)

`deploy.sh` copies `.maintenance` and every `.maintenance.*` from the live release into the new release
immediately before the swap, after the configuration links are refreshed. `deploy.sh` holds
`deploy.mutex` for its whole run, so closing a school takes that lock while it writes the maintenance
file: a deployment already running finishes first, and every later one carries the lock. A deployment during a move, or during a restore, then keeps the
school closed. `migrate-source.sh inspect` reports whether the source's `deploy.sh` has this, and
`move-school.sh` refuses a source without it. Self-hosted schools receive it through their usual
`git pull`.

### Self-hosted schools

The same two scripts. The school first runs `move-database.sh` on its own server; mysql1 or mysql3 must
accept a connection from the school's public address (firewall). Run `move-school.sh` the same day, so the
school does not run across the internet against mysql1 for longer than needed. See TLS above. Then `move-school.sh` runs on the cloud machine with `--from` naming the
school's server, which allows SSH from the cloud machine for the day. Their document folder is wherever
their ADAM resolves it.

### New ADAM command: `schema:refresh`

A command in ADAM that calls `SchemaVersion::runSchemaUpdateWork ()` for the tenant: the views, the
change-logging procedure and triggers, the seed data and the other schema-update workers, without applying
migrations. It exits non-zero when `SchemaObjectsCheck` still finds the procedure, a sentinel trigger or a
sentinel view missing afterwards, because `ChangeLogging::checkTableLogging ()` logs its failures rather
than throwing. It is a contract adam-deployment depends on, so it goes into
`docs/ai-sibling-repositories.md` and `DeployContractTest`, and the ADAM release carrying it must be live
on a server before `move-database.sh` runs there. The script checks that the command exists (`php adam
help`) and refuses otherwise.

### Tests

Following `tests/sync-configs-test.sh`: shell tests for the pure parts (ini rewrite, local-database
detection, base-table listing, state file, `inspect` output parsing). The end-to-end path is rehearsed on two
scratch machines before the first real school.

## Left to the builder

- Script and helper names, option names, exact messages.
- How the scripts wait for the queue worker lock (file name from `QueueWorker`).
- Whether `new_school.sh` is refactored onto `lib/common.sh` in the same branch or a following one.
- Updating `CLAUDE.md` and `README.md` with the new commands.
