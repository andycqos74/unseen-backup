#!/usr/bin/env bash
# End-to-end test: real server + real agent on localhost.
# Exercises: setup, login, enrollment (fingerprint pin), server-side job
# creation, remote "back up now" (full + incremental), client-side job
# config sync (both directions), restore to alternate dir, zip download,
# cancelling a run mid-flight, snapshot deletion and GC, and restoring one
# client's snapshots onto another (file ownership is checked when run as root).
set -euo pipefail
cd "$(dirname "$0")/.."

# E2E_SPLIT=1 runs the server with separate agent and admin listeners
# (CB_ADMIN_LISTEN): agents use AGENT_BASE, the GUI/admin API uses BASE.
PORT=18443
ADMIN_PORT=18444
AGENT_BASE="https://127.0.0.1:$PORT"
if [ "${E2E_SPLIT:-0}" = 1 ]; then
    BASE="https://127.0.0.1:$ADMIN_PORT"
    SPLIT_ENV=(CB_ADMIN_LISTEN="127.0.0.1:$ADMIN_PORT" CB_PUBLIC_URL="$AGENT_BASE")
else
    BASE="$AGENT_BASE"
    SPLIT_ENV=()
fi
# KOPIA_BIN=/path/to/kopia also exercises the Kopia engine (skipped otherwise).
KOPIA_ENV=()
if [ -n "${KOPIA_BIN:-}" ]; then
    KOPIA_ENV=(CB_KOPIA_PASSWORD=e2e-repo-password CB_KOPIA_BIN="$KOPIA_BIN"
               CB_KOPIA_LISTEN=127.0.0.1:18515 CB_AGENT_BIN_DIR="__WORK__/agents"
               CB_KOPIA_SYNC_TO="filesystem --path=__WORK__/offsite" CB_KOPIA_SYNC_INTERVAL=10m CB_KOPIA_SYNC_DELAY=20s)
fi
WORK="$(mktemp -d)"
JAR="$WORK/cookies.txt"
HDR=(-H 'X-Requested-With: fetch' -H 'Content-Type: application/json')
PASS_COUNT=0

cleanup() {
    kill "${AGENT2_PID:-0}" "${AGENT_PID:-0}" "${SERVER_PID:-0}" 2>/dev/null || true
    rm -rf "$WORK"
}
trap cleanup EXIT

say()  { echo -e "\n=== $*"; }
pass() { PASS_COUNT=$((PASS_COUNT+1)); echo "  ok: $*"; }
fail() { echo "  FAIL: $*" >&2; exit 1; }

capi() { # capi METHOD PATH [JSON_BODY]
    local method="$1" path="$2" body="${3:-}"
    if [ -n "$body" ]; then
        curl -ksS -b "$JAR" -c "$JAR" -X "$method" "${HDR[@]}" -d "$body" "$BASE$path"
    else
        curl -ksS -b "$JAR" -c "$JAR" -X "$method" "${HDR[@]}" "$BASE$path"
    fi
}

wait_for() { # wait_for SECONDS DESCRIPTION COMMAND...
    local deadline=$(( $(date +%s) + $1 )); shift
    local desc="$1"; shift
    while ! "$@" >/dev/null 2>&1; do
        [ "$(date +%s)" -lt "$deadline" ] || fail "timeout waiting for $desc"
        sleep 1
    done
}

say "Building binaries"
go build -o "$WORK/backup-server" ./cmd/server
go build -o "$WORK/backup-agent" ./cmd/agent

say "Starting server"
mkdir -p "$WORK/data" "$WORK/agents"
if [ -n "${KOPIA_BIN:-}" ]; then
    cp "$KOPIA_BIN" "$WORK/agents/kopia-$(go env GOOS)-$(go env GOARCH)"
    mkdir -p "$WORK/offsite"
    KOPIA_ENV=("${KOPIA_ENV[@]/__WORK__/$WORK}")
fi
env "${SPLIT_ENV[@]}" "${KOPIA_ENV[@]}" CB_DATA_DIR="$WORK/data" CB_LISTEN="127.0.0.1:$PORT" \
    "$WORK/backup-server" >"$WORK/server.log" 2>&1 &
SERVER_PID=$!
wait_for 15 "server to listen" curl -ksSf "$BASE/login" -o /dev/null
pass "server is up"

say "First-run setup + login"
capi POST /api/admin/setup '{"username":"admin","password":"testpass123"}' | jq -e .username >/dev/null || fail "setup"
capi GET /api/admin/overview | jq -e .stats >/dev/null || fail "session works"
pass "admin account created, session valid"

