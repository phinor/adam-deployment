#!/bin/bash
# Tests for the console's access to a server: adam-deploy inventory, tools/fleet-gate.sh and the checks
# provision/05-fleet-access.sh makes on its arguments. Works in a temporary folder only.
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
FAILS=0

pass () { echo "ok:   $1"; }
fail () { echo "FAIL: $1"; FAILS=$((FAILS + 1)); }
check ()
{
    local description="$1"
    shift
    if "$@"; then pass "$description"; else fail "$description"; fi
}
equals () { [ "$1" = "$2" ]; }

# --- Fakes: sudo prints what it was asked to run ---
mkdir -p "$WORK/bin" "$WORK/clone/bin" "$WORK/base/configs" "$WORK/base/releases/26.12.3" "$WORK/web"
printf '#!/bin/bash\n[ "$*" = "-n -l" ] && exit 1\nprintf "sudo"; printf " [%%s]" "$@"; echo\n' > "$WORK/bin/sudo"
chmod +x "$WORK/bin/sudo"
export PATH="$WORK/bin:$PATH"

cp "$ROOT/bin/adam-deploy" "$WORK/clone/bin/"
cp -R "$ROOT/lib" "$ROOT/tools" "$WORK/clone/"
CONFIGS="$WORK/base/configs"
cat > "$WORK/clone/deploy.conf" <<EOF
GITHUB_REPO="phinor/adam"
TOKEN_PATH="$WORK/token"
APP_BASE_DIR="$WORK/base"
KEEP_RELEASES=5
FPM_USER="www-data"
WEB_DATA_DIR="$WORK/web"
EOF
ln -s "$WORK/base/releases/26.12.3" "$WORK/base/live"
echo "26.12.3" > "$WORK/base/current.txt"
printf 'last_run=1700000000\nlast_check=1700000300\nresult=deployed\n' > "$WORK/base/deploy-status"

# run <args...>: adam-deploy in the temporary clone; output in $WORK/out.
run ()
{
    OPCACHE_SCRIPT_INSTALLED="$WORK/clone/tools/reset_opcache.sh" FLEET_GATE_INSTALLED="${GATE:-$WORK/none}" \
        "$WORK/clone/bin/adam-deploy" "$@" > "$WORK/out" 2> "$WORK/err" < /dev/null
    RC=$?
}
json () { jq -r "$1" "$WORK/out"; }

# --- 1. No schools ---
run inventory
check "no schools: exits 0" equals "$RC" 0
check "no schools: an empty list" equals "$(json '.schools | tojson')" "[]"
check "protocol 1" equals "$(json .protocol)" 1
check "release" equals "$(json .release)" "26.12.3"
check "the last check, not only the last deployment" equals "$(json .deployments.last_run)" 1700000300
check "free space is a number" equals "$(json '.disk_free_kb | type')" number

# --- 2. Schools ---
cat > "$CONFIGS/config.stmarys.example.org.ini" <<'EOF'
[database]
db_host = 127.0.0.1
db_name = adam_stmarys
db_user = adam_stmarys
db_pass = "s3cret-pass"
[configuration]
url = https://StMarys.example.org/
EOF
cat > "$CONFIGS/config.short.ini" <<'EOF'
[database]
db_host = 192.0.2.10
db_name = adam_short
db_pass = "other-s3cret"
[settings]
settings [ external_url ] = https://short.example.org:8443/adam/
EOF
printf '[database]\ndb_name = "a\\"b"\n' > "$CONFIGS/config.ini"
echo "key = keyring-s3cret" > "$CONFIGS/keyring.short.ini"
touch "$WORK/base/live/.maintenance.short"
run inventory
check "schools: exits 0" equals "$RC" 0
check "three configurations, and not the keyring" equals "$(json '.schools | length')" 3
school () { json ".schools[] | select(.config == \"$1\") | $2"; }
check "the domain comes from url, in lower case" equals "$(school config.stmarys.example.org.ini .domain)" stmarys.example.org
check "the name comes from the file" equals "$(school config.stmarys.example.org.ini .name)" stmarys.example.org
check "127.0.0.1 is local" equals "$(school config.stmarys.example.org.ini .db_local)" true
check "an open school" equals "$(school config.stmarys.example.org.ini .closed)" false
check "external_url when there is no url, without its port" equals "$(school config.short.ini .domain)" short.example.org
check "another database server is not local" equals "$(school config.short.ini .db_local)" false
check "a school in maintenance mode" equals "$(school config.short.ini .closed)" true
check "config.ini has no name" equals "$(school config.ini .name)" ""
check "no db_host: not called local" equals "$(school config.ini .db_local)" false
check "no password, user or key anywhere" equals "$(grep -ciE 's3cret|db_pass|db_user' "$WORK/out")" 0

