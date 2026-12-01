#!/usr/bin/env bash
# base/tests/test-kadmo-bridge.sh — the bridge to Kadmo's runners (base/lib-kadmo-bridge.sh).
#
# A stub curl serves a fake Kadmo runners archive whose lib-cutover.sh defines the two
# entry points, a stub `id` plays root, and each case checks who runs: Kadmo's entry
# points after a handover, this repository's refresh in every other case (an agent the
# list does not name, a refusal, no root, another caller, an archive without a cutover).
# No root, network or systemd. Run: bash base/tests/test-kadmo-bridge.sh

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BASE="$(cd "$SCRIPT_DIR/.." && pwd)"
fail=0
ok()  { printf 'ok   - %s\n' "$1"; }
bad() { printf 'FAIL - %s\n' "$1"; fail=1; }

TMP="$(mktemp -d)"
RUNS=()
cleanup() { rm -rf "$TMP"; for d in "${RUNS[@]}"; do rm -rf "$d"; done; }
trap cleanup EXIT

# ── stubs ────────────────────────────────────────────────────────────────────
STUB="$TMP/stub"
mkdir -p "$STUB"
cat > "$STUB/id" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "-u" ]; then echo "${STUB_UID:-0}"; exit 0; fi
exec /usr/bin/id "$@"
EOF
cat > "$STUB/curl" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$STUB_LOG.argv"
out="" head="" url=""
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    -D) head="$2"; shift 2 ;;
    -w|-H|--connect-timeout|--max-time) shift 2 ;;
    -*) shift ;;
    *) url="$1"; shift ;;
  esac
done
printf '%s\n' "$url" > "$STUB_LOG.url"
cat > "$STUB_LOG.stdin"
code="${STUB_CODE:-200}"
if [ "$code" = 200 ]; then
  cp "$STUB_ARCHIVE" "$out"
  printf 'HTTP/1.1 200 OK\r\nETag: "%s"\r\nContent-Type: application/gzip\r\n\r\n' "${STUB_ETAG:-}" > "$head"
fi
printf '%s' "$code"
EOF
chmod +x "$STUB/id" "$STUB/curl"

# ── a fake Kadmo runners tree, as the app serves a source archive (one top-level dir) ──
KR="$TMP/src/kadmo-runners-abc123"
mkdir -p "$KR/base"
cat > "$KR/base/lib.sh" <<'EOF'
log() { printf '[kadmo] %s\n' "$*" >> "$LOG_FILE"; }
EOF
cat > "$KR/base/lib-refresh.sh" <<'EOF'
_KADMO_REFRESH_BASE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [ -f "$_KADMO_REFRESH_BASE/lib-cutover.sh" ]; then . "$_KADMO_REFRESH_BASE/lib-cutover.sh"; fi
EOF
cat > "$KR/base/lib-cutover.sh" <<'EOF'
kadmo_cutover() { printf '%s\n' "$_KADMO_REFRESH_BASE" > "$STUB_LOG.cutover"; echo "cutover: scheduled"; return 3; }
sb_refresh_server_cli() { local rc; kadmo_cutover; rc=$?; echo "kadmo-1 rc=$rc" >> "$STUB_LOG.calls"; return 0; }
sb_refresh_base_artifacts() { echo "kadmo-2 $*" >> "$STUB_LOG.calls"; return 0; }
EOF
tar -czf "$TMP/kadmo-runners.tar.gz" -C "$TMP/src" kadmo-runners-abc123
# The same tree without the cutover (a runners version after every agent moved).
mkdir -p "$TMP/src-nocut/base"
cp "$KR/base/lib.sh" "$KR/base/lib-refresh.sh" "$TMP/src-nocut/base/"
tar -czf "$TMP/kadmo-runners-nocut.tar.gz" -C "$TMP/src-nocut" base

