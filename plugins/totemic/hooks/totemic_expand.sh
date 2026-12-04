#!/usr/bin/env bash
# Totemic plugin: the slash command hook. A synchronous UserPromptExpansion hook: when
# the user runs a skill as /name, it tells Totemic, so Totemic does not suggest that
# skill again. Only this event sees a user-invoked skill. Exits 0 on every path and prints
# nothing (the expansion goes ahead unchanged).

in="$(cat 2> /dev/null)"
[ -n "${CLAUDE_PLUGIN_DATA:-}" ] || exit 0
. "$(dirname "${BASH_SOURCE[0]}")/totemic_lib.sh" 2> /dev/null || exit 0

harness="$(totemic_harness "$in")"
[ -n "$harness" ] || exit 0
sid="$CLAUDE_CODE_SESSION_ID"   # equal to the payload's session_id (totemic_harness)
totemic_setup || exit 0

event="$(printf '%s' "$in" | jq -c 'select(.expansion_type == "slash_command")
  | .command_name | strings | select(. != "") | {kind: "skill", name: ., source: "user"}' 2> /dev/null)"
[ -n "$event" ] || exit 0
totemic_post_event "$sid" "$in" "$harness" "$event"
exit 0
