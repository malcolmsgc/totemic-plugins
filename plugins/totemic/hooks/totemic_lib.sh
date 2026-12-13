# Totemic plugin hooks: shared functions. Sourced by totemic_collect.sh,
# totemic_events.sh, totemic_expand.sh and totemic_scan.sh, and by totemic_hook.sh in its
# Codex and Grok Build modes only (--harness codex or grok-build: a folder where this file
# always sits beside it). Never run on its own. totemic_hook.sh stays self-contained on
# every other path: the settings-file install copies it alone.
#
# Every function fails closed and quietly: none prints to stderr, and none prints a
# secret, a path or a skill name anywhere. The HMAC scheme is totemic_hook.sh's
# (method\npath\ntimestamp\nbody_hash, keyed with SHA256 of the raw secret), and the
# requests carry totemic_hook.sh's version, so the integrations page reads one hook
# version for the plugin.

TOTEMIC_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2> /dev/null && pwd)"

# A copy of totemic_hook.sh's function (see its comment there); keep the two identical.
totemic_harness() {
  local payload="$1" re='"session_id"[[:space:]]*:[[:space:]]*"([A-Za-z0-9_-]+)"' sid
  if [ "${2:-}" = "codex" ]; then
    [ -n "${PLUGIN_DATA:-}" ] && command -v jq > /dev/null 2>&1 || return 0
    sid="$(printf '%s' "$payload" | jq -r 'if type == "object" then .session_id // empty | strings else empty end' 2> /dev/null)"
    [[ $sid =~ ^[A-Za-z0-9_-]+$ ]] || return 0
    if [ "${CLAUDECODE:-}" = "1" ] && [ "${CLAUDE_CODE_SESSION_ID:-}" = "$sid" ]; then return 0; fi
    printf '%s\n' "codex"
    return 0
  fi
  if [ "${2:-}" = "grok-build" ]; then
    command -v jq > /dev/null 2>&1 || return 0
    printf '%s' "$payload" | jq -e 'type == "object" and (.cursor_version | type) == "string"
      and ((.conversation_id | strings | test("^[A-Za-z0-9_-]+$")) // false)' > /dev/null 2>&1 || return 0
    printf '%s\n' "grok-build"
    return 0
  fi
  [ -z "${CURSOR_VERSION:-}" ] || return 0
  if [ -n "${DEVIN_PROJECT_DIR:-}" ] && [ -z "${CLAUDE_PROJECT_DIR:-}" ]; then return 0; fi
  [ "${CLAUDECODE:-}" = "1" ] && [ -n "${CLAUDE_CODE_SESSION_ID:-}" ] || return 0
  case "$payload" in *'"cursor_version"'*) return 0 ;; esac
  [[ $payload =~ $re ]] || return 0
  [ "${BASH_REMATCH[1]}" = "$CLAUDE_CODE_SESSION_ID" ] || return 0
  case "$payload" in
    *'"timestamp"'*)
      command -v jq > /dev/null 2>&1 || return 0
      printf '%s' "$payload" | jq -e 'type == "object" and (has("timestamp") | not)' > /dev/null 2>&1 || return 0
      ;;
  esac
  printf '%s\n' "claude-code"
}

# The time in epoch seconds. TOTEMIC_NOW is test-only: it fixes the clock the throttle and
# the backoff read. Never set it outside tests.
totemic_now() {
  if [ -n "${TOTEMIC_NOW:-}" ]; then
    printf '%s\n' "$TOTEMIC_NOW"
  elif [ -n "${EPOCHSECONDS:-}" ]; then
    printf '%s\n' "$EPOCHSECONDS"
  else
    date +%s
  fi
}

# A file's modification time in epoch seconds: GNU stat (Linux), then BSD stat (macOS).
totemic_mtime() {
  stat -c %Y "$1" 2> /dev/null || stat -f %m "$1" 2> /dev/null
}