# run_case <name> <agent-env lines> [VAR=value ...] — sources this repository's
# lib-refresh.sh in a fresh shell (as the wrapper does), stubs its legacy entry point,
# calls both entry points as the wrapper calls them and records what ran.
run_case() {
  local name="$1" envlines="$2"; shift 2
  local home="$TMP/$name/home" rt
  mkdir -p "$home" "$TMP/$name"
  printf '%b' "$envlines" > "$home/.agent-env"
  rt="$(mktemp -d /tmp/agent-runners-selfupdate.XXXXXX)"
  RUNS+=("$rt")
  (
    export PATH="$STUB:$PATH" STUB_LOG="$TMP/$name/log" STUB_ARCHIVE="$TMP/kadmo-runners.tar.gz" STUB_ETAG="0123abcd"
    AGENT_USER="$(id -un)"
    export AGENT_USER AGENT_HOME="$home" RUNNERS_TMP="$rt" RUNNERS_REF="main"
    export LOG_FILE="$TMP/$name/legacy.log" KADMO_BRIDGE_LOG_FILE="$TMP/$name/kadmo.log"
    export KADMO_BRIDGE_AGENTS="$TMP/agents.list" SKIP_KNOWLEDGE_PACKS=1 SKIP_CLAUDE_CODE_UPDATE=1
    for kv in "$@"; do export "${kv?}"; done
    log() { printf '[legacy] %s\n' "$*" >> "$LOG_FILE"; }
    # shellcheck source=../lib-refresh.sh
    . "$BASE/lib-refresh.sh"
    _kb_legacy_sb_refresh_server_cli() { echo "legacy-1" >> "$STUB_LOG.calls"; }
    sb_refresh_server_cli > "$STUB_LOG.out" 2>&1
    echo "rc1=$?" >> "$STUB_LOG.calls"
    case "$(declare -f sb_refresh_base_artifacts)" in
      *kadmo-2*) sb_refresh_base_artifacts "$RUNNERS_TMP/base" "$RUNNERS_REF" ;;
      *SB_UPDATED_MARKER*) echo "legacy-2 (not called)" >> "$STUB_LOG.calls" ;;
      *) echo "unknown-2" >> "$STUB_LOG.calls" ;;
    esac
    printf '%s\n' "${RUNNERS_COMMIT:-}" > "$STUB_LOG.commit"
    printf '%s\n' "$LOG_FILE" > "$STUB_LOG.logfile"
  )
}
calls() { cat "$TMP/$1/log.calls" 2>/dev/null; }
has() { grep -qxF -- "$2" "$TMP/$1/log.calls" 2>/dev/null; }

printf '# test list\nagent-3   # the first one\n\n' > "$TMP/agents.list"

# ── 1. a listed agent: Kadmo's runners take over both entry points ───────────
run_case listed 'AGENT_NAME=agent-3\nAGENT_TOKEN=tok-agent-3\nPORTAL_URL=https://app.kadmo.ai\n'
has listed "kadmo-1 rc=3" && ok "listed agent: the first entry point runs Kadmo's cutover" || bad "listed agent: Kadmo's first entry point did not run ($(calls listed | tr '\n' ' '))"
has listed "legacy-1" && bad "listed agent: the legacy first entry point ran too" || ok "listed agent: the legacy first entry point did not run"
grep -q "^kadmo-2 /tmp/agent-runners-selfupdate\.[^ ]*/base main$" "$TMP/listed/log.calls" \
  && ok "listed agent: the wrapper's second call reaches Kadmo's entry point" || bad "listed agent: second call ($(calls listed | tr '\n' ' '))"
grep -qx "https://app.kadmo.ai/api/agents/runners/main.tar.gz" "$TMP/listed/log.url" \
  && ok "listed agent: downloads from the app's runners route at the wrapper's ref" || bad "listed agent: url $(cat "$TMP/listed/log.url" 2>/dev/null)"
grep -qx "Authorization: Bearer tok-agent-3" "$TMP/listed/log.stdin" \
  && ok "listed agent: the agent's token travels as a header on stdin" || bad "listed agent: no bearer header on stdin"
grep -q "tok-agent-3" "$TMP/listed/log.argv" && bad "listed agent: the token is in curl's argv" || ok "listed agent: the token is not in curl's argv"
grep -q "/kadmo-bridge/tree/kadmo-runners-abc123/base$" "$TMP/listed/log.cutover" \
  && ok "listed agent: the cutover sees the downloaded tree (one directory down)" || bad "listed agent: cutover base $(cat "$TMP/listed/log.cutover" 2>/dev/null)"
