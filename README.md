# ADAM Deployment Script

This is a set of shell scripts that is intended to run via cron to keep ADAM servers updated with the latest release.

In each installation, the script looks at the most recent update and installs it. It does not attempt to install
intermediate updates if a server is missing any. Generally, this is fine and expected, but there have been cases where
one update specifically undoes something done in a previous update which might have dependency failures.

## Installation

1. If the server currently hosts ADAM, make sure that it's web dir is not `/var/www/adam`. Move it if it is: `sudo mv /var/www/adam /var/www/adam-old`
2. Get the local user's (this should not be a privileged user) public ssh key with `cat ~/.ssh/id*.pub`. If no SSH key,
generate an SSH key with `ssh-keygen`. Rerun the `cat ~/.ssh/id*.pub` command once done.
3. Add the public key to this repository's deploy keys: https://github.com/phinor/adam-deployment/settings/keys
4. Run the following command while logged in as the deployment user: `cd ~ && git clone git@github.com:phinor/adam-deployment.git deploy`
5. If ssh is blocked on the firewall, try this: `cd ~ && git clone https://github.com/phinor/adam-deployment.git deploy`
7. Run `cd ~/deploy && sudo provision/04-deploy-agent.sh` to set up the deployment agent. Most defaults are fine to
   accept. It asks for a GitHub PAT, without showing it; generate one here:
   https://github.com/settings/personal-access-tokens. It is safe to run again: it keeps `deploy.conf` and the token,
   and repairs the rest.
8. Wait for the installed `cron` script to run on */5.
9. Verify that a release folder has been created and that a `live` symbolic link exists within the deployment folder.
10. Copy the school configuration files (`config.ini`, `config.*.ini`) from the existing installation into the live
    release folder. The next deployment moves them into the shared `configs` folder (see below) and replaces them with
    links. Copy any other `*.ini` files into the live release folder as well. `secrets.ini` comes with each release
    (`fetch-secrets.sh`), so it needs no copying once a release carries it.
11. Verify site still works.

### Where things are

| Folder | Holds | When it runs |
| --- | --- | --- |
| root | `deploy.sh` (cron), `sync-configs.sh`, the school move and restore scripts | every deployment, or by hand |
| `lib/` | shared Bash functions, sourced, never run | |
| `provision/` | `01-base.sh`, `02-web.sh`, `03-wkhtmltopdf.sh`, `04-deploy-agent.sh`, `05-fleet-access.sh` (in that order, as root, on a new server), `new-school.sh` | once per server or school |
| `templates/` | the files the provisioning scripts write (Apache site, school configuration, PHP settings, sudoers rule, log rotation) | |
| `tools/` | `tune.sh`, and `reset_opcache.sh` (installed as `/usr/local/bin/reset_opcache.sh`) | by hand |

The old paths (`install.sh`, `install-wkhtmltopdf.sh`, `serverconfig/*.sh`) still work until 2027-02-18: each prints
its new path and runs it.

## Maintenance

### School configuration files

Each school's configuration (`config.<host>.ini`, and the default `config.ini`) is kept in `<APP_BASE_DIR>/configs`,
outside every release. Each release holds a link to each file, made by `sync-configs.sh` during deployment. A
rollback therefore keeps the current configuration, and a deployment never loses one.

- **Edit the file in `configs`**, not through the link in `live`. `sed -i`, `mv` and `rsync` replace a link with an
  ordinary file. ADAM reads that file at once, and the next deployment copies it into `configs` (keeping the
  replaced copy in `configs/replaced/`) and links it again. A rollback before that deployment would lose the edit.
- **Add a school** with `sudo provision/new-school.sh`. It writes the file into `configs` and links it into `live`.
  It also makes the one-time install token that ADAM's web installer asks for, and prints it. ADAM deletes the token
  once the database is installed. The script ends only when the database is installed, and then installs cron.
- **Remove a school** by deleting both `configs/config.<host>.ini` and the link `live/config.<host>.ini`. A link left
  behind makes ADAM run that school's `--all-tenants` commands against the default `config.ini`; the next deployment
  removes it.
- **Repair the links** in the live release at any time:
  `./sync-configs.sh <APP_BASE_DIR>/configs <APP_BASE_DIR>/live <APP_BASE_DIR>/live`
- The folder is created owned by the deploy user, group `FPM_GROUP` (`www-data` unless `deploy.conf` says otherwise),
  mode `2750`. The files hold database passwords.

### Prebuilt releases