say "Enrollment"
TOKEN_JSON=$(capi POST /api/admin/tokens '{"note":"e2e"}')
TOKEN=$(echo "$TOKEN_JSON" | jq -r .token)
FP=$(echo "$TOKEN_JSON" | jq -r .fingerprint)
[ -n "$TOKEN" ] && [ -n "$FP" ] || fail "token creation"
[ "$(echo "$TOKEN_JSON" | jq -r .base_url)" = "$AGENT_BASE" ] || fail "token base_url is not the agent address"
if [ "${E2E_SPLIT:-0}" = 1 ]; then
    code=$(curl -ksS -o /dev/null -w '%{http_code}' "$AGENT_BASE/login")
    [ "$code" = 404 ] || fail "agent listener serves the login page ($code)"
    code=$(curl -ksS -o /dev/null -w '%{http_code}' -X POST "$BASE/api/agent/enroll")
    [ "$code" = 404 ] || fail "admin listener serves the agent API ($code)"
    pass "split listeners: no GUI on the agent port, no agent API on the admin port"
fi

mkdir -p "$WORK/agent-state"
"$WORK/backup-agent" enroll --server "$AGENT_BASE" --token "$TOKEN" --fingerprint "$FP" \
    --name e2e-client --state-dir "$WORK/agent-state" || fail "enroll"
# Token must be single-use.
if "$WORK/backup-agent" enroll --server "$AGENT_BASE" --token "$TOKEN" \
    --state-dir "$WORK/agent-state2" 2>/dev/null; then
    fail "enrollment token was reusable"
fi
pass "enrolled with pinned fingerprint; token is single-use"

# Wrong fingerprint must be rejected.
if "$WORK/backup-agent" enroll --server "$AGENT_BASE" --token whatever \
    --fingerprint "$(printf '0%.0s' {1..64})" --state-dir "$WORK/agent-state3" 2>/dev/null; then
    fail "wrong fingerprint accepted"
fi
pass "wrong fingerprint rejected"

say "Starting agent"
"$WORK/backup-agent" run --state-dir "$WORK/agent-state" \
    --config "$WORK/agent-state/agent.yaml" >"$WORK/agent.log" 2>&1 &
AGENT_PID=$!
agent_online() { capi GET /api/admin/agents | jq -e '.[0].online == true' >/dev/null; }
wait_for 15 "agent to come online" agent_online
AGENT_ID=$(capi GET /api/admin/agents | jq -r '.[0].ID')
pass "agent online: $AGENT_ID"

say "Fixture data"
FIX="$WORK/fixture"
mkdir -p "$FIX/sub" "$FIX/skipme"
echo "hello world"        > "$FIX/a.txt"
echo "same content"       > "$FIX/dup1.txt"
echo "same content"       > "$FIX/dup2.txt"     # dedup pair
head -c 300000 /dev/urandom > "$FIX/sub/big.bin"
echo "tempfile"           > "$FIX/junk.tmp"     # excluded by pattern
echo "excluded dir"       > "$FIX/skipme/x.txt" # excluded by dir pattern
ln -s a.txt "$FIX/link"

say "Create job from server GUI/API"
JOB=$(capi POST /api/admin/jobs "{\"agent_id\":\"$AGENT_ID\",\"name\":\"e2e\",\"paths\":[\"$FIX\"],\"excludes\":[\"*.tmp\",\"skipme\"],\"enabled\":true,\"keep_last\":0}")
JOB_ID=$(echo "$JOB" | jq -r .id)
[ -n "$JOB_ID" ] && [ "$JOB_ID" != null ] || fail "job create: $JOB"
pass "job $JOB_ID created"

# The job must be pushed into the agent's local agent.yaml.
yaml_has_job() { grep -q "id: $JOB_ID" "$WORK/agent-state/agent.yaml"; }
wait_for 10 "job to appear in agent.yaml" yaml_has_job
pass "server job synced into agent.yaml"

say "Full backup (remote run-now)"
RUN1=$(capi POST "/api/admin/jobs/$JOB_ID/run" '{"mode":"full"}' | jq -r .run_id)
run_status() { capi GET "/api/admin/runs/$1" | jq -r .run.Status; }
run_finished() { [[ "$(run_status "$1")" =~ ^(success|partial|error|cancelled)$ ]]; }
wait_for 30 "full run to finish" run_finished "$RUN1"
[ "$(run_status "$RUN1")" = success ] || { cat "$WORK/agent.log"; fail "full run: $(capi GET /api/admin/runs/$RUN1)"; }
SNAP1=$(capi GET "/api/admin/runs/$RUN1" | jq -r .run.SnapshotID)
STATS1=$(capi GET "/api/admin/runs/$RUN1" | jq -r .run.Stats)
UP1=$(echo "$STATS1" | jq -r .bytes_uploaded)
FILES1=$(echo "$STATS1" | jq -r .files_total)
# 4 regular files (a.txt, dup1, dup2, big.bin) — junk.tmp and skipme/
# excluded, symlink recorded separately.
[ "$FILES1" = 4 ] || fail "expected 4 files in snapshot, got $FILES1 ($STATS1)"
[ "$UP1" -gt 300000 ] || fail "full upload too small: $UP1"
pass "full backup: snapshot $SNAP1, $FILES1 files, uploaded $UP1 bytes (excludes honoured)"

say "Incremental backup after small change"
echo "changed!" >> "$FIX/a.txt"
RUN2=$(capi POST "/api/admin/jobs/$JOB_ID/run" '{"mode":"incremental"}' | jq -r .run_id)
wait_for 30 "incremental run to finish" run_finished "$RUN2"
[ "$(run_status "$RUN2")" = success ] || fail "incremental run failed"
STATS2=$(capi GET "/api/admin/runs/$RUN2" | jq -r .run.Stats)
UP2=$(echo "$STATS2" | jq -r .bytes_uploaded)
CHANGED2=$(echo "$STATS2" | jq -r .files_changed)
[ "$CHANGED2" = 1 ] || fail "expected 1 changed file, got $CHANGED2 ($STATS2)"
[ "$UP2" -lt 1000 ] || fail "incremental uploaded too much: $UP2"
SNAP2=$(capi GET "/api/admin/runs/$RUN2" | jq -r .run.SnapshotID)
pass "incremental: only changed file uploaded ($UP2 bytes vs $UP1 full)"

say "Snapshot browse + zip download"
TREE=$(capi GET "/api/admin/snapshots/$SNAP2/tree?path=")
echo "$TREE" | jq -e 'length >= 1' >/dev/null || fail "tree browse: $TREE"
curl -ksS -b "$JAR" -o "$WORK/dl.zip" "$BASE/api/admin/snapshots/$SNAP2/download?zip=1"
python3 -c "
import zipfile, sys
z = zipfile.ZipFile('$WORK/dl.zip')
names = z.namelist()
assert any(n.endswith('a.txt') for n in names), names
data = z.read([n for n in names if n.endswith('a.txt')][0]).decode()
assert 'changed!' in data, data
" || fail "zip download content"
pass "tree browse and zip download OK"

say "Restore to alternate directory"
REST="$WORK/restored"
RRUN=$(capi POST "/api/admin/snapshots/$SNAP2/restore" "{\"paths\":[],\"target_dir\":\"$REST\",\"overwrite\":true}" | jq -r .run_id)
wait_for 30 "restore run to finish" run_finished "$RRUN"
[ "$(run_status "$RRUN")" = success ] || fail "restore run failed: $(capi GET /api/admin/runs/$RRUN)"
RESTORED_ROOT="$REST${FIX}"   # re-rooted under target dir
diff -r --no-dereference "$FIX" "$RESTORED_ROOT" >"$WORK/diff.out" 2>&1 || {
    # junk.tmp and skipme were excluded from backup, so they may only exist in FIX
    grep -vE 'junk\.tmp|skipme' "$WORK/diff.out" | grep -q . && { cat "$WORK/diff.out"; fail "restored data differs"; }
}
cmp "$FIX/sub/big.bin" "$RESTORED_ROOT/sub/big.bin" || fail "big.bin corrupt after restore"
[ "$(readlink "$RESTORED_ROOT/link")" = "a.txt" ] || fail "symlink not restored"
pass "restore matches source (incl. 300KB binary + symlink)"

say "Push a file to the client (background transfer)"
PUSH_SRC="$WORK/push-src.txt"
head -c 200000 /dev/urandom | base64 > "$PUSH_SRC"
PUSH_DEST="$WORK/pushed/hello.txt"
TR=$(curl -ksS -b "$JAR" -H 'X-Requested-With: fetch' \
    -F "file=@$PUSH_SRC;filename=hello.txt" -F "dest_path=$PUSH_DEST" -F overwrite=1 \
    "$BASE/api/admin/agents/$AGENT_ID/transfers")
TR_ID=$(echo "$TR" | jq -r .transfer_id)
[ -n "$TR_ID" ] && [ "$TR_ID" != null ] || fail "transfer create: $TR"
transfer_status() { capi GET "/api/admin/transfers/$1" | jq -r .Status; }
transfer_finished() { [[ "$(transfer_status "$1")" =~ ^(success|error|cancelled)$ ]]; }
wait_for 30 "file push to finish" transfer_finished "$TR_ID"
[ "$(transfer_status "$TR_ID")" = success ] || { cat "$WORK/agent.log"; fail "push status: $(capi GET /api/admin/transfers/$TR_ID)"; }
cmp "$PUSH_SRC" "$PUSH_DEST" || fail "pushed file content differs"
pass "file pushed to client in background and matches source"

say "Push into a directory + overwrite guard"
mkdir -p "$WORK/dropdir"
TR2=$(curl -ksS -b "$JAR" -H 'X-Requested-With: fetch' \
    -F "file=@$PUSH_SRC;filename=dropped.txt" -F "dest_path=$WORK/dropdir/" \
    "$BASE/api/admin/agents/$AGENT_ID/transfers")
TR2_ID=$(echo "$TR2" | jq -r .transfer_id)
wait_for 30 "dir push to finish" transfer_finished "$TR2_ID"
[ "$(transfer_status "$TR2_ID")" = success ] || fail "dir push failed"
[ -f "$WORK/dropdir/dropped.txt" ] || fail "file not dropped into directory under its own name"
# A second push to the same path without overwrite must fail rather than clobber.
TR3=$(curl -ksS -b "$JAR" -H 'X-Requested-With: fetch' \
    -F "file=@$PUSH_SRC;filename=dropped.txt" -F "dest_path=$WORK/dropdir/dropped.txt" \
    "$BASE/api/admin/agents/$AGENT_ID/transfers")
TR3_ID=$(echo "$TR3" | jq -r .transfer_id)
wait_for 30 "overwrite-guard push to finish" transfer_finished "$TR3_ID"
[ "$(transfer_status "$TR3_ID")" = error ] || fail "expected error when overwriting without permission"
pass "directory drop works; overwrite guard blocks clobbering"

say "Browse the client's filesystem"
BROWSE=$(capi GET "/api/admin/agents/$AGENT_ID/browse?path=$(python3 -c "import urllib.parse,sys;print(urllib.parse.quote(sys.argv[1]))" "$FIX")")
echo "$BROWSE" | jq -e --arg p "$FIX/a.txt" '.entries[] | select(.path==$p and .is_dir==false)' >/dev/null \
    || fail "browse did not list a.txt: $BROWSE"
echo "$BROWSE" | jq -e '.entries[] | select(.name=="sub" and .is_dir==true)' >/dev/null \
    || fail "browse did not list sub/ as a directory"
pass "remote directory listing works"

say "Pull a file from the client to the server"
PL=$(capi POST "/api/admin/agents/$AGENT_ID/pull" "{\"source_path\":\"$FIX/sub/big.bin\"}")
PL_ID=$(echo "$PL" | jq -r .transfer_id)
[ -n "$PL_ID" ] && [ "$PL_ID" != null ] || fail "pull create: $PL"
wait_for 30 "pull to finish" transfer_finished "$PL_ID"
[ "$(transfer_status "$PL_ID")" = success ] || { cat "$WORK/agent.log"; fail "pull status: $(capi GET /api/admin/transfers/$PL_ID)"; }
curl -ksS -b "$JAR" -o "$WORK/pulled-big.bin" "$BASE/api/admin/transfers/$PL_ID/download"
cmp "$FIX/sub/big.bin" "$WORK/pulled-big.bin" || fail "pulled file differs from source"
pass "file pulled from client and downloaded intact (300KB binary)"

say "Run a remote command on the client"
command_status() { capi GET "/api/admin/commands/$1?since=0" | jq -r .command.Status; }
command_finished() { [[ "$(command_status "$1")" =~ ^(success|error|cancelled)$ ]]; }
CMD=$(capi POST "/api/admin/agents/$AGENT_ID/commands" '{"command":"echo hello-from-client; echo oops 1>&2"}' | jq -r .command_id)
[ -n "$CMD" ] && [ "$CMD" != null ] || fail "command create"
wait_for 20 "command to finish" command_finished "$CMD"
CRES=$(capi GET "/api/admin/commands/$CMD?since=0")
echo "$CRES" | jq -e '.command.Status=="success" and .command.ExitCode==0' >/dev/null || fail "command status: $CRES"
echo "$CRES" | jq -e '[.output[]|select(.stream=="stdout" and .line=="hello-from-client")]|length==1' >/dev/null || fail "stdout not captured: $CRES"
echo "$CRES" | jq -e '[.output[]|select(.stream=="stderr" and .line=="oops")]|length==1' >/dev/null || fail "stderr not captured: $CRES"
pass "command ran; stdout and stderr streamed back"

say "Non-zero exit is reported"
CMD2=$(capi POST "/api/admin/agents/$AGENT_ID/commands" '{"command":"exit 5"}' | jq -r .command_id)
wait_for 20 "command to finish" command_finished "$CMD2"
capi GET "/api/admin/commands/$CMD2?since=0" | jq -e '.command.Status=="error" and .command.ExitCode==5' >/dev/null \
    || fail "non-zero exit not reported: $(capi GET /api/admin/commands/$CMD2?since=0)"
pass "exit code 5 surfaced as an error"

say "Cancel a running command"
CMD3=$(capi POST "/api/admin/agents/$AGENT_ID/commands" '{"command":"sleep 30"}' | jq -r .command_id)
for i in $(seq 1 200); do
    st=$(command_status "$CMD3")
    [ "$st" = running ] && break
    [[ "$st" =~ ^(success|error|cancelled)$ ]] && break
    sleep 0.05
done
capi POST "/api/admin/commands/$CMD3/cancel" | jq -e .ok >/dev/null || fail "cancel request failed"
wait_for 20 "command to cancel" command_finished "$CMD3"
[ "$(command_status "$CMD3")" = cancelled ] || fail "expected cancelled, got $(command_status "$CMD3")"
pass "running command cancelled (process tree killed)"

say "Cancel a running backup"
CANCEL_FIX="$WORK/cancel-fixture"
mkdir -p "$CANCEL_FIX"
for i in 1 2 3 4; do
    head -c 83886080 /dev/urandom > "$CANCEL_FIX/big$i.bin"  # 4 x 80MB
done
CJOB=$(capi POST /api/admin/jobs "{\"agent_id\":\"$AGENT_ID\",\"name\":\"cancel-test\",\"paths\":[\"$CANCEL_FIX\"],\"enabled\":true}")
CJOB_ID=$(echo "$CJOB" | jq -r .id)
[ -n "$CJOB_ID" ] && [ "$CJOB_ID" != null ] || fail "cancel-test job create: $CJOB"

CRUN=$(capi POST "/api/admin/jobs/$CJOB_ID/run" '{"mode":"full"}' | jq -r .run_id)
[ -n "$CRUN" ] && [ "$CRUN" != null ] || fail "could not start run to cancel"

# Poll until we actually observe it running, then cancel immediately - this
# is tighter and less flaky than a blind sleep-then-cancel.
cancel_sent=0
for i in $(seq 1 500); do
    st=$(capi GET "/api/admin/runs/$CRUN" | jq -r .run.Status)
    if [ "$st" = running ]; then
        capi POST "/api/admin/runs/$CRUN/cancel" | jq -e .ok >/dev/null || fail "cancel request failed"
        cancel_sent=1
        break
    fi
    if [[ "$st" =~ ^(success|partial|error|cancelled)$ ]]; then
        break # finished before we could catch it running
    fi
    sleep 0.01
done
[ "$cancel_sent" = 1 ] || fail "backup finished before it could be cancelled (fixture too small/fast for this environment)"

