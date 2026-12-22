#!/usr/bin/env bash
# Totemic plugin: the skill events hook. A synchronous PostToolUse hook on `Skill` and on
# any MCP server's `find_skills` (a server added by hand can have any name). It tells
# Totemic what this session's agent used or was offered, so Totemic does not suggest it
# again:
#   - `Skill`: the skill the model ran, by its native name (tool_input.skill).
#   - `find_skills`: the definition ids the reply offered (primary and also-consider), and
#     a token from the reply. Posted only when the reply reads as Totemic's (a pull_id) and
#     a token is found.
#   - `Bash`, under Codex only (--harness codex): Codex has no Skill tool, and
#     its agent loads a skill by reading the SKILL.md with a shell command. Each SKILL.md
#     file the command names literally (at most 5, never a redirect's target) is posted as
#     a skill_file event, all in one request. Its path is made absolute (~/ and $HOME/
#     expanded, a relative path joined to the payload's cwd, . and .. collapsed), and when
#     a symlink lies on the way, the path with links resolved goes with it. A path that is
#     not a file is dropped.
#   - Under Grok Build (--harness grok-build): `Shell` as Codex's `Bash` (a relative path
#     joins the tool's cwd, else the first workspace root); `Read` of an absolute path
#     ending in /SKILL.md, the same way; `MCP:<server>:find_skills` as find_skills, whose
#     reply arrives as tool_output, a string that may hold JSON.
# Unthrottled, and posts from a subagent too (only delivery skips subagents). The
# credentials are read only once there is an event to post. Exits 0 on every path and
# prints nothing.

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
. "$(dirname "${BASH_SOURCE[0]}")/totemic_lib.sh" 2> /dev/null || exit 0
# A refused variant leaves the folder as it was: decide before any state file is made.
[ -z "$claim" ] || [ "$claim" = "claude-code" ] || totemic_resolve_variant "$claim" || exit 0

harness="$(totemic_harness "$in" "$claim")"
[ -n "$harness" ] || exit 0
if [ "$harness" != "claude-code" ]; then
  sid="$(totemic_session_id "$in" "$harness")"
  [ -n "$sid" ] || exit 0
else
  sid="$CLAUDE_CODE_SESSION_ID"   # equal to the payload's session_id (totemic_harness)
fi

# Absolute PATH with . and .. collapsed, symlinks left as they are. No arrays and no
# word splitting, so nothing in the path is globbed.
lexical_path() {
  local rest="${1#/}/" part out=""
  while [ -n "$rest" ]; do
    part="${rest%%/*}"
    rest="${rest#*/}"
    case "$part" in
      '' | .) ;;
      ..) out="${out%/*}" ;;
      *) out="${out}/${part}" ;;
    esac
  done
  printf '%s\n' "${out:-/}"
}

# "path<TAB>resolved" for the absolute PATH (. and .. collapsed) when it names a SKILL.md
# file, with resolved the path with symlinks resolved. Else nothing, and status 1.
skill_path_line() {
  local path dir
  path="$(lexical_path "$1")"
  case "$path" in */SKILL.md) ;; *) return 1 ;; esac
  [ -f "$path" ] || return 1
  dir="$(cd "${path%/SKILL.md}" 2> /dev/null && pwd -P)" && [ -n "$dir" ] || return 1
  printf '%s\t%s\n' "$path" "${dir}/SKILL.md"
}

# The SKILL.md files COMMAND names (see the header), one per line as "path<TAB>resolved",
# at most 5, each once. A token is a run of characters a shell does not split on; one
# that follows > is a redirect's target, written rather than read.
skill_paths() {
  local command="$1" cwd="$2" token path line real n=0 seen=$'\n'
  while IFS= read -r token; do
    case "$token" in '>'*) continue ;; esac
    case "$token" in
      '~/'*) path="${HOME}/${token#\~/}" ;;
      '$HOME/'*) path="${HOME}/${token#\$HOME/}" ;;
      /*) path="$token" ;;
      *) path="${cwd}/${token}" ;;
    esac
    case "$path" in /*) ;; *) continue ;; esac
    line="$(skill_path_line "$path")" || continue
    path="${line%%$'\t'*}" real="${line#*$'\t'}"
    case "$seen" in *$'\n'"$path"$'\n'* | *$'\n'"$real"$'\n'*) continue ;; esac
    seen="${seen}${path}"$'\n'"${real}"$'\n'
    printf '%s\n' "$line"
    n=$((n + 1))
    [ "$n" -lt 5 ] || break
  done < <(printf '%s' "$command" \
    | grep -oE '(>+[[:space:]]*)?[^][:space:]"'"'"'`;|&<>(){}=]+' 2> /dev/null \
    | grep -E '(^|/)SKILL\.md$' | head -n 50)
}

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
  [(.tool_response, .tool_output, (.tool_output | strings | try fromjson catch empty))
   | texts | (try fromjson catch null) | objects] as $objects
  | ([$objects[] | .link_token | strings | select(. != "")] | first) as $token
  | ([$objects[] | select(has("pull_id"))] | first) as $envelope
  | if $token == null or $envelope == null then empty else
      ([$envelope.primary, ($envelope.also_consider | arrays | .[])]
       | map(objects | .definition_id | strings | select(. != "")) | unique | .[0:20]) as $ids
      | if ($ids | length) == 0 then empty
        else {kind: "pulled", definition_ids: $ids, link_token: $token} end
    end'

# skill_file events, one array, from skill_paths lines on stdin; nothing when there are none.
skill_file_events() {
  jq -R -s -c 'split("\n") | map(select(. != "") | split("\t")
      | {kind: "skill_file", path: .[0], source: "model"}
        + (if .[1] != null and .[1] != .[0] then {resolved: .[1]} else {} end))
    | if length == 0 then empty else . end' 2> /dev/null
}

tool="$(printf '%s' "$in" | jq -r '.tool_name // empty | strings' 2> /dev/null)"
case "$harness:$tool" in
  codex:Bash | grok-build:Shell)
    case "$in" in *SKILL.md*) ;; *) exit 0 ;; esac
    command="$(printf '%s' "$in" | jq -r '.tool_input.command // empty | strings' 2> /dev/null)"
    if [ "$harness" = "codex" ]; then
      cwd="$(printf '%s' "$in" | jq -r '.cwd // empty | strings' 2> /dev/null)"
    else
      cwd="$(printf '%s' "$in" | jq -r '(.tool_input.cwd | strings | select(startswith("/")))
        // (.workspace_roots[0]? | strings) // empty' 2> /dev/null)"
    fi
    event="$(skill_paths "$command" "$cwd" | skill_file_events)"
    ;;
  grok-build:Read)
    path="$(printf '%s' "$in" | jq -r '.tool_input.file_path // empty | strings' 2> /dev/null)"
    case "$path" in /*/SKILL.md) ;; *) exit 0 ;; esac
    event="$(skill_path_line "$path" | skill_file_events)"
    ;;
  claude-code:Skill)
    event="$(printf '%s' "$in" \
      | jq -c '.tool_input.skill | strings | select(. != "") | {kind: "skill", name: ., source: "model"}' 2> /dev/null)"
    ;;
  *:mcp__*__find_skills | grok-build:MCP:*find_skills)
    event="$(printf '%s' "$in" | jq -c "$pulled_filter" 2> /dev/null)"
    ;;
  *) exit 0 ;;
esac

[ -n "$event" ] || exit 0
totemic_setup_for "$harness" || exit 0
totemic_post_event "$sid" "$in" "$harness" "$event"
exit 0