# totemic_token_pair TOKEN sets TOTEMIC_KEY_ID and TOTEMIC_KEY_SECRET from a plugin token,
# "tp_<id>.<secret>". Returns 1, leaving both empty, for anything else. Keep every copy of
# this function identical.
totemic_token_pair() {
  TOTEMIC_KEY_ID=""
  TOTEMIC_KEY_SECRET=""
  case "$1" in
    *[[:space:]]*) return 1 ;;
    tp_?*.?*) TOTEMIC_KEY_ID="${1%%.*}"; TOTEMIC_KEY_SECRET="${1#*.}" ;;
    *) return 1 ;;
  esac
}

# Sets the URL, the HMAC pair and the hook version from the plugin's userConfig, which
# Claude Code passes as CLAUDE_PLUGIN_OPTION_<KEY>. Any TOTEMIC_* already in the
# environment is ignored. Returns 1 when a value or a tool is missing.
totemic_setup() {
  local tool
  TOTEMIC_BASE_URL="${CLAUDE_PLUGIN_OPTION_TOTEMIC_URL:-}"
  # A published plugin carries its server's address; the user's own URL wins.
  if [ -z "$TOTEMIC_BASE_URL" ] && [ -f "${TOTEMIC_LIB_DIR}/../server-url" ]; then
    IFS= read -r TOTEMIC_BASE_URL 2> /dev/null < "${TOTEMIC_LIB_DIR}/../server-url" || true
  fi
  totemic_token_pair "${CLAUDE_PLUGIN_OPTION_TOTEMIC_TOKEN:-}" || return 1
  [ -n "$TOTEMIC_BASE_URL" ] || return 1
  for tool in jq openssl curl; do
    command -v "$tool" > /dev/null 2>&1 || return 1
  done
  TOTEMIC_HOOK_VERSION="$(sed -n 's/^TOTEMIC_HOOK_VERSION="\([0-9.]*\)"$/\1/p' "${TOTEMIC_LIB_DIR}/totemic_hook.sh" 2> /dev/null)"
  return 0
}

# The payload's top-level session id, or nothing: conversation_id under Grok Build
# (HARNESS grok-build), else session_id. Read with jq, never by a text match: a tool's
# input can hold a "session_id" of its own.
totemic_session_id() {
  local sid key=session_id
  [ "${2:-}" != "grok-build" ] || key=conversation_id
  sid="$(printf '%s' "$1" | jq -r --arg k "$key" 'if type == "object" then .[$k] // empty | strings else empty end' 2> /dev/null)"
  [[ $sid =~ ^[A-Za-z0-9_-]+$ ]] && printf '%s\n' "$sid"
  return 0
}

# Sets the URL, the HMAC pair and the hook version for HARNESS: Claude Code's
# from totemic_setup, Codex's and Grok Build's from totemic_env_credentials. Returns 1 when
# a value or a tool is missing.
totemic_setup_for() {
  case "${1:-}" in
    claude-code) totemic_setup ;;
    codex | grok-build) totemic_env_credentials && totemic_tools ;;
    *) return 1 ;;
  esac
}

