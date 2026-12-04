#!/usr/bin/env bash
# Totemic plugin: the skill events hook. A synchronous PostToolUse hook on `Skill` and on
# any MCP server's `find_skills` (a server added by hand can have any name). It tells
# Totemic what this session's agent used or was offered, so Totemic does not suggest it
# again:
#   - `Skill`: the skill the model ran, by its native name (tool_input.skill).
#   - `find_skills`: the definition ids the reply offered (primary and also-consider), and
#     a token from the reply. Posted only when the reply reads as Totemic's (a pull_id) and
#     a token is found.
# Unthrottled, and posts from a subagent too (only delivery skips subagents). Exits 0 on
# every path and prints nothing.

in="$(cat 2> /dev/null)"
[ -n "${CLAUDE_PLUGIN_DATA:-}" ] || exit 0
. "$(dirname "${BASH_SOURCE[0]}")/totemic_lib.sh" 2> /dev/null || exit 0

harness="$(totemic_harness "$in")"
[ -n "$harness" ] || exit 0
sid="$CLAUDE_CODE_SESSION_ID"   # equal to the payload's session_id (totemic_harness)
totemic_setup || exit 0

# The text of every content item, wherever the reply keeps it: an MCP content array, an
# object holding one, or a plain string (whole, or one JSON value per line). Each text
# that parses as a JSON object is a candidate; the envelope is the one with a pull_id,
# the token the one with a link_token.
pulled_filter='
  def texts:
    if type == "array" then .[] | texts
    elif type == "object" then
      if (.text | type) == "string" then .text
      elif has("content") then .content | texts
      else empty end
    elif type == "string" then ., (split("\n")[])
    else empty end;
  [.tool_response | texts | (try fromjson catch null) | objects] as $objects
  | ([$objects[] | .link_token | strings | select(. != "")] | first) as $token
  | ([$objects[] | select(has("pull_id"))] | first) as $envelope
  | if $token == null or $envelope == null then empty else
      ([$envelope.primary, ($envelope.also_consider | arrays | .[])]
       | map(objects | .definition_id | strings | select(. != "")) | unique | .[0:20]) as $ids
      | if ($ids | length) == 0 then empty
        else {kind: "pulled", definition_ids: $ids, link_token: $token} end
    end'

tool="$(printf '%s' "$in" | jq -r '.tool_name // empty | strings' 2> /dev/null)"
case "$tool" in
  Skill)
    event="$(printf '%s' "$in" \
      | jq -c '.tool_input.skill | strings | select(. != "") | {kind: "skill", name: ., source: "model"}' 2> /dev/null)"
    ;;
  mcp__*__find_skills)
    event="$(printf '%s' "$in" | jq -c "$pulled_filter" 2> /dev/null)"
    ;;
  *) exit 0 ;;
esac

[ -n "$event" ] || exit 0
totemic_post_event "$sid" "$in" "$harness" "$event"
exit 0
