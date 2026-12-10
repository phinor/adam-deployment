# School move rehearsal

Run this with the operator on scratch machines before the first real move. Write what you saw on each Result line.

## Set-up

- [ ] Build two scratch machines, A (source) and B (destination), with `serverconfig/install_base.sh` and
  `serverconfig/install_web.sh`. Install the deploy checkout and run `deploy.sh` on both. The ADAM release must include
  `schema:refresh`.
  Look for: a `live` link and a release folder on both.
  Result:
- [ ] On A, make a scratch school with `sudo ./serverconfig/new_school.sh` on a local database. Add a few documents and
  one legacy key folder.
  Look for: the school opens; documents download.
  Result:
- [ ] Start `tmux` on A and B for every command below.
  Result:

## Database move

- [ ] On A: `sudo ./move-database.sh <domain> mysql1.adam.co.za --name scratchdb`
  Look for: SQL printed for the database and user; row counts equal; `schema:refresh` passes; the school opens on
  mysql1; the TLS or "type yes" prompt appears as expected.
  Result:
- [ ] Break a step on purpose (create the user with the wrong password), then run the same command again.
  Look for: the school stays closed; the second run resumes at the failed step.
  Result:
- [ ] Open the school in a browser and save a record.
  Look for: the write reaches mysql1, not the old local database.
  Result:

## Web move

- [ ] On B: `sudo ./move-school.sh <domain> --from <user>@A`
  Look for: one sudo password prompt on A; `/etc/sudoers.d/adam-migrate` and `/usr/local/lib/adam-migrate/` exist on A
  during the move, and the sudoers file names `rsync-sender`, not rsync; `systemctl list-timers` on A shows
  `adam-migrate-expire-<domain>`; the documents check passes while A is still open; the school closes on B before it
  closes on A; the script then waits for requests to drain before the final copy.
  Result:
- [ ] At the DNS prompt, check both servers.
  Look for: closed on both; the school never answers as open on both at once.
  Result:
- [ ] Press Enter after DNS (and the Cloudflare rule, if a custom origin is used).
  Look for: certificate issued; the cron line is installed on B; the school opens on B; the final output prints the
  rollback and clean-up lists.
  Result:
- [ ] On A after the move: `ls /etc/sudoers.d/adam-migrate /usr/local/lib/adam-migrate` and `systemctl list-timers`
  Look for: both are gone after `retire`, and so is the expiry timer.
  Result:
- [ ] On A: `sudo crontab -u www-data -l` and `a2query -s`
  Look for: the school's cron line is commented with "# moved to"; the Apache site is disabled; the configuration and
  keyring are in `configs/retired/<date>`.
  Result:
- [ ] On A and B: `ls -ld <APP_BASE_DIR>/configs/replaced <APP_BASE_DIR>/configs/retired`
  Look for: both owned by the deploy user, not root.
  Result:
- [ ] On B, run `./deploy.sh` after the move (publish a trivial release first).
  Look for: the deployment succeeds and the school is still open and linked to its configuration.
  Result:
- [ ] On A, run `./deploy.sh` after the move.
  Look for: the deployment succeeds and the school is not served again.
  Result:

- [ ] On A, as the SSH user during a move: `sudo -n /usr/local/lib/adam-migrate/rsync-sender --server --sender
  --log-file=/tmp/x -e.LsfxCIvu . /etc/` and the same with `/etc/shadow` as the only path.
  Look for: both refused, nothing written to `/tmp/x`.
  Result:
- [ ] Make Certbot fail on purpose (point one alias elsewhere). At the menu, leave that alias out.
  Look for: the certificate is issued for the other names.
  Result:

## Abort

- [ ] Make a second scratch school on A. On B start the move, and answer nothing at the DNS prompt (press Ctrl-C).
  Then run `sudo ./move-school.sh <domain> --from <user>@A --abort`.
  Look for: the school is open on A again; B has no configuration, keyring, Apache site or maintenance lock for it;
  the sudoers file and `/usr/local/lib/adam-migrate/` are gone on A.
  Result:
- [ ] Run the same move again after the abort.
  Look for: it refuses the copied folder on B with a message that says to remove it; after removing it, the move starts
  cleanly.
  Result:
- [ ] Try `--abort` after the DNS step, and `--restart` after the source closed.
  Look for: both refuse and say why.
  Result:

## Maintenance locks

- [ ] Close a school on a scratch machine (`php live/adam maintenance:enable --config=<domain>`), then run
  `./deploy.sh` with a new release available.
  Look for: the school is still closed in the new release.
  Result:

## Hang-up

- [ ] Inside tmux on B, start a move. During the first copy, kill the SSH session to B (close the terminal). Reattach
  to tmux.
  Look for: the move carries on, or stops with a message that names the state of each server.
  Result:
- [ ] Outside tmux, start a move. During the copy, kill the SSH session to B.
  Look for: the script reports the state of each server (the hang-up is treated as a failure; the report is also in
  `/var/log/adam-migrate/move-school.log`); run the same command again and it resumes. If the move stopped, `/etc/sudoers.d/adam-migrate` and `/usr/local/lib/adam-migrate/` on A are
  gone or the next run installs them again.
  Result:
- [ ] Kill the SSH session to B after the source closed.
  Look for: the school stays closed on both servers; the same command resumes.
  Result:
- [ ] After each hang-up above, on A: `ls /etc/sudoers.d/adam-migrate /usr/local/lib/adam-migrate`
  Look for: no leftover files once the move has finished, or been aborted.
  Result:

## Tests

- [ ] `for t in tests/*-test.sh; do bash "$t"; done`
  Look for: every test passes.
  Result:
