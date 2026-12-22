#!/usr/bin/env bash
# Totemic plugin: the collection hook. A synchronous catch-all
# PostToolUse hook: it fetches the skill suggestions Totemic holds for this session's
# channel and hands them to the agent as additionalContext, word for word
# (each line already reads "Totemic suggests skill ...").
#
# It runs after every tool call, so the order keeps the common path cheap: the harness
# guard (env first, then the payload without jq), the subagent skip, and the throttle (20 s
# per session) come before anything that starts jq, openssl, perl or curl.
#   - A subagent's tool call (the payload carries agent_id) is skipped: its context is
#     thrown away, so a line printed there would be lost.
#   - Throttle: a stamp file holds the epoch of the last attempt. A call within 20 s of it
#     exits. Otherwise it takes a lock with mkdir (atomic), so of two concurrent calls only
#     one fetches; a lock left by a killed call is cleared once it is 20 s old.
#   - Backoff: after a failed fetch, no fetch for 120 s. An empty answer that says
#     suggestions are unavailable backs off longer.
#   - Prune: a fetch (past the throttle and the backoff) deletes this plugin's state files
#     of any session untouched for 14 days, as totemic_hook.sh prunes its channel-* cache.
#   - No cached channel (the capture hook has not posted yet): nothing to fetch.
#   - Peek, then acknowledge: it acks the ids it printed last time (0.5 s cap), then
#     fetches (1 s cap). A line printed but lost to a kill is not acked, so it comes back.
# Under Codex (--harness codex) and Grok Build (--harness grok-build) the guard reads the
# payload with jq, since their environment names no session; the rest is the same. Grok
# Build has no plugin data folder, so its state lives in <this script's folder>/data
# (~/.totemic/grok-build/data, or grok-build-<variant>/data), and its output is
# {"additional_context": ...}.
# Exits 0 on every path and prints nothing but the hook output.

in="$(cat 2> /dev/null)"
claim=""
case " $* " in
  *" --harness codex "*) claim="codex" ;;
  *" --harness grok-build "*)
    [ -n "${HOME:-}" ] || exit 0
    claim="grok-build" CLAUDE_PLUGIN_DATA="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2> /dev/null && pwd)/data"
    ;;
  *" --harness "*) exit 0 ;;
esac
[ -n "${CLAUDE_PLUGIN_DATA:-}" ] || exit 0
[ -n "$claim" ] || [ "${CLAUDECODE:-}" = "1" ] || exit 0
. "$(dirname "${BASH_SOURCE[0]}")/totemic_lib.sh" 2> /dev/null || exit 0
# A refused variant leaves the folder as it was: decide before any state file is made.
[ -z "$claim" ] || [ "$claim" = "claude-code" ] || totemic_resolve_variant "$claim" || exit 0

harness="$(totemic_harness "$in" "$claim")"
[ -n "$harness" ] || exit 0
case "$in" in *'"agent_id"'*) exit 0 ;; esac
if [ "$harness" != "claude-code" ]; then
  sid="$(totemic_session_id "$in" "$harness")"
  [ -n "$sid" ] || exit 0
else
  sid="$CLAUDE_CODE_SESSION_ID"   # equal to the payload's session_id (totemic_harness)
fi

state="${CLAUDE_PLUGIN_DATA}/state"
[ -d "$state" ] || mkdir -p "$state" 2> /dev/null || exit 0
stamp="${state}/${sid}.stamp"
lock="${state}/${sid}.lock"
backoff="${state}/${sid}.backoff"
acks="${state}/${sid}.ids"
throttle_s=20
backoff_s=120
off_s=900
opted_out_s=300

now="$(totemic_now)"
case "$now" in '' | *[!0-9]*) exit 0 ;; esac

# The epoch in FILE, or 0.
epoch_in() {
  local v=""
  [ -f "$1" ] && IFS= read -r v 2> /dev/null < "$1"
  case "$v" in '' | *[!0-9]*) v=0 ;; esac
  printf '%s\n' "$v"
}

# ---- throttle ----
[ $((now - $(epoch_in "$stamp"))) -ge "$throttle_s" ] || exit 0
if ! mkdir "$lock" 2> /dev/null; then
  lock_at="$(totemic_mtime "$lock")"
  case "$lock_at" in '' | *[!0-9]*) exit 0 ;; esac
  [ $(($(date +%s) - lock_at)) -lt "$throttle_s" ] || rmdir "$lock" 2> /dev/null
  exit 0
fi
# Re-read under the lock: a call that held it a moment ago may have just stamped.
if [ $((now - $(epoch_in "$stamp"))) -lt "$throttle_s" ]; then
  rmdir "$lock" 2> /dev/null
  exit 0
fi
printf '%s\n' "$now" > "$stamp" 2> /dev/null
rmdir "$lock" 2> /dev/null

# ---- backoff ----
[ "$now" -ge "$(epoch_in "$backoff")" ] || exit 0

channel="$(totemic_cached_channel "$sid")"
[ -n "$channel" ] || exit 0
totemic_setup_for "$harness" || exit 0

# ---- prune: sessions untouched for 14 days (a find error never blocks the call) ----
find "$state" -maxdepth 1 -name '*.*' -mtime +14 -delete 2> /dev/null || true

# ---- from here on: jq, openssl, curl ----
# No fetch for $1 seconds.
back_off() {
  printf '%s\n' "$((now + $1))" > "$backoff" 2> /dev/null
  exit 0
}
fail() { back_off "$backoff_s"; }

if [ -s "$acks" ]; then
  ack_body="$(jq -c '{data:{ids:.}}' "$acks" 2> /dev/null)"
  if [ -n "$ack_body" ]; then
    ack_status="$(totemic_send POST "/api/v1/channels/${channel}/skills/pending/ack" "$ack_body" 0.5 | tail -n 1)"
    # Kept for the next fetch only when the server did not answer, or failed.
    case "$ack_status" in 000 | 5*) ;; *) rm -f "$acks" 2> /dev/null ;; esac
  else
    rm -f "$acks" 2> /dev/null
  fi
fi

resp="$(totemic_send GET "/api/v1/channels/${channel}/skills/pending" "" 1)"
[ "${resp##*$'\n'}" = "200" ] || fail
items="$(printf '%s' "${resp%$'\n'*}" \
  | jq -c 'if .data.push == "off" then "off" elif .data.opted_in == false then "opted_out"
    else [.data.items[]? | select(type == "object" and (.id | type) == "string" and (.line | type) == "string")] end' 2> /dev/null)" \
  || fail
case "$items" in
  '"off"') back_off "$off_s" ;;
  '"opted_out"') back_off "$opted_out_s" ;;
esac
[ -n "$items" ] && [ "$items" != "[]" ] || exit 0

if [ "$harness" = "grok-build" ]; then
  out="$(printf '%s' "$items" | jq -c '{additional_context: (map(.line) | join("\n") | .[0:10000])}' 2> /dev/null)" || exit 0
else
  out="$(printf '%s' "$items" | jq -c '{hookSpecificOutput: {hookEventName: "PostToolUse",
    additionalContext: (map(.line) | join("\n") | .[0:10000])}}' 2> /dev/null)" || exit 0
fi
printf '%s\n' "$out"
printf '%s' "$items" | jq -c 'map(.id)' > "$acks" 2> /dev/null
exit 0
