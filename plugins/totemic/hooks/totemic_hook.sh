#!/usr/bin/env bash
# Totemic hook — pushes harness conversation content to Totemic.
# Shared across Claude Code / Codex / Grok Build (formerly Cursor). Under Grok Build's
# import of Claude Code hooks it stays silent (see the Cursor guard below).
# The Totemic Claude Code plugin ships this same file as hooks/totemic_hook.sh and runs
# it with --plugin (see "Plugin mode" below). The settings-file install runs it alone.
#
# Reads one JSON object on stdin (the harness hook payload), computes a
# channel address, opens-or-resumes the channel once (cached), and POSTs
# the turn content to the Totemic REST contract with HMAC auth.
#
# GOOD-CITIZEN CONTRACT:
#   - fail-open: never block the turn on a Totemic error
#   - never retry-storm: zero retries by default
#   - bounded timeout
# So: every failure path exits 0 (the harness turn proceeds regardless).
#
# Hook version, sent with every request so the server can tell whether this hook is
# current. Bump it on EVERY edit to this file, comments included.
# patch = fix, no visible behaviour change · minor = new behaviour or request field
# · major = the server must handle old and new differently.
# The server parses this line: keep its exact one-line shape.
TOTEMIC_HOOK_VERSION="1.10.0"

# --version: answer BEFORE .env sourcing, the credential guards, the tool check and
# the stdin read, so it works on a machine with none of those (and never blocks).
case " $* " in *" --version "*) printf '%s\n' "$TOTEMIC_HOOK_VERSION"; exit 0 ;; esac

set -u

# Read the payload FIRST, so the Cursor guard below runs before the .env
# sourcing and the credential guards. The distinctive name makes a clash with a line in a
# user's .env (dot-sourced with `set -a`) unlikely; it does not make one impossible.
_totemic_input="$(cat)"

# ---- the harness allowlist ----
# totemic_harness PAYLOAD prints the harness this process runs under, from an allowlist
# of recognised ones ("claude-code" today; Claude-compatible harnesses join once each is
# checked), or nothing. Claude Code exports CLAUDECODE=1 and CLAUDE_CODE_SESSION_ID,
# equal to the payload's session_id, to every hook; a harness started from a Claude Code
# terminal inherits both but has its own session id, so the equality fails. The negative
# guards below (Cursor, Devin, Copilot CLI) apply too. The env checks come first and the
# payload is read without jq, so a hook that must be cheap can call it on every event;
# jq runs only for a payload that holds a "timestamp" key somewhere. Fails closed.
# Used by --plugin mode only. A copy lives in the plugin's totemic_lib.sh, which the
# plugin's other hooks source; keep the two identical.
# With a second argument `codex` (the Codex hooks plugin runs --harness codex):
# Codex sets nothing that names it, so the command names the harness. It prints "codex"
# when PLUGIN_DATA is set and jq reads a top-level session_id in the usual charset, unless
# this is a Claude Code hook (CLAUDECODE=1 and CLAUDE_CODE_SESSION_ID equal to that id):
# Codex started from a Claude Code shell inherits both, with another session id.
# With `grok-build` (the hooks the Grok Build installer writes to ~/.cursor/hooks.json):
# it prints "grok-build" when jq reads a top-level string cursor_version and a top-level
# conversation_id in the usual charset. Grok Build's Terminal UI sends neither.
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

# ---- Plugin mode: a refused token ----
# --plugin only. These hooks run async, so what they print never reaches the user: a
# refused token is put on record for totemic_notice.sh to report. The record's first line
# is the refused key's id, never a secret ("-" for a value that is not a token).
totemic_refused() {
  # Grok Build's hooks read ~/.totemic/.env and have no notice hook to report this.
  [ -n "$_totemic_plugin" ] && [ -z "$_totemic_grok" ] || return 0
  local record="${CLAUDE_PLUGIN_DATA}/token-refused" id="${TOTEMIC_KEY_ID:--}" first=""
  if [ -f "$record" ]; then IFS= read -r first 2> /dev/null < "$record" || true; fi
  [ "$first" != "$id" ] || return 0
  mkdir -p "$CLAUDE_PLUGIN_DATA" 2> /dev/null && printf '%s\n' "$id" 2> /dev/null > "$record" || true
  # Saves fail because of the token now, so a waiting allowance notice would misstate why.
  rm -f "${CLAUDE_PLUGIN_DATA}/allowance-full" 2> /dev/null || true
}