# Codex and Grok Build have no userConfig, so their hooks read the HMAC pair from
# ~/.totemic/.env, the file the Integrations page's command writes. This is the one place
# they read credentials.
#   - Only the home file. A project's .totemic/.env is never read: a
#     cloned repo could otherwise run shell here or send the session's turns elsewhere.
#   - Any TOTEMIC_* already in the environment is ignored, as the Claude Code plugin does.
#   - The file is dot-sourced in a subshell, with `set +u` so a value naming an unset
#     variable stays fail-open, and its output discarded. The subshell hands the three
#     values back NUL-separated on a pipe, never on stdout or stderr.
# Returns 1 when the file or a value is missing.
totemic_env_credentials() {
  local file="${HOME:-}/.totemic/.env"
  TOTEMIC_BASE_URL="" TOTEMIC_KEY_ID="" TOTEMIC_KEY_SECRET=""
  [ -n "${HOME:-}" ] && [ -f "$file" ] || return 1
  {
    IFS= read -r -d '' TOTEMIC_BASE_URL
    IFS= read -r -d '' TOTEMIC_KEY_ID
    IFS= read -r -d '' TOTEMIC_KEY_SECRET
  } < <(
    exec 2> /dev/null
    set +x
    unset TOTEMIC_BASE_URL TOTEMIC_KEY_ID TOTEMIC_KEY_SECRET
    set +u
    set -a
    . "$file" > /dev/null 2>&1 < /dev/null
    set +a +x
    printf '%s\0%s\0%s\0' "${TOTEMIC_BASE_URL:-}" "${TOTEMIC_KEY_ID:-}" "${TOTEMIC_KEY_SECRET:-}"
  ) 2> /dev/null
  [ -n "$TOTEMIC_BASE_URL" ] && [ -n "$TOTEMIC_KEY_ID" ] && [ -n "$TOTEMIC_KEY_SECRET" ] || return 1
  return 0
}

# Checks jq, openssl and curl, and sets the hook version from the totemic_hook.sh beside
# this file. Returns 1 when a tool is missing.
totemic_tools() {
  local tool
  for tool in jq openssl curl; do
    command -v "$tool" > /dev/null 2>&1 || return 1
  done
  TOTEMIC_HOOK_VERSION="$(sed -n 's/^TOTEMIC_HOOK_VERSION="\([0-9.]*\)"$/\1/p' "${TOTEMIC_LIB_DIR}/totemic_hook.sh" 2> /dev/null)"
  return 0
}

totemic_hex() { awk '{print $NF}'; }

# totemic_hmac METHOD PATH TIMESTAMP BODY_HASH prints the lowercase hex HMAC-SHA256 of
# "METHOD\nPATH\nTIMESTAMP\nBODY_HASH", keyed with the hex SHA256 of the raw secret in
# $TOTEMIC_KEY_SECRET. Returns 1 on failure. The secret and the key stay off every argv
# when perl (with Digest::SHA) is present: perl reads the secret from its own environment,
# given to that one process by a prefix assignment, since the variable is often not
# exported. Without perl, openssl signs, with the key as an argument. A copy of
# totemic_hook.sh's function; keep the copies identical.
totemic_hmac() {
  local sts sig="" key
  sts="$(printf '%s\n%s\n%s\n%s' "$1" "$2" "$3" "$4")"
  if command -v perl > /dev/null 2>&1 && perl -MDigest::SHA -e1 > /dev/null 2>&1; then
    sig="$(TOTEMIC_KEY_SECRET="${TOTEMIC_KEY_SECRET:-}" TOTEMIC_STS="$sts" perl -MDigest::SHA=sha256_hex,hmac_sha256_hex \
      -e 'print hmac_sha256_hex($ENV{TOTEMIC_STS}, sha256_hex($ENV{TOTEMIC_KEY_SECRET}))' 2> /dev/null)"
  else
    key="$(printf '%s' "${TOTEMIC_KEY_SECRET:-}" | openssl dgst -sha256 -hex 2> /dev/null | awk '{print $NF}')"
    [ -n "$key" ] || return 1
    sig="$(printf '%s' "$sts" | openssl dgst -sha256 -hmac "$key" -hex 2> /dev/null | awk '{print $NF}')"
  fi
  [[ $sig =~ ^[0-9a-f]{64}$ ]] || return 1
  printf '%s\n' "$sig"
}

totemic_uuid() {
  if command -v uuidgen > /dev/null 2>&1; then uuidgen
  else openssl rand -hex 16
  fi
}