grep -qx "0123abcd" "$TMP/listed/log.commit" && ok "listed agent: RUNNERS_COMMIT is the served ETag" || bad "listed agent: RUNNERS_COMMIT $(cat "$TMP/listed/log.commit")"
grep -qx "$TMP/listed/kadmo.log" "$TMP/listed/log.logfile" && ok "listed agent: logging moves to Kadmo's update log" || bad "listed agent: LOG_FILE $(cat "$TMP/listed/log.logfile")"
grep -q "kadmo bridge: handing over to Kadmo's runners (0123abcd) from https://app.kadmo.ai" "$TMP/listed/log.out" \
  && ok "listed agent: the job's output says it handed over" || bad "listed agent: output $(cat "$TMP/listed/log.out")"

# ── 2. an agent the list does not name: unchanged ────────────────────────────
run_case unlisted 'AGENT_NAME=agent-2\nAGENT_TOKEN=tok-agent-2\n'
has unlisted "legacy-1" && ok "unlisted agent: the legacy first entry point runs" || bad "unlisted agent: ($(calls unlisted | tr '\n' ' '))"
has unlisted "legacy-2 (not called)" && ok "unlisted agent: the second entry point stays this repository's" || bad "unlisted agent: second ($(calls unlisted | tr '\n' ' '))"
[ ! -e "$TMP/unlisted/log.url" ] && ok "unlisted agent: nothing is downloaded" || bad "unlisted agent: curl was called"

# ── 3. the app refuses: unchanged ────────────────────────────────────────────
run_case refused 'AGENT_NAME=agent-3\nAGENT_TOKEN=tok-agent-3\n' STUB_CODE=401
has refused "legacy-1" && has refused "legacy-2 (not called)" && ok "refused (401): this repository's refresh runs" || bad "refused: ($(calls refused | tr '\n' ' '))"
grep -q "answered 401" "$TMP/refused/log.out" && ok "refused (401): the job's output says why" || bad "refused: output $(cat "$TMP/refused/log.out")"
[ ! -e "$TMP/refused/log.cutover" ] && ok "refused (401): no cutover" || bad "refused: the cutover ran"

# ── 4. not root, and 5. not the self-update wrapper: unchanged, nothing fetched ──
run_case nonroot 'AGENT_NAME=agent-3\nAGENT_TOKEN=tok-agent-3\n' STUB_UID=1000
has nonroot "legacy-1" && [ ! -e "$TMP/nonroot/log.url" ] && ok "not root: unchanged, nothing fetched" || bad "not root: ($(calls nonroot | tr '\n' ' '))"
other="$(mktemp -d /tmp/other-caller.XXXXXX)"; RUNS+=("$other")
run_case othercaller 'AGENT_NAME=agent-3\nAGENT_TOKEN=tok-agent-3\n' RUNNERS_TMP="$other"
has othercaller "legacy-1" && [ ! -e "$TMP/othercaller/log.url" ] && ok "another caller of the lib: unchanged, nothing fetched" || bad "other caller: ($(calls othercaller | tr '\n' ' '))"

# ── 6. `*` names every agent ─────────────────────────────────────────────────
printf '*\n' > "$TMP/agents-all.list"
run_case star 'AGENT_NAME=agent-4\nAGENT_TOKEN=tok-agent-4\n' KADMO_BRIDGE_AGENTS="$TMP/agents-all.list"
has star "kadmo-1 rc=3" && ok "a '*' list: any agent hands over" || bad "star: ($(calls star | tr '\n' ' '))"

# ── 7. the env file's other forms: quoted values, the old names ──────────────
run_case oldnames 'export SIDEBUTTON_AGENT_NAME="agent-3"\nSIDEBUTTON_AGENT_TOKEN="tok-old"'
has oldnames "kadmo-1 rc=3" && ok "old names, quoted, no trailing newline: the fence and the token are read" || bad "old names: ($(calls oldnames | tr '\n' ' '))"
grep -qx "Authorization: Bearer tok-old" "$TMP/oldnames/log.stdin" && ok "old names: SIDEBUTTON_AGENT_TOKEN is the fallback token" || bad "old names: header $(cat "$TMP/oldnames/log.stdin" 2>/dev/null)"