# totemic_allowance_full RESPONSE: the save was refused because the person's allowance is
# full (403, code ALLOWANCE_FULL). Puts the server's text on record, in `allowance-full`
# in the plugin's data directory, for totemic_notice.sh to show; claude-code only, the
# harness that has a notice hook. It keeps no new record while `allowance-full.shown`,
# which the notice hook makes when it shows the text, is under a day old, so the text does
# not come back every turn. The text loses its control characters (it ends up in a
# terminal) and is cut to 600 characters; it is written to a temp file and renamed, so the
# notice hook never reads half of it.
totemic_allowance_full() {
  [ "${TOTEMIC_APPLICATION:-}" = "claude-code" ] || return 0
  local record="${CLAUDE_PLUGIN_DATA}/allowance-full" text
  [ -z "$(find "${record}.shown" -maxdepth 0 -mmin -1440 2> /dev/null)" ] || return 0
  text="$(printf '%s' "$1" | sed '$d' | jq -r 'select(.errors[0].code == "ALLOWANCE_FULL")
    | .errors[0].detail // empty | strings | gsub("[\u0001-\u001f\u007f-\u009f]"; "") | .[0:600]' 2> /dev/null)"
  [ -n "$text" ] || return 0
  mkdir -p "$CLAUDE_PLUGIN_DATA" 2> /dev/null || return 0
  printf '%s' "$text" > "${record}.tmp.$$" 2> /dev/null \
    && mv "${record}.tmp.$$" "$record" 2> /dev/null \
    || rm -f "${record}.tmp.$$" 2> /dev/null || true
}

# totemic_allowance_ok RESPONSE: a turn was saved, so the allowance is not full. Clears a
# notice still waiting and the once-a-day marker, so a refusal that comes later is told.
# Called for the contributions POST only: opening a channel succeeds on a full allowance.
totemic_allowance_ok() {
  [ -n "$_totemic_plugin" ] && [ -z "$_totemic_grok" ] || return 0
  case "$(printf '%s' "$1" | tail -n1)" in
    2??) rm -f "${CLAUDE_PLUGIN_DATA}/allowance-full" "${CLAUDE_PLUGIN_DATA}/allowance-full.shown" 2> /dev/null || true ;;
  esac
}

# totemic_judge_token RESPONSE reads totemic_request's output: a refusal goes on record,
# a success clears it, and any other answer says nothing about the token. A 403 for a
# full allowance says nothing about the token either; it goes on record for its own
# notice.
totemic_judge_token() {
  [ -n "$_totemic_plugin" ] && [ -z "$_totemic_grok" ] || return 0
  case "$(printf '%s' "$1" | tail -n1)" in
    2??) rm -f "${CLAUDE_PLUGIN_DATA}/token-refused" 2> /dev/null || true ;;
    401) totemic_refused ;;
    403)
      case "$1" in
        *KEY_CANNOT_SIGN*) totemic_refused ;;
        *) totemic_allowance_full "$1" ;;
      esac
      ;;
  esac
}

# ---- Plugin mode ----
# --plugin: run by the Totemic Claude Code plugin's hooks.json. Only the harness allowlist
# above decides whether to run. The URL and the plugin token come from the plugin's
# userConfig (CLAUDE_PLUGIN_OPTION_*; with no URL set, the plugin's server-url file, which
# a published plugin carries) and override any TOTEMIC_* an old settings snippet left in the
# environment; no .env is sourced (see the config block); the channel cache lives in the
# plugin's data directory, where the plugin's other hooks read it.
_totemic_plugin=""
case " $* " in *" --plugin "*) _totemic_plugin=1 ;; esac
# Set in the --plugin arm only (see "The installation id").
_totemic_variant=""
_totemic_variant_bad=""
# Grok Build mode posts from a detached copy of this script (see "Grok Build: post
# detached"), which needs the arguments the loop below consumes.
_totemic_grok=""
_totemic_argv=("$@")