ADAM's release workflow attaches a build to each release: `adam-<tag>.tar.gz`, with `vendor/` already installed, and
its checksum, `adam-<tag>.tar.gz.sha256`. A server installs the build when the release has one, and refuses it if
the checksum differs or `vendor/autoload.php` is missing. `REQUIRE_BUILD=1` in `deploy.sh` also refuses a release that
has no build: GitHub's tarball holds neither `vendor/` nor ADAM's browser scripts, which are built for the release and
not kept in git. Servers no longer need Composer or Packagist to deploy.

### New GitHub Personal Access Token

If the token expires or is invalidated, create a new one and update the value in `/home/<user>/.github_token`.

### When a deployment fails

A failed run is written to `/var/log/deployment.log`, recorded in `<APP_BASE_DIR>/deploy-status` (time, result,
release, the step that failed) and reported to BugSnag as `DeploymentFailed`, in ADAM's own project, grouped by the
step. The same failure for the same release is reported again only after a day, and the release is tried again
after 5, 10 and 20 minutes, then every hour; a new release, or `adam-deploy deploy`, tries at once.

GitHub not answering the release check (no connection, HTTP 429 or 5xx) is one line in the log, and the next check
tries again. It counts as a failed run, and is reported, only once it has lasted half an hour.

Two more conditions are reported:

- `DeploymentStaleClone`: the clone of these scripts has local changes or is behind `origin`, so the crontab's
  `git pull` fails and the scripts never update. Fix the clone (`git status`).
- `DeploymentUnknownBranch`: `DEPLOY_BRANCH` in `deploy.conf` names a branch `origin` does not have.

Set `BUGSNAG_API_KEY=` (empty) in `deploy.conf` to turn reporting off on a server. A deployment also warns, without
failing, when `/usr/local/bin/reset_opcache.sh` or the sudoers rule no longer match this clone: re-run
`sudo provision/04-deploy-agent.sh` to repair them.

### Following another branch (a canary)

`DEPLOY_BRANCH=canary` in `deploy.conf` makes the clone switch to `canary` at the next run, and the run after that
uses its scripts. Set it back to `main` to stop. It chooses which deployment scripts run, not which ADAM release is
installed.

### The `adam-deploy` command

`provision/04-deploy-agent.sh` links `bin/adam-deploy` as `/usr/local/bin/adam-deploy`. Run it as the deploy user,
except where noted:

| Command | Does |
| --- | --- |
| `adam-deploy status` | the live release, the latest on GitHub, the last run (and the step a failure stopped in), whether deployments are locked and why, the releases kept, and any stale-clone or drift warning |
| `adam-deploy inventory` | prints what the server hosts as JSON, for the ADAM console: release, deployment state, free space and schools. No passwords |
| `adam-deploy console <request>` | carries out a request of the ADAM console (below). Not for people: its details come on standard input |
| `adam-deploy lock <reason>` | pauses deployments, recording the reason, who and when in `deploy.lock` |
| `adam-deploy unlock` | resumes them, saying whose lock it was |
| `adam-deploy deploy` | runs `deploy.sh` now, in the foreground |
| `adam-deploy rollback [<release>] [--yes]` | makes the previous kept release (or the one named) live, then locks deployments, or the next run would deploy the newer release again. Code only: migrations stay applied. This is one server; delete the release on GitHub to roll back the whole fleet |
| `adam-deploy sync-configs` | repairs the school configuration links in `live` |
| `adam-deploy branch [<name>]` | shows or sets `DEPLOY_BRANCH` |
| `adam-deploy tune [report\|apply\|revert]` | `tools/tune.sh` (`apply` and `revert` as root) |
| `sudo adam-deploy school:restore <domain> <dump> [--yes]` | restores a backup into one school, with only that school closed (below) |

`adam-deploy <command> --help` shows a command's arguments.

### Access for the ADAM console

The console (adam-ping) shows which school is on which server, controls deployments and edits a few configuration
settings. It reaches each server over SSH:

```bash
sudo provision/05-fleet-access.sh --key "ssh-ed25519 AAAA..." --from <address of the console's server>
```

The script makes the account `adam-fleet`, without a password or a shell. Its key works only from that address and can
only run `/usr/local/lib/adam-fleet/gate`, which accepts these requests and nothing else. All run as the deploy user, never
as root:

| Request | Does |
| --- | --- |
| `inventory` | `adam-deploy inventory` |
| `deploy`, `lock`, `unlock`, `rollback` | the `adam-deploy` command of that name. A deployment or rollback finishes even if the connection is lost |
| `config:show` | a school's configuration file, with every password and key reported only as set or empty |
| `config:set` | changes one setting from the list in `tools/school-config.php`, which holds no database setting, path or password. The new file is checked with PHP before it is used, and the old one is kept in `configs/replaced/` |

