#!/usr/bin/env bash
# Totemic plugin: reminds the agent, when a session starts, is cleared or is compacted, that
# Totemic holds this user's memory from earlier sessions and that it can search it. A
# synchronous SessionStart hook: its hookSpecificOutput.additionalContext reaches the agent.
#
# A script of its own, not part of totemic_scan.sh: the scan exits early whenever no scan is
# due, which is most sessions.
#
# Prints the reminder only under Claude Code, only when the plugin's token is well formed,
# and not when Totemic has refused that token (the token-refused record names the refused
# key on its first line). Static text: no request, no jq. Exits 0 on every path.

exec 2> /dev/null
in="$(cat)"
[ "${CLAUDECODE:-}" = "1" ] || exit 0
. "$(dirname "${BASH_SOURCE[0]}")/totemic_lib.sh" || exit 0
[ "$(totemic_harness "$in")" = "claude-code" ] || exit 0
totemic_token_pair "${CLAUDE_PLUGIN_OPTION_TOTEMIC_TOKEN:-}" || exit 0

if [ -n "${CLAUDE_PLUGIN_DATA:-}" ] && [ -f "${CLAUDE_PLUGIN_DATA}/token-refused" ]; then
  refused=""
  IFS= read -r refused < "${CLAUDE_PLUGIN_DATA}/token-refused"
  [ "$refused" = "$TOTEMIC_KEY_ID" ] && exit 0
fi

printf '%s\n' '{"hookSpecificOutput":{"hookEventName":"SessionStart","additionalContext":"Totemic holds this user'"'"'s memory from earlier sessions. Before you rely on what you know about their work, search it with Totemic'"'"'s `search` tool."}}'
exit 0
