#!/usr/bin/env bash
# Totemic plugin: the scan hook. A synchronous SessionStart hook that runs the plugin's
# skills scanner (scanner/totemic_skills_scan.sh) in the background, so Totemic knows the
# skills on this machine and in the session's project. It returns at once: the scan is
# detached from the hook, so neither the hook's timeout nor a session that ends straight
# away stops it.
#
# The rules, in order (any skip exits at once):
#   1. Only under Claude Code (the scanner reads Claude Code's paths), and only with the
#      plugin's values and tools in place.
#   2. Back-off: a scan that failed less than an hour ago means no scan now.
#   3. A scan is due when there is no completed scan yet, the last one is over a day old,
#      the plugin's version changed since it, or ~/.claude/plugins/installed_plugins.json
#      changed since it (its mtime differs from the one that scan saw). Editing a SKILL.md
#      in place is caught by the daily scan only.
#   4. The scan runs in its own session (setsid; perl's POSIX::setsid where there is no
#      setsid, as on macOS; else nohup), from the session's working directory, with no
#      input or output attached. It signs with the hook key, unless the optional skills
#      token is set; a TOTEMIC_SKILLS_TOKEN exported in the shell is never used.
#
# State, directly in the plugin's data directory: scan-ok (when the last completed scan
# started), scan-version and scan-plugins-mtime (what it saw), scan-failed (when the last
# failed scan started). A completed scan (the scanner exits 0, or 4: done, with some
# skills rejected) writes the first three and removes scan-failed. Another scan running
# (exit 3) writes nothing. Any other exit writes scan-failed.
#
# Exits 0 on every path and prints nothing.

exec 2> /dev/null
in="$(cat)"
[ -n "${CLAUDE_PLUGIN_DATA:-}" ] && [ "${CLAUDECODE:-}" = "1" ] || exit 0
. "$(dirname "${BASH_SOURCE[0]}")/totemic_lib.sh" || exit 0

# ---- 1. harness and setup ----
[ "$(totemic_harness "$in")" = "claude-code" ] || exit 0
totemic_setup || exit 0
root="${CLAUDE_PLUGIN_ROOT:-${TOTEMIC_LIB_DIR}/..}"
scanner="${root}/scanner/totemic_skills_scan.sh"
[ -f "$scanner" ] || exit 0
data="$CLAUDE_PLUGIN_DATA"
[ -d "$data" ] || mkdir -p "$data" || exit 0

now="$(totemic_now)"
case "$now" in '' | *[!0-9]*) exit 0 ;; esac

# The first line of FILE, or nothing.
first_line() {
  local v=""
  [ -f "$1" ] && IFS= read -r v < "$1"
  printf '%s\n' "$v"
}

# The epoch in FILE, or 0.
epoch_in() {
  local v
  v="$(first_line "$1")"
  case "$v" in '' | *[!0-9]*) v=0 ;; esac
  printf '%s\n' "$v"
}

# ---- 2. back-off ----
# A stamp from the future (the clock went back) is ignored.
failed="$(epoch_in "${data}/scan-failed")"
if [ "$failed" -ne 0 ] && [ "$failed" -le "$now" ] && [ $((now - failed)) -lt 3600 ]; then
  exit 0
fi

# ---- 3. due? ----
version="$(jq -r '.version // empty | strings' "${root}/.claude-plugin/plugin.json")"
plugins_mtime="$(totemic_mtime "${HOME}/.claude/plugins/installed_plugins.json")"
ok="$(epoch_in "${data}/scan-ok")"
if [ "$ok" -ne 0 ] && [ "$ok" -le "$now" ] && [ $((now - ok)) -lt 86400 ] \
  && [ "$(first_line "${data}/scan-version")" = "$version" ] \
  && [ "$(first_line "${data}/scan-plugins-mtime")" = "$plugins_mtime" ]; then
  exit 0
fi

# ---- 4. scan, detached ----
cwd="$(printf '%s' "$in" | jq -r '.cwd // empty | strings')"
token="${CLAUDE_PLUGIN_OPTION_TOTEMIC_SKILLS_TOKEN:-}"

# Run by the detached shell, with its values as arguments: data dir, scanner, plugin
# version, installed_plugins.json mtime, start time. Never interpolated.
worker='
"$BASH" "$2" > /dev/null 2>&1
case $? in
  0 | 4)
    printf "%s\n" "$3" > "$1/scan-version"
    printf "%s\n" "$4" > "$1/scan-plugins-mtime"
    rm -f "$1/scan-failed"
    printf "%s\n" "$5" > "$1/scan-ok-new" && mv -f "$1/scan-ok-new" "$1/scan-ok"
    ;;
  3) ;;
  *) printf "%s\n" "$5" > "$1/scan-failed-new" && mv -f "$1/scan-failed-new" "$1/scan-failed" ;;
esac
'

(
  { [ -n "$cwd" ] && cd "$cwd"; } || cd / || exit 0
  export TOTEMIC_HOST="$TOTEMIC_BASE_URL"
  if [ -n "$token" ]; then
    export TOTEMIC_SKILLS_TOKEN="$token"
    unset TOTEMIC_KEY_ID TOTEMIC_KEY_SECRET
  else
    unset TOTEMIC_SKILLS_TOKEN
    export TOTEMIC_KEY_ID TOTEMIC_KEY_SECRET
  fi
  set -- "$data" "$scanner" "$version" "$plugins_mtime" "$now"
  if command -v setsid > /dev/null 2>&1; then
    exec setsid "$BASH" -c "$worker" totemic-scan "$@"
  elif command -v perl > /dev/null 2>&1; then
    exec perl -MPOSIX -e 'POSIX::setsid(); exec @ARGV' "$BASH" -c "$worker" totemic-scan "$@"
  else
    exec nohup "$BASH" -c "$worker" totemic-scan "$@"
  fi
) < /dev/null > /dev/null 2>&1 &

exit 0
