#!/bin/bash
# Tests for the console's requests: adam-deploy console <request> (lib/console.sh) and
# tools/school-config.php. Works in a temporary folder only, as an ordinary user.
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
says () { grep -qF -- "$1" "$WORK/out" "$WORK/err"; }

if [ "$(id -u)" -eq 0 ]; then
    echo "Run these tests as an ordinary user: adam-deploy refuses root." >&2
    exit 1
fi

mkdir -p "$WORK/bin" "$WORK/clone/bin" "$WORK/base/configs" "$WORK/base/releases/26.12.3" "$WORK/base/releases/26.12.2"
printf '#!/bin/bash\nexit 1\n' > "$WORK/bin/sudo"
chmod +x "$WORK/bin/sudo"
export PATH="$WORK/bin:$PATH"
cp "$ROOT/bin/adam-deploy" "$WORK/clone/bin/"
cp -R "$ROOT/lib" "$ROOT/tools" "$WORK/clone/"
# A deployment that records how it was called and can be told to take its time or fail.
cat > "$WORK/clone/deploy.sh" <<'EOS'
#!/bin/bash
echo "now=$DEPLOY_NOW checks=$DEPLOY_CHECKS_PER_RUN verbose=$DEPLOY_VERBOSE"
echo run >> "$DEPLOY_RECORD"
sleep "${DEPLOY_TAKES:-0}"
echo finished >> "$DEPLOY_RECORD"
exit "${DEPLOY_EXIT:-0}"
EOS
chmod +x "$WORK/clone/deploy.sh"
export DEPLOY_RECORD="$WORK/record"
BASE="$WORK/base"
CONFIGS="$BASE/configs"
cat > "$WORK/clone/deploy.conf" <<EOS
GITHUB_REPO="phinor/adam"
TOKEN_PATH="$WORK/token"
APP_BASE_DIR="$BASE"
KEEP_RELEASES=5
FPM_USER="$(id -un)"
WEB_DATA_DIR="$WORK"
EOS
touch "$BASE/releases/26.12.3/adam" "$BASE/releases/26.12.2/adam"
ln -s "$BASE/releases/26.12.3" "$BASE/live"
echo 26.12.3 > "$BASE/current.txt"