# ---- Cursor guard ----
# Cursor runs Claude Code hooks from .claude/settings*.json (Settings → Agents →
# Third-Party Imports, on by default). It passes ITS OWN payload unchanged and imports
# only the `hooks` key, never `env`. The Claude Code hook stays silent under
# Cursor, which has its own recipe. Exit before the credential guards, or a Cursor user
# without a .env would see "missing TOTEMIC_BASE_URL" on every event.
# Signals: the payload's "cursor_version" key (Claude Code never sends it), or
# CURSOR_VERSION (set in Cursor's hook environment). The match includes the quotes: a
# prompt that merely mentions the word arrives JSON-escaped (\"cursor_version\") and
# does not match. An explicit --cursor-event or --application means one of our own
# recipes (Cursor's, Codex's), which is never guarded.
case " $* " in
  *" --harness codex "*)
    # ---- Codex mode ----
    # Run by the Codex hooks plugin, which ships totemic_lib.sh beside this file. The lib
    # checks the harness and reads the credentials (totemic_env_credentials: only
    # ~/.totemic/.env, or .env.<variant> when the plugin has a `variant` file; TOTEMIC_* from
    # the environment are ignored). A missing value exits
    # quietly. Comes before the --plugin arm, which would otherwise claim the call.
    . "$(dirname "${BASH_SOURCE[0]}")/totemic_lib.sh" 2>/dev/null || exit 0
    TOTEMIC_APPLICATION="$(totemic_harness "$_totemic_input" codex)"
    [ -n "$TOTEMIC_APPLICATION" ] && [ -n "${CLAUDE_PLUGIN_DATA:-}" ] || exit 0
    totemic_setup_for codex || exit 0
    _totemic_variant="$TOTEMIC_VARIANT"
    TOTEMIC_STATE_DIR="${CLAUDE_PLUGIN_DATA}/channels"
    TOTEMIC_TIMEOUT=2
    _totemic_plugin=1
    ;;
  *" --harness grok-build "*)
    # ---- Grok Build mode ----
    # Run from ~/.cursor/hooks.json, as the Grok Build installer writes it, with
    # --cursor-event naming the event; totemic_lib.sh sits beside this file. Credentials as
    # in Codex mode. The channel cache lives in <this folder>/data, where the
    # other Grok Build hooks read it.
    [ -n "${HOME:-}" ] || exit 0
    . "$(dirname "${BASH_SOURCE[0]}")/totemic_lib.sh" 2>/dev/null || exit 0
    [ -n "$(totemic_harness "$_totemic_input" grok-build)" ] || exit 0
    totemic_setup_for grok-build || exit 0
    _totemic_variant="$TOTEMIC_VARIANT"
    TOTEMIC_APPLICATION="cursor"
    TOTEMIC_STATE_DIR="${TOTEMIC_LIB_DIR}/data/channels"
    TOTEMIC_TIMEOUT=2
    _totemic_plugin=1
    _totemic_grok=1
    ;;
  *" --harness "*) exit 0 ;;
  *" --plugin "*)
    TOTEMIC_APPLICATION="$(totemic_harness "$_totemic_input")"
    [ -n "$TOTEMIC_APPLICATION" ] && [ -n "${CLAUDE_PLUGIN_DATA:-}" ] || exit 0
    TOTEMIC_BASE_URL="${CLAUDE_PLUGIN_OPTION_TOTEMIC_URL:-}"
    _totemic_url_file="$(dirname "${BASH_SOURCE[0]}")/../server-url"
    if [ -z "$TOTEMIC_BASE_URL" ] && [ -f "$_totemic_url_file" ]; then
      IFS= read -r TOTEMIC_BASE_URL 2> /dev/null < "$_totemic_url_file" || true
    fi
    if ! totemic_token_pair "${CLAUDE_PLUGIN_OPTION_TOTEMIC_TOKEN:-}" \
      && [ -n "${CLAUDE_PLUGIN_OPTION_TOTEMIC_TOKEN:-}" ]; then
      totemic_refused
      exit 0
    fi
    TOTEMIC_STATE_DIR="${CLAUDE_PLUGIN_DATA}/channels"
    # A plugin installed under another name carries a `variant` file at its root: one
    # line, one lowercase word. Read as text, never sourced. Anything else in it marks
    # the variant bad, and the installation block then sends no installation id.
    if [ -n "${CLAUDE_PLUGIN_ROOT:-}" ] && [ -e "${CLAUDE_PLUGIN_ROOT}/variant" ]; then
      _totemic_vf="${CLAUDE_PLUGIN_ROOT}/variant"
      IFS= read -r _totemic_variant 2> /dev/null < "$_totemic_vf" || true
      _totemic_vsize="$(wc -c < "$_totemic_vf" 2> /dev/null | tr -d ' ' || true)"
      # The whole file is the word, with or without one trailing newline.
      if ! [[ "$_totemic_variant" =~ ^[a-z]+$ ]] \
        || { [ "$_totemic_vsize" != "${#_totemic_variant}" ] \
          && [ "$_totemic_vsize" != "$((${#_totemic_variant} + 1))" ]; }; then
        _totemic_variant=""
        _totemic_variant_bad=1
      fi
      unset _totemic_vf _totemic_vsize
    fi
    ;;
  *" --cursor-event"*|*" --application"*) ;;
  *)
    [ -z "${CURSOR_VERSION:-}" ] || exit 0
    case "$_totemic_input" in *'"cursor_version"'*) exit 0 ;; esac
    # ---- Devin and Copilot CLI guard ----
    # Both also run Claude Code settings-file hooks by default, so without this their
    # turns would be filed as Claude Code's. Same as Cursor: stay silent.
    #   Devin (`read_config_from.claude`, on by default) reads ~/.claude/settings*.json
    #   and the project's .claude/settings*.json. It sets DEVIN_PROJECT_DIR in a hook's
    #   environment. Claude Code exports CLAUDE_PROJECT_DIR to every command hook, so
    #   both set means Claude Code launched from a Devin terminal: not guarded. (Whether
    #   Devin also sets CLAUDE_PROJECT_DIR is undocumented; if it does, its prompts get
    #   through. That beats silencing real Claude Code turns.)
    #   Copilot CLI reads only the repository's .claude/settings*.json. It sets nothing
    #   distinctive in a local hook's environment, but its Claude-format payload
    #   carries a top-level "timestamp" (ISO 8601), which Claude Code's never does (its
    #   hooks reference, 2026-11-28). Read as a top-level key with jq, so a nested field
    #   or a quoted mention in a prompt cannot trigger it; without jq nothing posts
    #   anyway, so a plain match then just keeps the credential guards quiet.
    if [ -n "${DEVIN_PROJECT_DIR:-}" ] && [ -z "${CLAUDE_PROJECT_DIR:-}" ]; then exit 0; fi
    if command -v jq > /dev/null 2>&1; then
      if printf '%s' "$_totemic_input" | jq -e 'type == "object" and has("timestamp")' > /dev/null 2>&1; then
        exit 0
      fi
    else
      case "$_totemic_input" in *'"timestamp":'*) exit 0 ;; esac
    fi
    ;;