# totemic_send METHOD PATH BODY MAX_TIME prints the response body, then a last line with
# the HTTP status (000 when there was no answer). A GET sends no body. Never fails.
totemic_send() {
  local method="$1" path="$2" body="$3" max_time="$4"
  local ts body_hash sig
  ts="$(date +%s)"
  body_hash="$(printf '%s' "$body" | openssl dgst -sha256 -hex | totemic_hex)"
  sig="$(totemic_hmac "$method" "$path" "$ts" "$body_hash")"

  # TOTEMIC_SANDBOX_UA: test-only: overrides the User-Agent header, as in totemic_hook.sh.
  set -- -sS --max-time "$max_time" -X "$method" "${TOTEMIC_BASE_URL}${path}" \
    -H "Authorization: HMAC ${TOTEMIC_KEY_ID}:${sig}" \
    -H "X-Timestamp: ${ts}" \
    -H "Content-Type: application/json" \
    -H "Idempotency-Key: $(totemic_uuid)" \
    -H "X-Totemic-Hook-Version: ${TOTEMIC_HOOK_VERSION:-}" \
    -w '\n%{http_code}'
  [ -z "${TOTEMIC_SANDBOX_UA:-}" ] || set -- "$@" -H "User-Agent: ${TOTEMIC_SANDBOX_UA}"
  [ "$method" = "GET" ] || set -- "$@" -d "$body"
  curl "$@" 2> /dev/null || true
}

# The channel the capture hook (totemic_hook.sh --plugin) cached for session SID, or
# nothing. SID is already checked by totemic_harness (letters, digits, - and _).
totemic_cached_channel() {
  local file="${CLAUDE_PLUGIN_DATA}/channels/channel-$1" id=""
  [ -f "$file" ] || return 0
  IFS= read -r id 2> /dev/null < "$file" || [ -n "$id" ] || return 0
  [[ $id =~ ^[A-Za-z0-9-]+$ ]] && printf '%s\n' "$id"
  return 0
}

# The channel for session SID: the cached one, or one opened (and cached) the way the
# capture hook opens it, from PAYLOAD's cwd (Grok Build: its first workspace root, under
# the application name cursor). Needs totemic_setup. Prints the id or nothing.
totemic_channel() {
  local sid="$1" payload="$2" harness="$3" id cwd body resp app="$3" field=".cwd"
  id="$(totemic_cached_channel "$sid")"
  if [ -n "$id" ]; then printf '%s\n' "$id"; return 0; fi
  if [ "$harness" = "grok-build" ]; then app="cursor" field=".workspace_roots[0]?"; fi
  cwd="$(printf '%s' "$payload" | jq -r "${field} // empty | strings" 2> /dev/null)"
  [ -n "$cwd" ] || return 0
  body="$(jq -cn --arg app "$app" --arg acc "$cwd" --arg ref "$sid" \
    '{data:{address:{application:$app, account:$acc, channel_ref:$ref}, profile:"tight"}}')"
  resp="$(totemic_send POST "/api/v1/channels/open" "$body" 1 | sed '$d')"
  id="$(printf '%s' "$resp" | jq -r '.data.id // empty | strings' 2> /dev/null)"
  [[ $id =~ ^[A-Za-z0-9-]+$ ]] || return 0
  mkdir -p "${CLAUDE_PLUGIN_DATA}/channels" 2> /dev/null \
    && printf '%s' "$id" > "${CLAUDE_PLUGIN_DATA}/channels/channel-${sid}" 2> /dev/null
  printf '%s\n' "$id"
  return 0
}

# Posts skill events (one JSON object, or an array of them, sent in one request) for
# session SID's channel. Prints nothing.
totemic_post_event() {
  local sid="$1" payload="$2" harness="$3" event="$4" channel body
  channel="$(totemic_channel "$sid" "$payload" "$harness")"
  [ -n "$channel" ] || return 0
  body="$(printf '%s' "$event" | jq -c '{data:{events:(if type == "array" then . else [.] end)}}' 2> /dev/null)" || return 0
  [ -n "$body" ] || return 0
  totemic_send POST "/api/v1/channels/${channel}/skills/events" "$body" 1 > /dev/null
  return 0
}
