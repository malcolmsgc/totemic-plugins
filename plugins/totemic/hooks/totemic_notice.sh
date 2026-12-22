#!/usr/bin/env bash
# Totemic plugin: tells the user why Totemic is not saving their sessions. A synchronous
# UserPromptSubmit hook, so its systemMessage reaches the user; the hooks that post run
# async and put the refusal on record (see totemic_hook.sh). Makes no request.
#
# Two records, both in the plugin's data directory. A refused token is reported once per
# session. A full allowance is reported once a day, if the record is under an hour old:
# the record, allowance-full, holds Totemic's own text, and showing it renames it to
# allowance-full.shown, which keeps the posting hook from putting another on record for a
# day.
#
# The token record, token-refused: the refused key's id on the first line, then one line
# per session already told. A token replaced since the refusal is not reported.
#
# Exits 0 on every path.

exec 2> /dev/null
in="$(cat)"
[ -n "${CLAUDE_PLUGIN_DATA:-}" ] && [ "${CLAUDECODE:-}" = "1" ] || exit 0
record="${CLAUDE_PLUGIN_DATA}/token-refused"
allowance="${CLAUDE_PLUGIN_DATA}/allowance-full"
[ -f "$record" ] || [ -f "$allowance" ] || exit 0
. "$(dirname "${BASH_SOURCE[0]}")/totemic_lib.sh" || exit 0
[ "$(totemic_harness "$in")" = "claude-code" ] || exit 0

# Returns 0 when a record for the current token exists (printing the notice the first time
# in a session), 1 when there is none.
token_notice() {
  [ -f "$record" ] || return 1
  totemic_token_pair "${CLAUDE_PLUGIN_OPTION_TOTEMIC_TOKEN:-}"
  local first="" seen
  IFS= read -r first < "$record"
  [ "$first" = "${TOTEMIC_KEY_ID:--}" ] || return 1

  # totemic_harness has checked that this is the payload's session id.
  # Already told: say nothing, and let no other notice stand in for this one.
  seen="seen ${CLAUDE_CODE_SESSION_ID}"
  grep -qxF -- "$seen" "$record" && return 0
  printf '%s\n' "$seen" >> "$record" || return 0

  cat << 'MSG'
{"systemMessage":"Totemic refused the plugin's token, so your sessions are not being saved. Create a new plugin token on Totemic's integrations page and set it in /plugin."}
MSG
}

# Prints Totemic's text for a full allowance, if one waits and is under an hour old. The
# rename claims it: it is atomic, so two sessions that prompt at once show it once.
allowance_notice() {
  [ -f "$allowance" ] || return 1
  command -v jq > /dev/null 2>&1 || return 1
  # A record that old is not about now: the allowance may have been raised since.
  if [ -n "$(find "$allowance" -maxdepth 0 -mmin +60 2> /dev/null)" ]; then
    rm -f "$allowance"
    return 1
  fi
  local text
  text="$(cat "$allowance")"
  mv "$allowance" "${allowance}.shown" || return 1
  touch "${allowance}.shown"
  [ -n "$text" ] || return 1
  jq -cn --arg m "$text" '{systemMessage: $m}'
}

token_notice || allowance_notice
exit 0