esac

# ---- config (env) ----
# Resolve the state dir and source a dotenv-format file BEFORE the
# credential guards, so harnesses without a native env slot (Codex, Cursor)
# persist creds across terminals / GUI launches. Sourced for ALL harnesses (no
# bash-side harness branching — the application isn't resolved yet here); CC and
# OpenCode simply don't need it, though a present .env WILL override their creds.
# Project .totemic/.env wins if present; else the home fallback.
TOTEMIC_STATE_DIR="${TOTEMIC_STATE_DIR:-${CLAUDE_PROJECT_DIR:-$PWD}/.totemic}"

# FILL-IF-UNSET precedence. A var already in the process env (e.g.
# Claude Code injected it from settings.json/.local.json) must WIN — the .env only
# supplies vars nobody set. We keep dot-sourcing (so the shell handles single-quoted
# values / `$`-in-secret exactly as before) but snapshot
# the managed vars BEFORE the source and RESTORE any that were already set AFTER, so
# the source's `set -a` clobber is undone for pre-set vars. Codex/Cursor have no
# settings-env, so their vars are unset → nothing to restore → .env still fills them.
#
# CRITICAL (fail-open under `set -u`): the snapshot reads MUST use ${VAR+x} (was-set
# detection) and ${VAR-} (default-empty read), NEVER a bare $VAR — a bare read of an
# unset var aborts the hook, and that fires on the totally-normal not-pre-set path.
for _v in TOTEMIC_BASE_URL TOTEMIC_KEY_ID TOTEMIC_KEY_SECRET TOTEMIC_APPLICATION TOTEMIC_TIMEOUT; do
  eval "_set_${_v}=\${${_v}+x}"   # "x" if the var was set (incl. set-empty), "" if unset
  eval "_save_${_v}=\${${_v}-}"   # captured value (empty if unset — only used when _set_ is x)
done

for _envf in "${TOTEMIC_STATE_DIR}/.env" "$HOME/.totemic/.env"; do
  [ -z "$_totemic_plugin" ] || break   # --plugin: never source a .env
  [ -f "$_envf" ] || continue
  # set -a: assignments auto-export. set +u for the window: the script runs `set -u`,
  # so a value bash tries to EXPAND to an unbound var mid-source would abort the whole
  # hook (non-zero exit) — `|| true` can't catch a mid-source abort. Disabling nounset
  # for the source window keeps fail-open; restore -u/+a immediately after. This window
  # is kept byte-for-byte: it is what keeps a malformed .env fail-open.
  set -a
  set +u
  . "$_envf" || true
  set -u
  set +a
  break
done

# Restore pre-set vars so settings-env wins over the .env just sourced (fill-if-unset).
# Plain assignment of already-captured strings — cannot expand untrusted content, so
# cannot abort. Vars that were unset before are left as the .env set them.
for _v in TOTEMIC_BASE_URL TOTEMIC_KEY_ID TOTEMIC_KEY_SECRET TOTEMIC_APPLICATION TOTEMIC_TIMEOUT; do
  eval "_was_set=\${_set_${_v}}"
  if [ -n "$_was_set" ]; then
    eval "${_v}=\${_save_${_v}}"
    eval "export ${_v}"
  fi
