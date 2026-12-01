#!/usr/bin/env bash
# base/lib-kadmo-bridge.sh — the bridge from these runners to Kadmo's (D-1).
#
# An agent provisioned before the rename updates only through its installed wrapper,
# /usr/local/bin/sb-self-update. That wrapper can download only THIS repository (its
# root-owned /etc/sidebutton/installed names it), sources lib.sh and lib-refresh.sh from
# the download, and calls two entry points: sb_refresh_server_cli, then
# sb_refresh_base_artifacts. Kadmo's runners define those same two names in their
# base/lib-cutover.sh and move the agent onto Kadmo's runtime and names from inside
# them, but they are private: the Kadmo app serves them only to an agent, with the
# agent's own token.
#
# This file, sourced at the end of lib-refresh.sh, wraps the first entry point. Inside
# the self-update wrapper (root, its RUNNERS_TMP), on an agent that
# base/kadmo-bridge.agents names, it downloads Kadmo's runners from the app the agent
# reports to — GET <PORTAL_URL>/api/agents/runners/<ref>.tar.gz with the agent's token,
# exactly as Kadmo's own kadmo-self-update does — sources their lib.sh and
# lib-refresh.sh (which redefine BOTH entry points) and calls the redefined one. The
# cutover then schedules itself outside the runtime and runs once this job has ended;
# the wrapper's second call reaches Kadmo's entry point too, which stops there (the
# cutover's own run refreshes the agent afterwards).
#
# Every other agent, every other caller of this lib, and every failure before the
# handover run this repository's refresh exactly as before.

_KB_BASE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
KADMO_BRIDGE_AGENTS="${KADMO_BRIDGE_AGENTS:-$_KB_BASE/kadmo-bridge.agents}"

_kb_say() {
  log "kadmo bridge: $*"
  echo "sb-self-update: kadmo bridge: $*"
}

# _kb_env <key> — the key's value in the agent's ~/.agent-env, quotes stripped. Parsed,
# never sourced: root must not execute a file the agent user can write. Only a regular
# file, never through a link, and the read is bounded (as kadmo-self-update reads it).
_kb_env() {
  local f="${AGENT_HOME:-/home/${AGENT_USER:-agent}}/.agent-env"
  [ -f "$f" ] && [ ! -L "$f" ] && [ -r "$f" ] || return 0
  timeout 10 sed -n "s/^[[:space:]]*\(export[[:space:]]\{1,\}\)\{0,1\}$1=//p" "$f" | tail -1 | tr -d '\r' \
    | sed -e 's/[[:space:]]*$//' -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'$/\1/"
}

# _kb_wanted — this is the self-update wrapper's run, as root, on an agent the list
# names (one AGENT_NAME per line, `#` comments; `*` names every agent). No pipelines:
# the wrapper runs under pipefail, where an early-exiting grep can fail a match.
_kb_wanted() {
  local name line
  [ "$(id -u 2>/dev/null)" = 0 ] || return 1
  case "${RUNNERS_TMP:-}" in /tmp/agent-runners-selfupdate.*) [ -d "$RUNNERS_TMP" ] || return 1 ;; *) return 1 ;; esac
  [ -f "$KADMO_BRIDGE_AGENTS" ] && [ -r "$KADMO_BRIDGE_AGENTS" ] || return 1
  name="$(_kb_env AGENT_NAME)"
  [ -n "$name" ] || name="$(_kb_env SIDEBUTTON_AGENT_NAME)"
  [ -n "$name" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%%#*}"
    line="${line//[[:space:]]/}"
    [ -n "$line" ] || continue
    if [ "$line" = '*' ] || [ "$line" = "$name" ]; then return 0; fi
  done < "$KADMO_BRIDGE_AGENTS"
  return 1
}