# ask <request> [<line>...]: one request with its details on standard input.
ask ()
{
    local request="$1"
    shift
    { [ $# -eq 0 ] || printf '%s\n' "$@"; } | CONSOLE_RETRY_SECONDS=0 CONSOLE_LOCK_SECONDS=0 \
        OPCACHE_SCRIPT_INSTALLED="$WORK/clone/tools/reset_opcache.sh" \
        "$WORK/clone/bin/adam-deploy" console "$request" > "$WORK/out" 2> "$WORK/err"
    RC=$?
}
refused () { [ "$RC" -ne 0 ] && says "$1"; }

# --- 1. Lock and unlock ---
ask lock "reason=exam week; \$(id) \"x\"" "user=A Person"
check "lock: exits 0" equals "$RC" 0
check "lock: the reason, as typed" grep -qxF 'reason=exam week; $(id) "x"' "$BASE/deploy.lock"
check "lock: who asked" grep -qxF 'user=A Person (ADAM console)' "$BASE/deploy.lock"
ask unlock
check "unlock" test "$RC" -eq 0 -a ! -e "$BASE/deploy.lock"
ask lock "user=x"
check "lock: needs a reason" refused "no reason"
ask lock "reason=a" "reason=b" "user=x"
check "a detail given twice is refused" refused "twice"
ask lock "reason=a" "user=x" "path=/etc"
check "an unknown detail is refused" refused "does not know"
ask lock "reason=$(head -c 5000 /dev/zero | tr '\0' a)" "user=x"
check "a long request is refused" refused "too long"
ask lock $'reason=a\eb' "user=x"
check "a control character is refused" refused "control character"
check "none of these locked anything" test ! -e "$BASE/deploy.lock"
ask status
check "other commands are not requests" refused "not a request"
"$WORK/clone/bin/adam-deploy" console deploy now > "$WORK/out" 2> "$WORK/err" < /dev/null
RC=$?
check "a request takes no arguments" refused "no arguments"

# --- 2. Deploy ---
ask deploy
check "deploy: one check, now, with its output" says "now=1 checks=1 verbose=1"
DEPLOY_EXIT=7 ask deploy
check "deploy: the exit code comes back" equals "$RC" 7
: > "$DEPLOY_RECORD"
DEPLOY_EXIT=99 ask deploy
check "deploy: tried again while another run holds the mutex" equals "$RC:$(grep -c run "$DEPLOY_RECORD")" 99:3
: > "$DEPLOY_RECORD"
# The reader goes away after the first line, as when the SSH connection is lost.
DEPLOY_TAKES=2 "$WORK/clone/bin/adam-deploy" console deploy < /dev/null 2> /dev/null | head -n 1 > /dev/null
for _ in 1 2 3 4 5 6 7 8 9 10; do grep -q finished "$DEPLOY_RECORD" && break; sleep 0.5; done
check "deploy: finishes when the connection is lost" grep -q finished "$DEPLOY_RECORD"

# --- 3. Configuration files ---
NAME=config.school.example.org.ini
cat > "$CONFIGS/$NAME" <<'EOS'
; old password: comment-s3cret
[database]
db_host = 127.0.0.1
db_name = adam_school
db_user = s3cret-user
db_pass = "p@ss;s3cret"

[configuration]
url = https://school.example.org/
discovery_cache = yes
updateUrl = https://u:s3cret@ping.example.org/
demo_server_id = s3cret-id
something_new = s3cret-unknown

[settings]
settings [ dir_temp ] = /var/webdata/temp/school/
settings [ smtp_password ] = s3cret-smtp
storage[disks.offsite.bucket] = adam-school
storage[disks.offsite.secret] = s3cret-key
EOS
chmod 640 "$CONFIGS/$NAME"
ln -s "$CONFIGS/$NAME" "$BASE/live/$NAME"
cp "$CONFIGS/$NAME" "$WORK/original"

ask config:show "config=$NAME"
setting () { jq -r ".settings[] | select(.key == \"$1\") | $2" "$WORK/out"; }
editable () { jq -r ".editable[] | select(.key == \"$1\") | $2" "$WORK/out"; }
check "show: exits 0" equals "$RC" 0
check "show: protocol" equals "$(jq -r .protocol "$WORK/out")" 1
check "show: no secret, known or unknown, and no comment" equals "$(cat "$WORK/out" "$WORK/err" | grep -c s3cret)" 0
check "show: a password is set" equals "$(setting db_pass .state)" "set"
check "show: an unknown setting is set" equals "$(setting something_new .state)" "set"
check "show: an address with a password in it is set" equals "$(setting updateUrl .state)" "set"
check "show: a plain value" equals "$(setting url .value)" "https://school.example.org/"
check "show: a key with spaces" equals "$(setting 'settings[dir_temp]' .value)" "/var/webdata/temp/school/"
check "show: a bucket" equals "$(setting 'storage[disks.offsite.bucket]' .value)" adam-school
check "show: an on/off setting as written" equals "$(editable discovery_cache .value)" yes
check "show: an editable setting that is not in the file" equals "$(editable verification_prefix .value)" null
for name in ../../etc/passwd config..ini keyring.school.ini config.nobody.ini "config.a b.ini"; do
    ask config:show "config=$name"
    check "show: refuses $name" test "$RC" -ne 0 -a ! -s "$WORK/out"
done
ln -s /etc/passwd "$CONFIGS/config.link.ini"
ask config:show "config=config.link.ini"
check "show: refuses a link" refused "holds no"
rm "$CONFIGS/config.link.ini"

change () { ask config:set "config=$NAME" "key=$1" "value=$2"; }
change verification_prefix RVC
check "set: a new setting" equals "$RC:$(php -r 'echo parse_ini_file($argv[1])["verification_prefix"];' "$CONFIGS/$NAME")" 0:RVC
check "set: the permissions are kept" equals "$(stat -c %a "$CONFIGS/$NAME")" 640
check "set: the old file is kept" cmp -s "$WORK/original" "$(find "$CONFIGS/replaced" -name "$NAME.*" | head -n 1)"
check "set: says no value" equals "$(cat "$WORK/out" "$WORK/err" | grep -c RVC)" 0
check "set: only that line is new" equals "$(diff "$WORK/original" "$CONFIGS/$NAME" | grep -c '^[<>]')" 1
change 'settings[external_url]' https://school.example.org/
check "set: a settings[] key" equals "$RC:$(php -r 'echo parse_ini_file($argv[1])["settings"]["external_url"];' "$CONFIGS/$NAME")" 0:https://school.example.org/
change discovery_cache no
ask config:show "config=$NAME"
check "set, then show" equals "$(editable discovery_cache .value)" no
COUNT=$(find "$CONFIGS/replaced" -type f | wc -l)
change discovery_cache no
check "set: the same value again changes nothing" equals "$RC:$(find "$CONFIGS/replaced" -type f | wc -l)" "0:$COUNT"

cp "$CONFIGS/$NAME" "$WORK/before"
for key in db_pass db_host env disable2fa 'settings[dir_temp]' something_new ''; do
    change "$key" no
    check "set: refuses the key '$key'" test "$RC" -ne 0
done
for pair in 'loglevel=0' 'loglevel=3 ' 'url=http://x.example.org/' 'url=https://x.example.org/"' 'verification_prefix=rvc' \
    'discovery_cache=maybe' 'settings[3party_wkhtmltopdf_arg]=--allow /etc' 'ai_relay_timeout_hours=0'; do
    change "${pair%%=*}" "${pair#*=}"
    check "set: refuses $pair" test "$RC" -ne 0
done
exec 9> "$BASE/deploy.mutex"
flock 9
change loglevel 4
check "set: not during a deployment" refused "a deployment is running"
exec 9>&-
rm "$BASE/live/$NAME"
cp "$CONFIGS/$NAME" "$BASE/live/$NAME"
change loglevel 4
check "set: not when the live release has its own copy" refused "sync-configs"
ln -sf "$CONFIGS/$NAME" "$BASE/live/$NAME"
printf 'loglevel = 2\nloglevel = 3\n' >> "$CONFIGS/$NAME"
cp "$CONFIGS/$NAME" "$WORK/before2"
change loglevel 4
check "set: refuses a setting the file holds twice" refused "more than once"
check "set: the refused change left the file alone" cmp -s "$WORK/before2" "$CONFIGS/$NAME"
cp "$WORK/before" "$CONFIGS/$NAME"
echo 'broken = "s3cret' >> "$CONFIGS/$NAME"
change loglevel 4
check "set: refuses a file PHP cannot read" refused "PHP cannot read"
ask config:show "config=$NAME"
check "show: the same, without quoting the line" equals "$RC:$(cat "$WORK/out" "$WORK/err" | grep -c s3cret)" 1:0
cp "$WORK/before" "$CONFIGS/$NAME"
check "no temporary file is left" equals "$(find "$CONFIGS" -name '*console*' -o -name '*.tmp.*' | wc -l)" 0

# --- 4. Rollback ---
printf '#!/bin/bash\nexit 0\n' | tee "$WORK/bin/php" > "$WORK/bin/sudo"
chmod +x "$WORK/bin/php" "$WORK/bin/sudo"
for release in --help -x ../live 26.11.1 26.12.3; do
    ask rollback "release=$release" "user=A Person"
    check "rollback: refuses $release" test "$RC" -ne 0
done
ask rollback "release=26.12.2" "user=A Person"
check "rollback: the release is live" equals "$RC:$(basename "$(readlink "$BASE/live")")" 0:26.12.2
check "rollback: deployments are locked, by whoever asked" grep -qxF "user=A Person (ADAM console)" "$BASE/deploy.lock"

echo
if [ "$FAILS" -gt 0 ]; then
    echo "$FAILS test(s) failed."
    exit 1
fi
echo "All tests passed."
