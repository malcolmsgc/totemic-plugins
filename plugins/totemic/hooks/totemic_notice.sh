#!/usr/bin/env bash
# Totemic plugin: tells the user that Totemic refused the plugin token. A synchronous
# UserPromptSubmit hook, so its systemMessage reaches the user; the hooks that post run
# async and put the refusal on record (see totemic_hook.sh). Makes no request.
#
# The record, token-refused in the plugin's data directory: the refused key's id on the
# first line, then one line per session already told. A token replaced since the refusal
# is not reported.
#
# Exits 0 on every path.

exec 2> /dev/null
in="$(cat)"
[ -n "${CLAUDE_PLUGIN_DATA:-}" ] && [ "${CLAUDECODE:-}" = "1" ] || exit 0
record="${CLAUDE_PLUGIN_DATA}/token-refused"
[ -f "$record" ] || exit 0
. "$(dirname "${BASH_SOURCE[0]}")/totemic_lib.sh" || exit 0
[ "$(totemic_harness "$in")" = "claude-code" ] || exit 0

totemic_token_pair "${CLAUDE_PLUGIN_OPTION_TOTEMIC_TOKEN:-}"
first=""
IFS= read -r first < "$record"
[ "$first" = "${TOTEMIC_KEY_ID:--}" ] || exit 0

# totemic_harness has checked that this is the payload's session id.
seen="seen ${CLAUDE_CODE_SESSION_ID}"
grep -qxF -- "$seen" "$record" && exit 0
printf '%s\n' "$seen" >> "$record" || exit 0

cat << 'EOF'
{"systemMessage":"Totemic refused the plugin's token, so your sessions are not being saved. Create a new plugin token on Totemic's integrations page and set it in /plugin."}
EOF
exit 0