done
unset _v _was_set \
  _set_TOTEMIC_BASE_URL _set_TOTEMIC_KEY_ID _set_TOTEMIC_KEY_SECRET \
  _set_TOTEMIC_APPLICATION _set_TOTEMIC_TIMEOUT \
  _save_TOTEMIC_BASE_URL _save_TOTEMIC_KEY_ID _save_TOTEMIC_KEY_SECRET \
  _save_TOTEMIC_APPLICATION _save_TOTEMIC_TIMEOUT

# Required: TOTEMIC_BASE_URL (e.g. https://totemic.example.com), TOTEMIC_KEY_ID
# (tp_...) and TOTEMIC_KEY_SECRET (minted once in the UI). A missing one is skipped
# like every other failure: one line on stderr, exit 0. A machine or teammate that
# never set Totemic up must not see a hook error on every turn.
for _v in TOTEMIC_BASE_URL TOTEMIC_KEY_ID TOTEMIC_KEY_SECRET; do
  eval "_val=\${${_v}-}"
  [ -n "$_val" ] || { echo "totemic-hook: missing ${_v}; skipping" >&2; exit 0; }
done
unset _v _val
TOTEMIC_APPLICATION="${TOTEMIC_APPLICATION:-claude-code}"
TOTEMIC_TIMEOUT="${TOTEMIC_TIMEOUT:-5}"

# Claude Code harness meta-output markers. A turn whose content
# STARTS WITH one of these is harness plumbing (task-notifications, subagent
# usage/result envelopes, injected instruction blocks), NOT conversation — the
# claude-code path drops it before POSTing (codex/cursor unaffected). ANCHORED
# (prefix) match, so a genuine
# message that merely quotes a marker is kept. Envelope tags are the stable set;
# "# Autonomous loop tick" is best-effort (CC is living software — add new
# injected-turn prefixes here as they appear).
TOTEMIC_CC_META_PATTERNS='<task-notification>
<usage>
<tool-use-id>
<output-file>
<subagent_tokens>
# Autonomous loop tick'

# ---- argv (harness override) ----
# Most harnesses (Claude Code, Codex) put the event name in the stdin JSON
# as `hook_event_name`, so the script needs no args. Cursor keys the event
# in its hooks.json rather than the payload, and uses different field names
# — so the Cursor snippet passes the event explicitly. Supported flags:
#   --cursor-event <name>   shorthand: sets application=cursor + event=<name>
#   --application <app>      override application (else env / claude-code)
#   --event <name>          override event (else stdin hook_event_name)
arg_event=""
# `shift 2 2>/dev/null || shift`: consume flag+value, but if the flag is the
# LAST token (no value) `shift 2` fails and would leave $1 unchanged → the
# loop spins forever. The `|| shift` consumes the lone flag so a
# misconfigured hooks.json degrades to a clean no-op, never a hang
# (fail-open contract).
while [ $# -gt 0 ]; do
  case "$1" in
    --cursor-event) TOTEMIC_APPLICATION="cursor"; arg_event="${2:-}"; shift 2 2>/dev/null || shift ;;
    --application)  TOTEMIC_APPLICATION="${2:-$TOTEMIC_APPLICATION}"; shift 2 2>/dev/null || shift ;;
    --event)        arg_event="${2:-}"; shift 2 2>/dev/null || shift ;;
    *)              shift ;;   # ignore unknown args (fail-open / forward-safe)
  esac
done

# Fail-open guard: if a required tool is missing, log + exit 0.
for tool in jq openssl curl; do
  command -v "$tool" >/dev/null 2>&1 || { echo "totemic-hook: missing $tool; skipping" >&2; exit 0; }
done

input="$_totemic_input"