# ── 8. the origin: only Kadmo's own https origins come from the env file ─────
run_case evil 'AGENT_NAME=agent-3\nAGENT_TOKEN=t\nPORTAL_URL=https://evil.example.com\n'
grep -qx "https://app.kadmo.ai/api/agents/runners/main.tar.gz" "$TMP/evil/log.url" && ok "a foreign PORTAL_URL falls back to https://app.kadmo.ai" || bad "evil: url $(cat "$TMP/evil/log.url" 2>/dev/null)"
run_case lookalike 'AGENT_NAME=agent-3\nAGENT_TOKEN=t\nPORTAL_URL=https://kadmo.ai.evil.com\n'
grep -qx "https://app.kadmo.ai/api/agents/runners/main.tar.gz" "$TMP/lookalike/log.url" && ok "a look-alike PORTAL_URL falls back to https://app.kadmo.ai" || bad "lookalike: url $(cat "$TMP/lookalike/log.url" 2>/dev/null)"
run_case testapp 'AGENT_NAME=agent-3\nAGENT_TOKEN=t\nPORTAL_URL=https://app.test.kadmo.ai/\n'
grep -qx "https://app.test.kadmo.ai/api/agents/runners/main.tar.gz" "$TMP/testapp/log.url" && ok "a Kadmo PORTAL_URL is used (trailing slash dropped)" || bad "testapp: url $(cat "$TMP/testapp/log.url" 2>/dev/null)"

# ── 9. an archive without the cutover: unchanged ─────────────────────────────
run_case nocut 'AGENT_NAME=agent-3\nAGENT_TOKEN=t\n' STUB_ARCHIVE="$TMP/kadmo-runners-nocut.tar.gz"
has nocut "legacy-1" && has nocut "legacy-2 (not called)" && ok "an archive with no cutover: this repository's refresh runs" || bad "nocut: ($(calls nocut | tr '\n' ' '))"

# ── 10. the env file through a link: fails closed ────────────────────────────
mkdir -p "$TMP/linked/home"
printf 'AGENT_NAME=agent-3\nAGENT_TOKEN=t\n' > "$TMP/linked/real-env"
run_case linked ''
rm -f "$TMP/linked/home/.agent-env"; ln -s "$TMP/linked/real-env" "$TMP/linked/home/.agent-env"
rm -f "$TMP/linked/log."*
(
  export PATH="$STUB:$PATH" STUB_LOG="$TMP/linked/log" STUB_ARCHIVE="$TMP/kadmo-runners.tar.gz"
  AGENT_USER="$(id -un)"
  export AGENT_USER AGENT_HOME="$TMP/linked/home" RUNNERS_TMP="${RUNS[-1]}" RUNNERS_REF=main
  export LOG_FILE="$TMP/linked/legacy.log" KADMO_BRIDGE_AGENTS="$TMP/agents.list"
  log() { :; }
  . "$BASE/lib-refresh.sh"
  _kb_legacy_sb_refresh_server_cli() { echo "legacy-1" >> "$STUB_LOG.calls"; }
  sb_refresh_server_cli >/dev/null 2>&1
)
has linked "legacy-1" && [ ! -e "$TMP/linked/log.url" ] && ok "an env file behind a link is not read: unchanged" || bad "linked: ($(calls linked | tr '\n' ' '))"

# ── 11. syntax ───────────────────────────────────────────────────────────────
bash -n "$BASE/lib-kadmo-bridge.sh" && bash -n "$BASE/lib-refresh.sh" && ok "bash -n: the bridge and lib-refresh.sh" || bad "bash -n failed"

if [ "$fail" = 0 ]; then echo "PASS: test-kadmo-bridge"; else echo "FAILED: test-kadmo-bridge"; fi
exit "$fail"