Run the script again without options to repair it, or when `adam-deploy status` says that the gate differs: a server keeps
its old gate, and accepts only what that gate allowed, until you do. `--remove` takes the access away. The console's side is
in `docs/fleet-hosts.md` of adam-ping.

### Locking a release

`adam-deploy lock <reason>` pauses deployments on a server until `adam-deploy unlock`. It writes `deploy.lock` in
`APP_BASE_DIR`; a `deploy.lock` made with `touch` works the same way.

## Restoring a school's backup

```bash
sudo adam-deploy school:restore school.adam.co.za /var/webdata/adam/school/backup/20261216_120420_adam_school.sql
sudo adam-deploy school:restore school.adam.co.za backup.sql.gz --yes    # no question, unless the dump names another database
```

(`adam-deploy school:restore` runs `restore-school-backup.sh`, which takes the same arguments.) Only that school is
closed; every other school on the server stays open.

Run it as root on the server that holds the school's configuration, inside `tmux` or `screen`. It reads the database
settings from `configs/config.<domain>.ini` (or `config.<first label>.ini`) and checks that it can log in before it
changes anything. The script:

1. Refuses a `.zip` (ADAM's backup ZIP files are AES-256 encrypted: extract the `.sql` with `7z x` first), a
   damaged `.gz`, and a dump without `DROP TABLE` statements. ADAM's setup backups have none, so they are not a full
   restore.
2. Shows the configuration, database server, user, database, dump, live release and how many tables the dump holds,
   and asks you to type `yes`. Tables not in the dump keep their current contents: ADAM's normal and quick backups
   leave out the messaging tables, which only a messaging backup holds.
   `--yes` skips the question, but not when the dump's header names another database than the configuration does.
3. Closes the school (maintenance mode), waits for its queue worker, cron run and late requests to finish, and imports
   the dump. Tables created after the backup was taken stay, because the dump does not name them.
4. If the dump holds `queue_work`, finishes every queued job it brought back (rows that are `waiting` or
   `processing`). If it holds `messages`, pauses every unsent message it brought back (`message_sent` `No` or
   `Processing` becomes `Pause`). Both may already have run after the backup was taken, and would otherwise run a
   second time. A table the dump does not hold is left alone, because its rows are today's. The script prints how
   many messages it paused; the school can resume or abort each batch at `/admin/messaging/queue`.
5. Runs `schema:migrate` (the live release may be newer than the backup), `schema:refresh` (backups leave out
   triggers) and `schema:status`.
6. Reopens the school and runs the deep health check. A failed health check is a warning only.

If a step fails, the school stays closed. Fix the cause and run the same command again: it repeats the whole restore,
which is safe because the dump drops and recreates each of its tables.

## Moving a school

Two scripts move a school. Move the database first, then the web side. Each script stops at the first failure and says
what state the school is in. Run the same command again to resume at the failed step.

### Prerequisites

- The ADAM release on the school's server must include `schema:refresh` (ADAM branch `feature/schema-refresh`, not yet
  released). `move-database.sh` needs it.
- Every `deploy.sh` that cron runs on the source and on the destination must carry maintenance locks across releases.
  Without it, a deployment reopens a closed school. The scripts find those files in the crontabs of the deploy user and
  root. If no crontab on the source runs `deploy.sh`, give `--source-checkout <path>` with the source's deploy checkout.
- Your SSH key must reach the source server, and your account there must have sudo. `move-school.sh` runs on the
  destination as root (through sudo from your own account) and uses your key to reach the source.
- This checkout must exist on the source as well. Its `migrate-source.sh` is the source's half of the move.
- `db1` and `db2` must accept connections from the address of the server that connects. The scripts use TLS when
  the database server offers it. If it does not, the script asks you to type `yes` before it sends data unencrypted.
- Run both scripts inside `tmux` or `screen`. The copies can take a long time, and a dropped SSH session stops the move
  part-way.
- Run as root, the scripts keep their logs, step records and copies of replaced configurations in
  `/var/log/adam-migrate/`, which only root can read.

### 1. Move the database

```bash
sudo ./move-database.sh school.adam.co.za db1.example.org
sudo ./move-database.sh school.adam.co.za db2.example.org --name schoolname   # other database and user name
```

Run it as root on the server that hosts the school. The script:

1. Prints SQL to create the database and user on the target. You run that SQL by hand on the database server, then
   press Enter.
2. Closes the school (maintenance mode), waits for requests that began before the close to finish (30 seconds at
   least, 10 minutes at most), and copies the data.
3. Compares row counts for every table.
4. Points the school's configuration at the new database and runs `schema:refresh` to restore views, triggers and the
   procedure.
5. Reopens the school and checks its health.