# ---- per-harness field extraction ----
# The downstream logic (address, channel cache, signing, source_message_id)
# is harness-agnostic — it works off four internal vars: `event`,
# `session_id` (the thread), `cwd` (the workspace path), `turn_id` (native
# per-turn id, optional), plus `content` + `originator`. Each harness branch
# below is responsible only for populating those vars from its own payload
# shape, then the rest of the script is shared.
#
# originator: EMPTY for user turns (Totemic identifies you by your key); the
# distinct agent marker for agent-output turns.
if [ "$TOTEMIC_APPLICATION" = "cursor" ]; then
  # Cursor diverges: event keyed in hooks.json (arrives via --cursor-event,
  # not the payload) and different field names. Map Cursor → internal vars:
  #   workspace_roots[0] → cwd (workspace),  conversation_id → session_id
  #   (thread),  generation_id → turn_id (native per-turn id).
  event="$arg_event"
  session_id="$(printf '%s' "$input" | jq -r '.conversation_id // empty' 2>/dev/null)"
  cwd="$(printf '%s' "$input" | jq -r '.workspace_roots[0] // empty' 2>/dev/null)"
  turn_id="$(printf '%s' "$input" | jq -r '.generation_id // empty' 2>/dev/null)"

  # Both sides: `beforeSubmitPrompt` carries the
  # prompt; `afterAgentResponse` carries the reply as `text`. `stop` has no message
  # text, so it (and anything else) is a clean no-op.
  case "$event" in
    beforeSubmitPrompt) content="$(printf '%s' "$input" | jq -r '.prompt // empty' 2>/dev/null)"; originator="" ;;
    afterAgentResponse)
      content="$(printf '%s' "$input" | jq -r '.text // empty' 2>/dev/null)"; originator="cursor:agent"
      # The prompt and the reply share generation_id; the originator keeps the two
      # apart. A short hash of the text keeps two replies in one generation
      # apart too, and stays stable across a retry of the same reply.
      if [ -n "$turn_id" ] && [ -n "$content" ]; then
        turn_id="${turn_id}:$(printf '%s' "$content" | openssl dgst -sha256 -hex | awk '{print substr($NF,1,12)}')"
      fi
      ;;
    *)                  exit 0 ;;
  esac
else
  # Claude Code / Codex: event in the payload as hook_event_name; canonical
  # top-level fields. Codex additionally supplies turn_id (absent on CC).
  event="${arg_event:-$(printf '%s' "$input" | jq -r '.hook_event_name // empty' 2>/dev/null)}"
  session_id="$(printf '%s' "$input" | jq -r '.session_id // empty' 2>/dev/null)"
  cwd="$(printf '%s' "$input" | jq -r '.cwd // empty' 2>/dev/null)"
  turn_id="$(printf '%s' "$input" | jq -r '.turn_id // empty' 2>/dev/null)"

  case "$event" in
    UserPromptSubmit) content="$(printf '%s' "$input" | jq -r '.prompt // empty' 2>/dev/null)"; originator="" ;;
    Stop)             content="$(printf '%s' "$input" | jq -r '.last_assistant_message // empty' 2>/dev/null)"; originator="${TOTEMIC_APPLICATION}:agent" ;;
    *)                exit 0 ;;   # event we don't handle → no-op
  esac
fi

# Drop Claude Code harness meta-output at source (never POST).
# Anchored PREFIX match: compare leading-whitespace-trimmed content against each
# pattern (`case "$trimmed" in "$pat"*)` is a literal prefix glob, NOT a
# substring). Gated on claude-code so other harnesses are unaffected. Stop's
# last_assistant_message is the agent's own reply and won't start with these
# markers, so the guard is harmless there and still catches any meta that ever
# rides Stop.
if [ "$TOTEMIC_APPLICATION" = "claude-code" ] && [ -n "$content" ]; then
  # Strip ALL leading whitespace INCLUDING newlines (CC injected blocks often
  # lead with "\n"). `sed 's/^[[:space:]]*//'` is line-oriented and would NOT
  # cross a leading newline; awk in slurp mode (RS="\0") treats the whole
  # content as one record. awk is already required (totemic_hex), no new dep.
  trimmed="$(printf '%s' "$content" | awk 'BEGIN{RS="\0"} {sub(/^[[:space:]]+/,""); printf "%s",$0}')"
  while IFS= read -r pat; do
    [ -n "$pat" ] || continue
    case "$trimmed" in
      "$pat"*) exit 0 ;;   # meta-output → drop (fail-open success)
    esac
  done <<EOF
$TOTEMIC_CC_META_PATTERNS
EOF
fi

[ -n "$content" ] || exit 0   # nothing to push

# ---- Grok Build: post detached ----
# Grok Build waits for every hook, and holds the prompt until beforeSubmitPrompt returns.
# So this script runs again with the same arguments and payload in a session of its own
# (setsid; perl's POSIX::setsid where there is none, as on macOS; else nohup), with no
# output attached, and posts from there; the hook returns at once. TOTEMIC_DETACHED marks
# that second run.
if [ -n "$_totemic_grok" ] && [ -z "${TOTEMIC_DETACHED:-}" ]; then
  (
    export TOTEMIC_DETACHED=1
    set -- "$BASH" "${BASH_SOURCE[0]}" "${_totemic_argv[@]}"
    if command -v setsid >/dev/null 2>&1; then
      exec setsid "$@"
    elif command -v perl >/dev/null 2>&1; then
      exec perl -MPOSIX -e 'POSIX::setsid(); exec @ARGV' "$@"
    else
      exec nohup "$@"
    fi
  ) <<<"$_totemic_input" >/dev/null 2>&1 &
  exit 0
fi