check "no gate installed: only the inventory is offered" equals "$(json '.requests | tojson')" '["inventory"]'
mkdir "$WORK/base/releases/26.12.1" "$WORK/base/releases/26.12.2" "$WORK/base/releases/tmp-x" "$WORK/base/releases/26.11.9"
touch "$WORK/base/releases/26.12."{1,2,3}/adam "$WORK/base/releases/tmp-x/adam"
touch -d '2 days ago' "$WORK/base/releases/26.12.1"
GATE="$ROOT/tools/fleet-gate.sh" run inventory
check "kept releases, newest first, without the live one or leftovers" equals "$(json '.releases | tojson')" '["26.12.2","26.12.1"]'
check "the installed gate's requests" equals "$(json '.requests | join(" ")')" \
    "inventory deploy lock unlock rollback config:show config:set"

# --- 3. Locked, failed and drifted ---
printf 'reason=testing a "fix"\nuser=x\n' > "$WORK/base/deploy.lock"
printf 'last_run=1700000000\nresult=failed\nstep=run migrations\n' > "$WORK/base/deploy-status"
echo "older" > "$WORK/gate"
GATE="$WORK/gate" run inventory
check "locked" equals "$(json .deployments.locked)" true
check "the lock's reason, quotes included" equals "$(json .deployments.lock_reason)" 'testing a "fix"'
check "the failed step" equals "$(json .deployments.failed_step)" "run migrations"
check "an old gate is a warning" equals "$(json '[.warnings[] | select(contains("05-fleet-access.sh"))] | length')" 1

# --- 4. The gate ---
mkdir "$WORK/gate-dir"
cp "$ROOT/tools/fleet-gate.sh" "$WORK/gate-dir/gate"
echo "deploy_user=adamadmin" > "$WORK/gate-dir/fleet.conf"
gate () { SSH_ORIGINAL_COMMAND="$1" "$WORK/gate-dir/gate" > "$WORK/out" 2> "$WORK/err"; RC=$?; }
gate inventory
check "gate: inventory runs as the deploy user" equals "$(cat "$WORK/out")" \
    "sudo [-n] [-u] [adamadmin] [/usr/local/bin/adam-deploy] [inventory]"
for request in deploy lock unlock rollback config:show config:set; do
    gate "$request"
    check "gate: $request goes to adam-deploy console, as the deploy user" equals "$(cat "$WORK/out")" \
        "sudo [-n] [-u] [adamadmin] [/usr/local/bin/adam-deploy] [console] [$request]"
done
# sudo must allow exactly the gate's words: one missing fails at the moment it is used.
RULES=$(grep -oE 'adam-deploy (console )?[a-z]+(\\:[a-z]+)?' "$ROOT/templates/sudoers-fleet" | sed 's/.* //; s/\\//' | sort)
WORDS=$(sed -n 's/^REQUESTS="\(.*\)"$/\1/p' "$ROOT/tools/fleet-gate.sh" | tr ' ' '\n' | sort)
check "the sudoers rule lists the gate's requests" equals "$RULES" "$WORDS"
for request in "" "console deploy" "deploy lock" "deploy inventory" "config:set config.ini" "rollback --yes" "inventory; id" "inventory id" " inventory" "inventory
id" '$(id)' "*" "bash" "scp -t /tmp"; do
    gate "$request"
    check "gate: refuses '${request//$'\n'/\\n}'" equals "$RC:$(cat "$WORK/out")" "2:"
done
env -u SSH_ORIGINAL_COMMAND "$WORK/gate-dir/gate" > "$WORK/out" 2>&1
check "gate: refuses a login with no request" equals "$?" 2
echo "deploy_user=-x" > "$WORK/gate-dir/fleet.conf"
gate inventory
check "gate: refuses a bad deploy user" equals "$RC:$(cat "$WORK/out")" "2:"

# --- 5. 05-fleet-access.sh: arguments are checked before the root check ---
ssh-keygen -q -t ed25519 -N "" -C "console@central" -f "$WORK/key"
ssh-keygen -q -t rsa -b 2048 -N "" -f "$WORK/rsa"
KEY=$(cat "$WORK/key.pub")
# refused_for <word in the message> <args...>
refused_for ()
{
    local word="$1"
    shift
    bash "$ROOT/provision/05-fleet-access.sh" "$@" > "$WORK/out" 2>&1 < /dev/null && return 1
    grep -qF -- "$word" "$WORK/out"
}
check "access: a good key and address get as far as the root check" refused_for "as root" --key "$KEY" --from 192.0.2.1
check "access: two addresses, one IPv6" refused_for "as root" --key "$KEY" --from 192.0.2.1,2001:db8::1
check "access: an RSA key" refused_for "--key must" --key "$(cat "$WORK/rsa.pub")" --from 192.0.2.1
check "access: a key with options before it" refused_for "--key must" --key "command=\"sh\" $KEY" --from 192.0.2.1
check "access: two keys" refused_for "--key must" --key "$KEY
$KEY" --from 192.0.2.1
check "access: a damaged key" refused_for "--key must" --key "ssh-ed25519 AAAAC3Nz" --from 192.0.2.1
for from in '*' '192.0.2.*' 'central.example.org' '192.0.2.1,' '!192.0.2.1' '192.0.2.0/24' '192.0.2.1" command="sh'; do
    check "access: --from $from" refused_for "--from must" --key "$KEY" --from "$from"
done

echo
if [ "$FAILS" -gt 0 ]; then
    echo "$FAILS test(s) failed."
    exit 1
fi
echo "All tests passed."