The school stays closed if a step fails. The old local database is not touched, so you can roll back by pointing
`db_host`, `db_name`, `db_user` and `db_pass` in the configuration back at it, until the school writes new data. The
old configuration is kept in `/var/log/adam-migrate/`. The script prints the SQL that drops the old database. Run that
SQL after a few weeks.

`--restart` forgets the steps already done and starts over.

### 2. Move the web side

Run on the destination server. The school's database must already be on a MySQL server.

```bash
sudo ./move-school.sh school.adam.co.za --from deployuser@oldserver.adam.co.za
sudo ./move-school.sh school.adam.co.za --from oldserver --school schoolname    # folder name under /var/webdata/adam
sudo ./move-school.sh school.adam.co.za --from oldserver --source-checkout /home/deployer/deploy
```

First, the script runs `migrate-source.sh prepare` on the source, from the deploy checkout that the source's crontab
runs (or the one `--source-checkout` names). You type your sudo password on the source once. It installs a root-owned
copy of the helper in `/usr/local/lib/adam-migrate/` and a sudoers file, `/etc/sudoers.d/adam-migrate`. The file
allows your account to run only `inspect`, `keyring`, `close`, `reopen`, `retire` and `finish` of that helper, and
its `rsync-sender`.

- **rsync-sender** is the only rsync that runs as root on the source. It runs `rsync --server --sender` only with the
  short options rsync makes for this move's copies, and only for the school's documents folder, backup folder,
  configuration and keyring, as `prepare` found them. Any other option or path is refused. The sudoers file never
  names rsync itself, whose options could write files as root.
- **24-hour expiry.** `prepare` starts a systemd timer, `adam-migrate-expire-<domain>`, that runs `finish` after 24
  hours. `retire` and `finish` remove the helper and the sudoers file at once and cancel the timer. Without
  `systemd-run`, `prepare` warns that the rule does not expire by itself.
- If your account on the source owns the `configs` folder, it is the deploy account, and `prepare` warns: for the
  length of the move the passwordless entries belong to the deploy account. Use another account with sudo if you
  can.

Then the script:

1. Inspects the school on the source, and checks that this server can reach the database server.
2. Copies the documents and backups while the school is still open on the source.
3. Writes the school's configuration here and links it into `live`.
4. Checks that every document the database lists is present here, while the source is still open. A missing document
   stops the move before any downtime.
5. Warns about any of the school's names that does not resolve, then closes the school here and on the source. The
   school is never open on both servers. It waits until no request that began before the close is still at work in
   the database (30 seconds at least, 10 minutes at most; otherwise it stops and the school stays closed).
6. Copies the documents again, briefly, and checks the keyring, the schema and the documents.
7. Asks you to switch DNS (see below), listing every name the certificate will cover, then asks Certbot for the
   certificate. If Certbot fails, you choose: try again, leave out some aliases and try again, or carry on over HTTP
   only. The last prints the `certbot` command to run once DNS points here.
8. Installs the cron entry, retires the school on the source (configuration, keyring, Apache site and cron line move
   aside; the school stays closed there), and opens the school here.

`--abort` removes what this move created here and, if the move had begun to close the source, reopens the school
there. It works only before the DNS step. Copied data stays on the destination until you remove it. `--restart` starts over, but the script refuses it once the
move has created files here or closed the source: use `--abort` first.

At the end, the script prints how to roll back and what to clean up.

### What you do by hand

- Run the SQL the scripts print to create databases and users.
- Change DNS when the script asks. For a Cloudflare custom hostname, change the custom origin's record.
- If a name is a Cloudflare custom origin, add a temporary Configuration Rule before the certificate step: when
  `http.host eq "<that name>"`, set SSL to Full. Without it, Let's Encrypt gets error 526. Delete the rule when the
  script has finished.
- If a hang-up stops the script, read the state report it printed last (in the terminal, or in
  `/var/log/adam-migrate/`): it says whether each server is open or closed. Then run the same command again.

### Clean-up after a few weeks

When the school has run on the new server for a while, run the commands the script printed:

- On the source: remove the retired folder `configs/retired/<date>`, the Apache site files, the certificate
  (`certbot delete --cert-name <domain>`) and the old documents, backup and temp folders.
- On the database server: drop the source's database user for the old server address.
- On the new server: `php adam secrets:check --config=<domain> --forget=<source host name>`, so key rotation stops
  waiting for the source's keyring report.
- On the school's server (after `move-database.sh`): drop the old local database and user.
- In Cloudflare: delete the temporary rule.

### Tests

```bash
tests/run.sh    # as an ordinary user, not root
```

Before moving a real school, rehearse on scratch machines with `docs/school-move-rehearsal.md`.