# ---- HMAC signing ----
# Extract the hex digest from `openssl dgst` output, robust to the prefix
# variations across openssl/libressl versions (`(stdin)= `,
# `SHA256(stdin)= `, `SHA2-256(stdin)= `, or bare hex): take the last field.
totemic_hex() { awk '{print $NF}'; }

# totemic_hmac METHOD PATH TIMESTAMP BODY_HASH prints the lowercase hex HMAC-SHA256 of
# "METHOD\nPATH\nTIMESTAMP\nBODY_HASH", keyed with the hex SHA256 of the raw secret in
# $TOTEMIC_KEY_SECRET. Returns 1 on failure. The secret and the key stay off every argv
# when perl (with Digest::SHA) is present: perl reads the secret from its own environment,
# given to that one process by a prefix assignment, since the variable is often not
# exported. Without perl, openssl signs, with the key as an argument. The raw secret never
# leaves the client. Keep every copy of this function identical.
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

# Stable-ish unique token per call. Prefer uuidgen; fall back to a
# urandom-derived hex if absent (fail-open philosophy — never block).
totemic_uuid() {
  if command -v uuidgen >/dev/null 2>&1; then uuidgen
  else openssl rand -hex 16
  fi
}

# totemic_request METHOD PATH BODY  → echoes the curl response body followed
# by a trailing "\n<http_code>" line (callers that need the body
# strip the last line; callers that need the status read the last line). Never
# fails the script (fail-open). Signs method\npath\ntimestamp\nbody_hash.
# Sends X-Totemic-Hook-Version so the server can show whether this hook is current.
totemic_request() {
  local method="$1" path="$2" body="$3"
  local ts body_hash sig
  ts="$(date +%s)"
  body_hash="$(printf '%s' "$body" | openssl dgst -sha256 -hex | totemic_hex)"
  sig="$(totemic_hmac "$method" "$path" "$ts" "$body_hash")"

  # TOTEMIC_SANDBOX_UA: test-only: overrides the User-Agent header. Unset → curl
  # sends its default User-Agent. Never set this outside tests.
  curl -sS --max-time "$TOTEMIC_TIMEOUT" -X "$method" "${TOTEMIC_BASE_URL}${path}" \
    -H "Authorization: HMAC ${TOTEMIC_KEY_ID}:${sig}" \
    -H "X-Timestamp: ${ts}" \
    -H "Content-Type: application/json" \
    -H "Idempotency-Key: $(totemic_uuid)" \
    -H "X-Totemic-Hook-Version: ${TOTEMIC_HOOK_VERSION}" \
    ${TOTEMIC_SANDBOX_UA:+-H "User-Agent: ${TOTEMIC_SANDBOX_UA}"} \
    -w '\n%{http_code}' \
    -d "$body" 2>/dev/null || true
}

# Opens/resumes the channel for this session and caches the fresh id.
# Reads globals: TOTEMIC_APPLICATION, cwd, session_id, cache_file.
# Sets global channel_id (empty on failure). Fail-open: never exits.
totemic_open_channel() {
  local open_body open_raw open_resp
  # Address: account = the repo path (workspace), channel_ref = the session
  # (thread). One Totemic channel per harness session, not per repo: distinct
  # sessions in the same repo stay separate. Totemic identifies you by your key,
  # not the account. Send the raw cwd.
  open_body="$(jq -cn --arg app "$TOTEMIC_APPLICATION" --arg acc "$cwd" --arg ref "$session_id" \
    '{data:{address:{application:$app, account:$acc, channel_ref:$ref}, profile:"tight"}}')"
  open_raw="$(totemic_request POST "/api/v1/channels/open" "$open_body")"
  totemic_judge_token "$open_raw"
  # totemic_request appends "\n<http_code>"; drop that last line to get the body.
  open_resp="$(printf '%s' "$open_raw" | sed '$d')"
  channel_id="$(printf '%s' "$open_resp" | jq -r '.data.id // empty' 2>/dev/null)"
  [ -n "$channel_id" ] && printf '%s' "$channel_id" > "$cache_file" 2>/dev/null || true
}

# ---- resolve channel (open-once, cache id by session) ----
mkdir -p "$TOTEMIC_STATE_DIR" 2>/dev/null || true

# Age-prune: bound cache growth by deleting old channel-* files.
# `-mtime +14` = age (floored to whole days by find) strictly greater than 14,
# i.e. files effectively ~15+ days old. The exact cutoff isn't contractual —
# these are 36-byte stale pointers; a day either way is immaterial. Fail-open:
# a find error never blocks the turn.
find "$TOTEMIC_STATE_DIR" -maxdepth 1 -name 'channel-*' -mtime +14 -delete 2>/dev/null || true