# _kb_handover — download Kadmo's runners and source them. 0: both entry points are
# Kadmo's now. 1: nothing was sourced, this repository's refresh runs.
_kb_handover() {
  local dir token origin ref code etag tree hit
  dir="${RUNNERS_TMP}/kadmo-bridge"
  token="$(_kb_env KADMO_AGENT_TOKEN)"
  [ -n "$token" ] || token="$(_kb_env AGENT_TOKEN)"
  [ -n "$token" ] || token="$(_kb_env SIDEBUTTON_AGENT_TOKEN)"
  if [ -z "$token" ]; then
    _kb_say "no agent token in ~/.agent-env — staying on these runners"
    return 1
  fi
  # Root sources what this origin serves, so only Kadmo's own https origins are taken
  # from the agent-writable env file (as kadmo-self-update).
  origin="$(_kb_env PORTAL_URL)"
  origin="${origin%/}"
  [[ "$origin" =~ ^https://([a-z0-9-]+\.)*kadmo\.ai$ ]] || origin="https://app.kadmo.ai"
  ref="${RUNNERS_REF:-main}"
  if ! { rm -rf "$dir" && mkdir -p "$dir/tree"; }; then
    _kb_say "no scratch directory — staying on these runners"
    return 1
  fi
  # The token travels as a header read from stdin, never in argv.
  code="$(printf 'Authorization: Bearer %s\n' "$token" \
    | curl -4 -sS -o "$dir/runners.tar.gz" -D "$dir/headers" -w '%{http_code}' -H @- \
        --connect-timeout 10 --max-time 300 "${origin}/api/agents/runners/${ref}.tar.gz" 2>/dev/null)" || true
  if [ "$code" != 200 ]; then
    _kb_say "${origin} answered ${code:-nothing} for Kadmo's runners — staying on these runners"
    rm -rf "$dir"
    return 1
  fi
  if ! tar -xz -C "$dir/tree" -f "$dir/runners.tar.gz" 2>/dev/null; then
    _kb_say "the archive from ${origin} did not extract — staying on these runners"
    rm -rf "$dir"
    return 1
  fi
  # The tree is found by its base/lib-cutover.sh, at the top of the archive or one
  # directory down (a source archive has one top-level directory).
  if [ -r "$dir/tree/base/lib-cutover.sh" ]; then
    tree="$dir/tree"
  else
    hit="$(find "$dir/tree" -mindepth 3 -maxdepth 3 -path '*/base/lib-cutover.sh' -print 2>/dev/null)"
    if [ -z "$hit" ] || [ "$(printf '%s\n' "$hit" | wc -l)" != 1 ]; then
      _kb_say "the archive from ${origin} holds no cutover — staying on these runners"
      rm -rf "$dir"
      return 1
    fi
    tree="$(dirname "$(dirname "$hit")")"
  fi
  if [ ! -r "$tree/base/lib.sh" ] || [ ! -r "$tree/base/lib-refresh.sh" ]; then
    _kb_say "the archive from ${origin} is not a runners tree — staying on these runners"
    rm -rf "$dir"
    return 1
  fi
  # The served commit (the ETag, else X-Runners-Commit), for Kadmo's markers.
  etag="$(sed -n 's/^[Ee][Tt][Aa][Gg]:[[:space:]]*//p' "$dir/headers" | tail -1 | tr -d '\r"')"
  etag="${etag#W/}"
  [ -n "$etag" ] || etag="$(sed -n 's/^[Xx]-[Rr]unners-[Cc]ommit:[[:space:]]*//p' "$dir/headers" | tail -1 | tr -d '\r"')"
  case "$etag" in ''|*[!A-Za-z0-9._-]*) etag="unknown" ;; esac
  rm -f "$dir/runners.tar.gz" "$dir/headers"

  _kb_say "handing over to Kadmo's runners (${etag}) from ${origin}"
  RUNNERS_COMMIT="$etag"
  export RUNNERS_COMMIT
  # From here every line logs where Kadmo's updater logs.
  LOG_FILE="${KADMO_BRIDGE_LOG_FILE:-/var/log/kadmo-update.log}"
  export LOG_FILE
  # shellcheck source=/dev/null
  . "$tree/base/lib.sh"
  # shellcheck source=/dev/null
  . "$tree/base/lib-refresh.sh"
  if ! declare -F kadmo_cutover >/dev/null; then
    _kb_say "Kadmo's runners define no cutover — staying on these runners"
    return 1
  fi
  case "$(declare -f sb_refresh_server_cli)" in
    *_kb_handover*) _kb_say "Kadmo's runners did not take over the entry points — staying on these runners"; return 1 ;;
  esac
  return 0
}

# The wrap: only once, and only around this repository's own entry point.
if declare -F sb_refresh_server_cli >/dev/null && ! declare -F _kb_legacy_sb_refresh_server_cli >/dev/null; then
  eval "_kb_legacy_$(declare -f sb_refresh_server_cli)"
  sb_refresh_server_cli() {
    if _kb_wanted && _kb_handover; then
      # Kadmo's entry point now (base/lib-cutover.sh): the cutover, scheduled or done.
      sb_refresh_server_cli "$@"
      return
    fi
    _kb_legacy_sb_refresh_server_cli "$@"
  }
fi