wait_for 30 "cancelled run to finish" run_finished "$CRUN"
CSTATUS=$(run_status "$CRUN")
[ "$CSTATUS" = cancelled ] || { cat "$WORK/agent.log"; fail "expected status cancelled, got $CSTATUS"; }
CSNAP=$(capi GET "/api/admin/runs/$CRUN" | jq -r .run.SnapshotID)
[ -z "$CSNAP" ] || [ "$CSNAP" = null ] || fail "cancelled run unexpectedly has a snapshot: $CSNAP"
CSNAP_COUNT=$(capi GET "/api/admin/snapshots?job=$CJOB_ID" | jq -r 'length')
[ "$CSNAP_COUNT" = 0 ] || fail "cancelled run left $CSNAP_COUNT snapshot(s) behind"
pass "backup cancelled mid-flight: no snapshot created"
rm -f "$CANCEL_FIX"/*.bin

say "Client-side job config (agent.yaml -> server)"
"$WORK/backup-agent" job add --name local-job --path "$FIX/sub" \
    --state-dir "$WORK/agent-state" --config "$WORK/agent-state/agent.yaml"
local_job_on_server() { capi GET "/api/admin/jobs?agent=$AGENT_ID" | jq -e '.[] | select(.name=="local-job" and .origin=="client")' >/dev/null; }
wait_for 15 "client job to sync to server" local_job_on_server
LOCAL_JOB_ID=$(capi GET "/api/admin/jobs?agent=$AGENT_ID" | jq -r '.[] | select(.name=="local-job") | .id')
pass "client-created job synced to server as $LOCAL_JOB_ID"

say "Server edit flows back into agent.yaml"
capi POST /api/admin/jobs "{\"id\":\"$LOCAL_JOB_ID\",\"agent_id\":\"$AGENT_ID\",\"name\":\"local-job\",\"paths\":[\"$FIX/sub\"],\"schedule\":\"0 3 * * *\",\"enabled\":true}" >/dev/null
yaml_has_schedule() { grep -q '0 3 \* \* \*' "$WORK/agent-state/agent.yaml"; }
wait_for 10 "server edit to reach agent.yaml" yaml_has_schedule
pass "server-side edit written back to agent.yaml"

say "Client-side deletion (backup-agent job rm)"
"$WORK/backup-agent" job rm local-job \
    --state-dir "$WORK/agent-state" --config "$WORK/agent-state/agent.yaml"
local_job_gone() { ! local_job_on_server; }
wait_for 15 "client deletion to sync" local_job_gone
pass "client-side job deletion synced to server"

if [ -n "${KOPIA_BIN:-}" ]; then
    say "Kopia engine"
    kopia_conn() { [ -f "$WORK/agent-state/kopia/conn.json" ]; }
    wait_for 30 "Kopia connection settings on the agent" kopia_conn
    pass "agent provisioned as a Kopia user"

    KJOB=$(capi POST /api/admin/jobs "{\"agent_id\":\"$AGENT_ID\",\"name\":\"e2e-kopia\",\"engine\":\"kopia\",\"paths\":[\"$FIX\"],\"excludes\":[\"*.tmp\",\"skipme\"],\"enabled\":true,\"keep_last\":5}")
    KJOB_ID=$(echo "$KJOB" | jq -r .id)
    [ "$(echo "$KJOB" | jq -r .engine)" = kopia ] || fail "kopia job create: $KJOB"
    KRUN=$(capi POST "/api/admin/jobs/$KJOB_ID/run" '{"mode":"full"}' | jq -r .run_id)
    wait_for 120 "kopia run to finish" run_finished "$KRUN"
    [ "$(run_status "$KRUN")" = success ] || { tail -20 "$WORK/agent.log"; tail -20 "$WORK/server.log"; fail "kopia run: $(capi GET /api/admin/runs/$KRUN)"; }
    KSNAP=$(capi GET "/api/admin/runs/$KRUN" | jq -r .run.SnapshotID)
    KFILES=$(capi GET "/api/admin/runs/$KRUN" | jq -r .run.Stats | jq -r .files_total)
    [ "$KFILES" = 4 ] || fail "kopia: expected 4 files (excludes as policy), got $KFILES"
    capi GET "/api/admin/snapshots?agent=$AGENT_ID" | jq -e --arg id "$KSNAP" 'map(select(.ID == $id and .Backend == "kopia")) | length == 1' >/dev/null \
        || fail "kopia snapshot not listed"
    pass "kopia backup: snapshot $KSNAP, $KFILES files, excludes applied as Kopia policy"

    KTREE=$(capi GET "/api/admin/snapshots/$KSNAP/tree?path=${FIX#/}")
    echo "$KTREE" | jq -e 'map(.name) | index("a.txt") and index("sub") and (index("junk.tmp") | not)' >/dev/null || fail "kopia tree: $KTREE"
    curl -ksS -b "$JAR" -o "$WORK/k-a.txt" "$BASE/api/admin/snapshots/$KSNAP/download?path=${FIX#/}/a.txt"
    cmp "$WORK/k-a.txt" "$FIX/a.txt" || fail "kopia single-file download differs"
    curl -ksS -b "$JAR" -o "$WORK/k.zip" "$BASE/api/admin/snapshots/$KSNAP/download?zip=1"
    python3 -c "
import zipfile
z = zipfile.ZipFile('$WORK/k.zip')
big = [n for n in z.namelist() if n.endswith('sub/big.bin')]
assert big and z.read(big[0]) == open('$FIX/sub/big.bin','rb').read(), z.namelist()
" || fail "kopia zip download"
    pass "kopia snapshot browse, file download and zip download OK"

    KREST="$WORK/k-restored"
    KRR=$(capi POST "/api/admin/snapshots/$KSNAP/restore" "{\"paths\":[],\"target_dir\":\"$KREST\",\"overwrite\":true}" | jq -r .run_id)
    wait_for 60 "kopia restore to finish" run_finished "$KRR"
    [ "$(run_status "$KRR")" = success ] || fail "kopia restore: $(capi GET /api/admin/runs/$KRR)"
    cmp "$FIX/sub/big.bin" "$KREST$FIX/sub/big.bin" || fail "kopia restore: big.bin differs"
    cmp "$FIX/a.txt" "$KREST$FIX/a.txt" || fail "kopia restore: a.txt differs"
    [ ! -e "$KREST$FIX/junk.tmp" ] || fail "kopia restore: excluded file came back"
    KRR2=$(capi POST "/api/admin/snapshots/$KSNAP/restore" "{\"paths\":[\"${FIX#/}/sub\"],\"target_dir\":\"$KREST-sel\",\"overwrite\":true}" | jq -r .run_id)
    wait_for 60 "kopia selective restore" run_finished "$KRR2"
    [ "$(run_status "$KRR2")" = success ] && [ -f "$KREST-sel$FIX/sub/big.bin" ] && [ ! -e "$KREST-sel$FIX/a.txt" ] \
        || fail "kopia selective restore: $(capi GET /api/admin/runs/$KRR2)"
    pass "kopia restore (full and selected folder) matches source"

    # A client can't record a snapshot that isn't its own (the server reads
    # each one back from the repository), e.g. the server's own or a forged ID.
    AID=$(jq -r .agent_id "$WORK/agent-state/creds.json"); ASEC=$(jq -r .secret "$WORK/agent-state/creds.json")
    FORGED=$(curl -ksS -o /dev/null -w '%{http_code}' -H "X-Agent-Id: $AID" -H "X-Agent-Key: $ASEC" -H 'Content-Type: application/json' \
        -d "{\"run_id\":\"x\",\"job_id\":\"$KJOB_ID\",\"snapshots\":[{\"id\":\"0123456789abcdef0123456789abcdef\",\"path\":\"/etc\"}]}" \
        "$AGENT_BASE/api/agent/kopia/snapshots")
    [ "$FORGED" = 403 ] || fail "forged Kopia commit accepted ($FORGED)"
    pass "forged Kopia snapshot commit refused"

    # The client is append-only: it must not be able to delete its backups.
    KC="$WORK/agent-state/kopia"
    KPW=$(jq -r .password "$KC/conn.json")
    KID=$(KOPIA_PASSWORD="$KPW" KOPIA_CHECK_FOR_UPDATES=false "$KC/kopia" --config-file="$KC/repository.config" snapshot list --json 2>/dev/null | jq -r '.[0].id')
    if KOPIA_PASSWORD="$KPW" KOPIA_CHECK_FOR_UPDATES=false "$KC/kopia" --config-file="$KC/repository.config" snapshot delete "$KID" --delete >"$WORK/kdel.out" 2>&1; then
        fail "client could delete its own Kopia snapshot"
    fi
    grep -qi "access denied" "$WORK/kdel.out" || { cat "$WORK/kdel.out"; fail "unexpected delete failure"; }
    pass "client is append-only (snapshot delete denied)"

    synced() { capi GET /api/admin/settings | jq -e '.kopia_sync.last_ok > 0' >/dev/null; }
    wait_for 90 "off-site copy" synced
    KOPIA_PASSWORD=e2e-repo-password KOPIA_CHECK_FOR_UPDATES=false "$KOPIA_BIN" --config-file="$WORK/offsite.config" \
        repository connect filesystem --path="$WORK/offsite" >/dev/null 2>&1 || fail "off-site copy is not an openable repository"
    KOPIA_PASSWORD=e2e-repo-password KOPIA_CHECK_FOR_UPDATES=false "$KOPIA_BIN" --config-file="$WORK/offsite.config" \
        snapshot list --all --json | jq -e --arg id "$KID" 'map(.id) | index($id)' >/dev/null || fail "off-site copy lacks the snapshot"
    pass "off-site copy (sync-to) is a complete repository with the snapshot"

    capi DELETE "/api/admin/snapshots/$KSNAP" >/dev/null
    capi GET "/api/admin/snapshots?agent=$AGENT_ID" | jq -e --arg id "$KSNAP" 'map(select(.ID == $id)) | length == 0' >/dev/null || fail "kopia snapshot not deleted"
    pass "kopia snapshot deleted from the GUI"
fi

say "Restore onto a different client"
TOKEN2=$(capi POST /api/admin/tokens '{"note":"e2e-2"}' | jq -r .token)
"$WORK/backup-agent" enroll --server "$AGENT_BASE" --token "$TOKEN2" --fingerprint "$FP" \
    --name e2e-other --state-dir "$WORK/agent2-state" || fail "enroll second client"
AGENT2_ID=$(jq -r .agent_id "$WORK/agent2-state/creds.json")
"$WORK/backup-agent" run --state-dir "$WORK/agent2-state" \
    --config "$WORK/agent2-state/agent.yaml" >"$WORK/agent2.log" 2>&1 &
AGENT2_PID=$!
agent2_online() { capi GET /api/admin/agents | jq -e --arg id "$AGENT2_ID" 'any(.[]; .ID == $id and .online)' >/dev/null; }
wait_for 15 "second agent to come online" agent2_online
OWNED="$WORK/owned"
mkdir -p "$OWNED/sub"; echo db > "$OWNED/db.sqlite"; echo key > "$OWNED/sub/key"; ln -s db.sqlite "$OWNED/link"
chmod 770 "$OWNED/sub"; chmod 600 "$OWNED/sub/key"; chmod 700 "$OWNED"
[ "$(id -u)" != 0 ] || chown -hR 1234:2345 "$OWNED"
listing() { (cd "$1" && find . -printf '%P %y %U:%G %m\n' | sort); }
cross_restore() { # cross_restore ENGINE
    local job run snap out="$WORK/cross-$1"
    job=$(capi POST /api/admin/jobs "{\"agent_id\":\"$AGENT_ID\",\"name\":\"cross-$1\",\"engine\":\"$2\",\"paths\":[\"$OWNED\"],\"enabled\":true}" | jq -r .id)
    run=$(capi POST "/api/admin/jobs/$job/run" '{"mode":"full"}' | jq -r .run_id)
    wait_for 120 "$1 backup" run_finished "$run"
    snap=$(capi GET "/api/admin/runs/$run" | jq -r .run.SnapshotID)
    capi POST "/api/admin/snapshots/$snap/restore" "{\"agent_id\":\"$AGENT2_ID\"}" | jq -e .error >/dev/null \
        || fail "$1: restore to another client's original paths accepted"
    run=$(capi POST "/api/admin/snapshots/$snap/restore" "{\"agent_id\":\"$AGENT2_ID\",\"target_dir\":\"$out\"}" | jq -r .run_id)
    wait_for 60 "$1 cross-client restore" run_finished "$run"
    [ "$(run_status "$run")" = success ] || { tail -20 "$WORK/agent2.log"; fail "$1 cross-client restore: $(capi GET /api/admin/runs/$run)"; }
    [ "$(capi GET "/api/admin/runs/$run" | jq -r .run.AgentID)" = "$AGENT2_ID" ] || fail "$1: restore ran on the wrong client"
    diff <(listing "$OWNED") <(listing "$out$OWNED") || fail "$1: owner or permissions differ"
    diff -r --no-dereference "$OWNED" "$out$OWNED" || fail "$1: content differs"
    run=$(capi POST "/api/admin/snapshots/$snap/restore" "{\"agent_id\":\"$AGENT2_ID\",\"target_dir\":\"$out-sel\",\"paths\":[\"${OWNED#/}/sub\"]}" | jq -r .run_id)
    wait_for 60 "$1 selective cross-client restore" run_finished "$run"
    diff <(listing "$OWNED/sub") <(listing "$out-sel$OWNED/sub") || fail "$1: selected folder differs"
    [ ! -e "$out-sel$OWNED/db.sqlite" ] || fail "$1: restored more than was selected"
    pass "$1: another client restored it with content, owner and permissions intact"
}
cross_restore built-in ""
if [ -n "${KOPIA_BIN:-}" ]; then
    kopia_conn2() { [ -f "$WORK/agent2-state/kopia/conn.json" ] && [ -f "$WORK/agent-state/kopia/conn.json" ]; }
    wait_for 30 "Kopia connection settings" kopia_conn2
    cross_restore kopia kopia

    # A job path that is one file, as database dump jobs use.
    FJOB=$(capi POST /api/admin/jobs "{\"agent_id\":\"$AGENT_ID\",\"name\":\"one-file\",\"engine\":\"kopia\",\"paths\":[\"$OWNED/sub/key\"],\"enabled\":true}" | jq -r .id)
    FRUN=$(capi POST "/api/admin/jobs/$FJOB/run" '{"mode":"full"}' | jq -r .run_id)
    wait_for 60 "single-file kopia backup" run_finished "$FRUN"
    FSNAP=$(capi GET "/api/admin/runs/$FRUN" | jq -r .run.SnapshotID)
    capi GET "/api/admin/snapshots/$FSNAP/tree?path=${OWNED#/}/sub" | jq -e 'map(.name) == ["key"]' >/dev/null || fail "single-file snapshot can't be browsed"
    curl -ksS -b "$JAR" "$BASE/api/admin/snapshots/$FSNAP/download?path=${OWNED#/}/sub/key" | cmp - "$OWNED/sub/key" || fail "single-file download differs"
    FRUN=$(capi POST "/api/admin/snapshots/$FSNAP/restore" "{\"agent_id\":\"$AGENT2_ID\",\"target_dir\":\"$WORK/one-file\"}" | jq -r .run_id)
    wait_for 60 "single-file restore" run_finished "$FRUN"
    [ "$(stat -c '%U:%G %a' "$OWNED/sub/key")" = "$(stat -c '%U:%G %a' "$WORK/one-file$OWNED/sub/key")" ] \
        && cmp "$OWNED/sub/key" "$WORK/one-file$OWNED/sub/key" || fail "single-file restore: $(capi GET /api/admin/runs/$FRUN)"
    pass "kopia: single-file snapshot browses, downloads and restores"
fi
kill "$AGENT2_PID"; wait "$AGENT2_PID" 2>/dev/null || true
capi DELETE "/api/admin/agents/$AGENT2_ID" >/dev/null

say "Snapshot deletion + GC"
capi DELETE "/api/admin/snapshots/$SNAP1" | jq -e .ok >/dev/null || fail "snapshot delete"
capi POST /api/admin/gc | jq -e .ok >/dev/null || fail "gc"
capi GET "/api/admin/snapshots?job=$JOB_ID" | jq -e "length == 1" >/dev/null || fail "snapshot count after delete"
pass "snapshot deleted, GC ran"

say "GUI pages render"
for p in /login /; do
    curl -ksSf -b "$JAR" "$BASE$p" | grep -qi "central backup" || fail "page $p"
done
pass "GUI pages render"

echo
echo "ALL E2E CHECKS PASSED ($PASS_COUNT checks)"