cache_file="${TOTEMIC_STATE_DIR}/channel-${session_id}"
channel_id=""
from_cache=0
if [ -f "$cache_file" ]; then
  channel_id="$(cat "$cache_file" 2>/dev/null)"
  [ -n "$channel_id" ] && from_cache=1
fi

# Cache miss (no file, or empty) → open/resume once (see totemic_open_channel).
if [ -z "$channel_id" ]; then
  totemic_open_channel
fi

# Fail-open: if we still have no channel, drop silently (turn proceeds).
[ -n "$channel_id" ] || exit 0

# ---- push the contribution ----
# source_message_id must be unique per turn, so each turn is kept, and stable
# across the single optional retry of the same turn, so the retry doesn't
# double-post.
#
# Prefer the harness's NATIVE turn id when present (Codex supplies one):
# `<session_id>:<turn_id>` is unique per turn and stable across a retry of
# the same turn by construction. When absent (Claude Code), fall back to a
# hash of session_id+event+content — same two properties, derived from the
# payload.
if [ -n "$turn_id" ]; then
  source_message_id="${session_id}:${turn_id}"
else
  content_hash="$(printf '%s\037%s\037%s' "$session_id" "$event" "$content" | openssl dgst -sha256 -hex | totemic_hex)"
  source_message_id="${session_id}:${content_hash}"
fi

# The installation id. `installation-<application>` is a one-line file
# holding the UUID of this computer's installation (made on the integrations page),
# which gives the sender's own channel context for this integration. A project file
# (`.totemic/` in the project's top folder) beats the everywhere file in
# `$HOME/.totemic/`; the first file that exists wins, even if malformed. One file per
# application, so Claude Code, Codex and Cursor on the same machine do not read each
# other's. Read AFTER the per-harness extraction so `cwd` and TOTEMIC_APPLICATION are
# final (Codex's project folder is its payload `cwd`, Cursor's `workspace_roots[0]`).
# The file is only ever READ as text, never sourced. Fail-open: an unreadable file or a
# value that is not a UUID means no `installation_id` is sent and the turn posts anyway.
# A Claude Code plugin installed under another name reads its own file,
# `installation-claude-code-<variant>`, so it never sends another install's id. A bad
# `variant` file reads none.
installation_id=""
_instname="installation-${TOTEMIC_APPLICATION}${_totemic_variant:+-$_totemic_variant}"
for _instf in "${CLAUDE_PROJECT_DIR:-${cwd:-$PWD}}/.totemic/${_instname}" \
              "$HOME/.totemic/${_instname}"; do
  [ -z "$_totemic_variant_bad" ] || break
  [ -f "$_instf" ] || continue
  installation_id="$(head -n 1 "$_instf" 2>/dev/null | tr -d '[:space:]' 2>/dev/null || true)"
  printf '%s' "$installation_id" \
    | grep -Eqx '[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}' 2>/dev/null \
    || installation_id=""
  break
done
unset _instf _instname

# Include originator_id ONLY when non-empty (Stop's agent marker). For
# user turns it's empty → omitted → Totemic identifies you by your key.
if [ -n "$originator" ]; then
  contrib_body="$(jq -cn --arg c "$content" --arg o "$originator" --arg s "$source_message_id" --arg i "$installation_id" \
    '{data:({content:$c, originator_id:$o, source_message_id:$s} + (if $i != "" then {installation_id:$i} else {} end))}')"
else
  contrib_body="$(jq -cn --arg c "$content" --arg s "$source_message_id" --arg i "$installation_id" \
    '{data:({content:$c, source_message_id:$s} + (if $i != "" then {installation_id:$i} else {} end))}')"
fi
contrib_raw="$(totemic_request POST "/api/v1/channels/${channel_id}/contributions" "$contrib_body")"
http_status="$(printf '%s' "$contrib_raw" | tail -n1)"
totemic_judge_token "$contrib_raw"
totemic_allowance_ok "$contrib_raw"

# Stale-heal: a cached channel that 404s no longer exists on the server. Drop
# the stale file, re-open once, and re-POST the SAME turn, reusing
# source_message_id (via the unchanged contrib_body) so it counts as one turn.
# Heal ONLY a cached 404 (from_cache=1): a freshly-opened channel is never
# re-healed, capping at one reopen+retry (no loop). Fail-open throughout.
if [ "$http_status" = "404" ] && [ "$from_cache" = "1" ]; then
  rm -f "$cache_file" 2>/dev/null || true
  channel_id=""
  totemic_open_channel
  if [ -n "$channel_id" ]; then
    contrib_raw="$(totemic_request POST "/api/v1/channels/${channel_id}/contributions" "$contrib_body")"
    totemic_judge_token "$contrib_raw"
    totemic_allowance_ok "$contrib_raw"
  fi
fi

exit 0
