#!/usr/bin/env bash
# Totemic Claude Code skills scanner.
#
# Finds your Claude Code skills and posts each SKILL.md to Totemic, one request per skill.
#
#   curl -fsSL <host>/api/v1/skills/scanner | \
#     TOTEMIC_HOST=<host> TOTEMIC_SKILLS_TOKEN=<tp_...> bash -s -- [--dry-run] [PROJECT_DIR ...]
#
# or, signing each request with an API key pair instead of a skills token:
#
#   curl -fsSL <host>/api/v1/skills/scanner | \
#     TOTEMIC_HOST=<host> TOTEMIC_KEY_ID=<id> TOTEMIC_KEY_SECRET=<secret> bash -s -- [PROJECT_DIR ...]
#
# A skills token wins when both are set. PROJECT_DIR defaults to the git toplevel of the
# working directory, if there is one.
# Needs `jq` and `curl`, and `uuidgen` or else `od`; with a key pair, also `openssl` (and
# `perl` with Digest::SHA when present, see below). Runs on macOS bash 3.2 (no globstar,
# no associative arrays).
#
# What it finds:
#
#   origin         where                                                       location sent
#   personal       ~/.claude/skills/**/SKILL.md (outside synced/)              file:// path
#   synced_skill   ~/.claude/skills/synced/<id>/<skill>/SKILL.md               file:// path
#                  (skills synced from claude.ai land here, in a second place
#                  next to your own personal skills)
#   project        <PROJECT_DIR>/.claude/skills/*/SKILL.md                     file:// path
#   plugin         each entry of ~/.claude/plugins/installed_plugins.json      none
#                  (version 2): <installPath>/skills/*/SKILL.md
#                  An entry whose installPath is gone is skipped,
#                  and so is a local or project entry whose projectPath is gone (the
#                  registry keeps installs of deleted projects, such as removed worktrees).
#                  A path that is only unreachable (an unmounted volume) is skipped too,
#                  and a completed scan retires it until a scan that can see it again.
#   synced_plugin  ~/.claude/plugins/synced/<bucket>/<plugin>/skills/*/SKILL.md  claude-plugin://synced/<plugin>/<skill>
#                  (plugins synced from claude.ai: no marketplace record)
#
# A plugin skill's `enabled` comes from enabledPlugins["<plugin>@<marketplace>"] in
# ~/.claude/settings.json, <project_path>/.claude/settings.json and
# <project_path>/.claude/settings.local.json. The most specific file that has the key wins;
# if none has it, `enabled` is left out.
#
# Each run has a scan id (a fresh UUID). The machine id lives in ~/.totemic/machine-id, a
# UUID made on the first run and reused after. DO NOT sync ~/.totemic between machines: two
# machines sharing an id would unsee each other's skills.
#
# One run at a time per machine (~/.totemic/scan.lock; a lock over an hour old is stale).
#
# When every skill got a 202 or a 422 and every source read cleanly, the run ends by telling
# Totemic the scan is complete, which retires skills this machine no longer has. Any other
# outcome (429, transport error, 5xx, an unreadable source) skips that call, so a partial
# scan never retires anything.
#
# A 401 or 403 (the token or key is revoked, or the token is not a skills token) stops the run
# at the first skill.
#
# The token is never on a command line (where `ps` would show it): the authorization header is
# written to a file in the run's temp dir (mode 600) and passed to curl as `-H @file`. With a
# key pair, the signature and timestamp headers go the same way, rewritten for each request.
# The signature is computed in `perl`, which reads the secret from its environment, so neither
# the secret nor the signing key (its SHA-256) is on a command line. Without `perl`, `openssl`
# signs, with the signing key as an argument.
#
# Excluding skills: ~/.totemic/scan-exclude holds one shell glob per line; `#` comment lines
# and blank lines are ignored, and a leading `~/` stands for your home directory. A skill
# whose SKILL.md path matches a glob is not sent; neither is any skill of a project dir that
# matches one (project dirs are matched with symlinks resolved, as `pwd -P` prints them). An
# excluded project dir is still named when the scan completes, so Totemic retires what it
# holds from there. `*` in a glob also matches `/`. A line `*` alone turns scanning off.
#
# Exit codes: 0 all accepted (or scanning is off); 1 something failed, so the scan did not
# complete; 2 bad setup; 3 another scan is running; 4 the scan completed but some skills were
# rejected.

set -o pipefail

usage_fail() { echo "totemic skills scanner: $1" >&2; exit 2; }

DRY=0
DIRS_IN=()
for a in "$@"; do
  case "$a" in
    --dry-run) DRY=1 ;;
    -h|--help) sed -n '2,18p' "$0" 2>/dev/null; exit 0 ;;
    -*) usage_fail "unknown option $a" ;;
    *) DIRS_IN+=("$a") ;;
  esac
done

command -v jq >/dev/null 2>&1 || usage_fail "jq is required but not installed"
command -v curl >/dev/null 2>&1 || usage_fail "curl is required but not installed"
command -v uuidgen >/dev/null 2>&1 || { command -v od >/dev/null 2>&1 && [ -r /dev/urandom ]; } ||
  usage_fail "uuidgen is required (or od, with a readable /dev/urandom), and neither is available"

HOST="${TOTEMIC_HOST:-}"
HOST="${HOST%/}"
TOKEN="${TOTEMIC_SKILLS_TOKEN:-}"
KEY_ID="${TOTEMIC_KEY_ID:-}"
MODE=bearer
if [ -z "$TOKEN" ] && [ -n "$KEY_ID" ] && [ -n "${TOTEMIC_KEY_SECRET:-}" ]; then MODE=hmac; fi
if [ "$DRY" = 0 ]; then
  [ -n "$HOST" ] || usage_fail "TOTEMIC_HOST is not set"
  [ -n "$TOKEN" ] || [ "$MODE" = hmac ] ||
    usage_fail "set TOTEMIC_SKILLS_TOKEN, or TOTEMIC_KEY_ID and TOTEMIC_KEY_SECRET"
  [ "$MODE" = bearer ] || command -v openssl >/dev/null 2>&1 ||
    usage_fail "openssl is required to sign with TOTEMIC_KEY_ID, but not installed"
fi

[ -n "${HOME:-}" ] || usage_fail "HOME is not set"
CLAUDE="$HOME/.claude"
STATE="$HOME/.totemic"
LOCK="$STATE/scan.lock"
HAVE_LOCK=0

# --- exclude file -------------------------------------------------------------
# Read before the lock, so that scanning turned off touches nothing.

EXCLUDE_FILE="$STATE/scan-exclude"
EXCLUDES=()
if [ -e "$EXCLUDE_FILE" ]; then
  [ -r "$EXCLUDE_FILE" ] || usage_fail "cannot read ~/.totemic/scan-exclude"
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"
    case "$line" in ''|'#'*) continue ;; esac
    if [ "$line" = '*' ]; then
      echo "totemic skills scanner: scanning is off (~/.totemic/scan-exclude)"
      exit 0
    fi
    case "$line" in '~/'*) line="$HOME/${line:2}" ;; esac
    EXCLUDES+=("$line")
  done < "$EXCLUDE_FILE"
fi

# excluded <path>: true when a scan-exclude glob matches the path.
excluded() {
  local g
  for g in "${EXCLUDES[@]}"; do
    [[ "$1" == $g ]] && return 0
  done
  return 1
}
T=$(mktemp -d "${TMPDIR:-/tmp}/totemic-scan.XXXXXX") || usage_fail "cannot make a temp dir"

cleanup() {
  rm -rf "$T"
  if [ "$HAVE_LOCK" = 1 ]; then rmdir "$LOCK" 2>/dev/null; fi
}
trap cleanup EXIT
trap 'exit 130' INT TERM

# A random (v4) UUID, lowercase. `uuidgen` when there is one; else 16 random
# bytes through `od` (POSIX), so a minimal Linux image needs no extra package.
lower_uuid() {
  if command -v uuidgen >/dev/null 2>&1; then
    uuidgen | tr 'A-Z' 'a-z'
    return
  fi
  local h variant
  h=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n') || return 1
  [ "${#h}" = 32 ] || return 1
  variant=$(printf '%x' $(( (0x${h:16:1} & 3) | 8 )))
  echo "${h:0:8}-${h:8:4}-4${h:13:3}-${variant}${h:17:3}-${h:20:12}"
}

# --- lock + machine id ------------------------------------------------------

if [ "$DRY" = 0 ]; then
  mkdir -p "$STATE" || usage_fail "cannot create $STATE"
  if ! mkdir "$LOCK" 2>/dev/null; then
    if [ -n "$(find "$LOCK" -maxdepth 0 -mmin +60 2>/dev/null)" ]; then
      rmdir "$LOCK" 2>/dev/null
      echo "totemic skills scanner: replacing a stale scan lock" >&2
    fi
    if ! mkdir "$LOCK" 2>/dev/null; then
      echo "totemic skills scanner: another scan is running on this machine ($LOCK exists); try again later" >&2
      exit 3
    fi
  fi
  HAVE_LOCK=1
  if [ ! -s "$STATE/machine-id" ]; then
    lower_uuid > "$STATE/machine-id" || usage_fail "cannot write the machine id"
  fi
  MACHINE=$(tr -d '[:space:]' < "$STATE/machine-id")
else
  MACHINE=$(tr -d '[:space:]' < "$STATE/machine-id" 2>/dev/null)
  [ -n "$MACHINE" ] || MACHINE="dry-run-machine"
fi
SCAN_ID=$(lower_uuid) || usage_fail "cannot make a scan id"

# --- project dirs -------------------------------------------------------------

if [ ${#DIRS_IN[@]} -eq 0 ]; then
  top=$(git rev-parse --show-toplevel 2>/dev/null) && DIRS_IN=("$top")
fi

PROJECTS=()
for d in "${DIRS_IN[@]}"; do
  canon=$( (cd "$d" && pwd -P) 2>/dev/null ) || usage_fail "project dir not found: $d"
  seen=0
  for p in "${PROJECTS[@]}"; do [ "$p" = "$canon" ] && seen=1; done
  [ "$seen" = 0 ] && PROJECTS+=("$canon")
done

# --- discovery ------------------------------------------------------------------

SRC_ERR=0
src_err() { echo "totemic skills scanner: source error: $1" >&2; SRC_ERR=1; }

RECORDS="$T/records"
: > "$RECORDS"
EXCLUDED=0

# find_skills <dir> <mindepth> <maxdepth> -> paths on stdout. Missing dir is not an error.
find_skills() {
  [ -d "$1" ] || return 0
  find -L "$1" -mindepth "$2" -maxdepth "$3" -type f -name SKILL.md || return 1
}

# file_uri <path>: sets URI in THIS shell (not a subshell, so a failure is seen). Returns 1 and
# records a source error when jq fails or prints nothing.
file_uri() {
  URI=$(jq -rn --arg p "$1" '"file://" + ($p | split("/") | map(@uri) | join("/"))')
  if [ $? -ne 0 ] || [ -z "$URI" ]; then src_err "cannot build a location for $1"; return 1; fi
}

seg() { jq -rn --arg s "$1" '$s | @uri'; }

# emit <origin> <file> <location|""> <extra-provenance-json|"">
emit() {
  if excluded "$2"; then EXCLUDED=$((EXCLUDED + 1)); return 0; fi
  local extra="${4:-}"
  [ -n "$extra" ] || extra='{}'
  jq -nc --arg origin "$1" --arg file "$2" --arg loc "$3" --arg machine "$MACHINE" \
    --arg scan "$SCAN_ID" --argjson extra "$extra" '
    {origin: $origin, file: $file,
     location: (if $loc == "" then null else $loc end),
     prov: ({origin: $origin, machine: $machine, scan_id: $scan, file: $file} + $extra)}' \
    >> "$RECORDS" || src_err "cannot record $2"
}

# personal + synced_skill
if [ -d "$CLAUDE/skills" ]; then
  find_skills "$CLAUDE/skills" 1 20 > "$T/personal" || src_err "cannot read $CLAUDE/skills"
  while IFS= read -r f <&3; do
    [ -n "$f" ] || continue
    case "$f" in
      "$CLAUDE/skills/synced/"*) origin=synced_skill ;;
      *) origin=personal ;;
    esac
    file_uri "$f" || continue
    emit "$origin" "$f" "$URI" ""
  done 3< "$T/personal"
fi

# project (an excluded project dir is not read at all)
for d in "${PROJECTS[@]}"; do
  excluded "$d" && continue
  find_skills "$d/.claude/skills" 2 2 > "$T/project" || src_err "cannot read $d/.claude/skills"
  # A project dir that is HOME would list the personal skills again.
  [ "$d/.claude/skills" = "$CLAUDE/skills" ] && continue
  while IFS= read -r f <&3; do
    [ -n "$f" ] || continue
    file_uri "$f" || continue
    emit project "$f" "$URI" "$(jq -nc --arg p "$d" '{project_path: $p}')"
  done 3< "$T/project"
done

# enabled_for <plugin id> <project path|""> -> sets ENABLED (true, false or empty) in THIS shell,
# so a settings read error reaches SRC_ERR.
enabled_for() {
  local id="$1" proj="$2" f v result=""
  ENABLED=""
  for f in "$CLAUDE/settings.json" ${proj:+"$proj/.claude/settings.json" "$proj/.claude/settings.local.json"}; do
    [ -f "$f" ] || continue
    v=$(jq -r --arg k "$id" '
      if (.enabledPlugins | type) == "object" and (.enabledPlugins | has($k))
      then (.enabledPlugins[$k] | if type == "boolean" then tostring else empty end)
      else empty end' "$f") || { src_err "cannot read $f"; continue; }
    [ -n "$v" ] && result="$v"
  done
  ENABLED="$result"
  return 0
}

# plugin
REG="$CLAUDE/plugins/installed_plugins.json"
if [ -f "$REG" ]; then
  if jq -e '(.plugins | type) == "object"' "$REG" >/dev/null &&
     jq -c '.plugins | to_entries[] | .key as $id | .value[]
            | {id: $id, scope: .scope, projectPath: .projectPath, installPath: .installPath,
               version: .version, sha: .gitCommitSha}' "$REG" > "$T/plugin-entries"; then
    while IFS= read -r e <&3; do
      [ -n "$e" ] || continue
      id=$(jq -r '.id' <<< "$e")
      ipath=$(jq -r '.installPath // ""' <<< "$e")
      if [ -z "$ipath" ] || [ ! -d "$ipath" ]; then
        echo "totemic skills scanner: skipping $id: install path is gone (${ipath:-none})" >&2
        continue
      fi
      proj=$(jq -r '.projectPath // ""' <<< "$e")
      scope=$(jq -r '.scope // ""' <<< "$e")
      if [ -n "$proj" ] && [ ! -d "$proj" ] && { [ "$scope" = local ] || [ "$scope" = project ]; }; then
        echo "totemic skills scanner: skipping $id: project path is gone ($proj)" >&2
        continue
      fi
      enabled_for "$id" "$proj"
      en="$ENABLED"
      find_skills "$ipath/skills" 2 2 > "$T/plugin-skills" || { src_err "cannot read $ipath/skills"; continue; }
      while IFS= read -r f <&4; do
        [ -n "$f" ] || continue
        extra=$(jq -nc --argjson e "$e" --arg dir "$(basename "$(dirname "$f")")" --arg en "$en" '
          {plugin: {id: $e.id, marketplace: ($e.id | split("@") | .[1:] | join("@")),
                    version: $e.version, git_commit_sha: $e.sha},
           install_scope: $e.scope, skill_dir: $dir}
          + (if ($e.projectPath // "") != "" then {project_path: $e.projectPath} else {} end)
          + (if $en == "true" then {enabled: true} elif $en == "false" then {enabled: false} else {} end)') \
          || { src_err "cannot build provenance for $f"; continue; }
        emit plugin "$f" "" "$extra"
      done 4< "$T/plugin-skills"
    done 3< "$T/plugin-entries"
  else
    src_err "cannot read $REG (unparseable, or no plugins object)"
  fi
fi

# synced_plugin: synced/<bucket>/<plugin>/skills/<skill>/SKILL.md
SYNCED="$CLAUDE/plugins/synced"
if [ -d "$SYNCED" ]; then
  find_skills "$SYNCED" 5 5 > "$T/synced-plugin" || src_err "cannot read $SYNCED"
  while IFS= read -r f <&3; do
    [ -n "$f" ] || continue
    skilldir=$(dirname "$f")
    plugin=$(basename "$(dirname "$(dirname "$skilldir")")")
    [ "$(basename "$(dirname "$skilldir")")" = skills ] || continue
    emit synced_plugin "$f" "claude-plugin://synced/$(seg "$plugin")/$(seg "$(basename "$skilldir")")" ""
  done 3< "$T/synced-plugin"
fi

TOTAL=$(grep -c . "$RECORDS" || true)
[ "$EXCLUDED" = 0 ] || echo "$EXCLUDED skills excluded (~/.totemic/scan-exclude)"

# --- dry run ----------------------------------------------------------------------

if [ "$DRY" = 1 ]; then
  jq -r '"dry-run \(.origin) \(.file) \(.location // "-")"' "$RECORDS"
  echo "$TOTAL skills found (dry run, nothing sent)"
  [ "$SRC_ERR" = 0 ] || exit 1
  exit 0
fi

# --- post -------------------------------------------------------------------------

UA_ARGS=()
[ -n "${TOTEMIC_SANDBOX_UA:-}" ] && UA_ARGS=(-A "$TOTEMIC_SANDBOX_UA")

# totemic_hmac METHOD PATH TIMESTAMP BODY_HASH prints the hex signature, keyed by
# sha256($TOTEMIC_KEY_SECRET). Returns 1 on failure. With perl (and Digest::SHA) the
# secret and the key stay off every argv: perl reads the secret from its environment.
# Without perl, openssl signs, with the key as an argument.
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

HEX64='^[0-9a-f]{64}$'

# The headers go to curl as a file, so neither the token nor the key is ever on an argv.
# printf is a builtin.
AUTH_HEADER="$T/auth-header"
if [ "$MODE" = bearer ]; then
  ( umask 077 && printf 'authorization: Bearer %s\n' "$TOKEN" > "$AUTH_HEADER" ) ||
    usage_fail "cannot write the authorization header file"
fi

# sign_request <path> <body-file>: rewrites the header file with a fresh signature. The body
# hash is taken over the file itself, the exact bytes curl sends (a trailing newline included).
sign_request() {
  local ts hash sig
  ts=$(date +%s) || return 1
  hash=$(openssl dgst -sha256 -hex < "$2" | awk '{print $NF}') || return 1
  [[ $hash =~ $HEX64 ]] || return 1
  sig=$(totemic_hmac POST "$1" "$ts" "$hash") || return 1
  ( umask 077 && printf 'authorization: HMAC %s:%s\nx-timestamp: %s\n' "$KEY_ID" "$sig" "$ts" \
      > "$AUTH_HEADER" ) || return 1
}

post_json() { # <path> <body-file> -> sets CODE; response in $T/resp
  if [ "$MODE" = hmac ] && ! sign_request "$1" "$2"; then
    echo "totemic skills scanner: cannot sign the request" >&2
    CODE=000; return
  fi
  CODE=$(curl -sS --max-time 30 -o "$T/resp" -w '%{http_code}' -X POST \
    -H @"$AUTH_HEADER" -H 'content-type: application/json' \
    "${UA_ARGS[@]}" --data-binary @"$2" "$HOST$1") || CODE=000
}

ACCEPTED=0; REJECTED=0; FAILED=0; STOPPED=""
: > "$T/rejected"

while IFS= read -r rec <&3; do
  [ -n "$rec" ] || continue
  file=$(jq -r '.file' <<< "$rec")
  if ! jq -n --rawfile text "$file" --argjson r "$rec" '
      {data: ({kind: "skill_md", text: $text, provenance: $r.prov}
              + (if $r.location then {location: $r.location} else {} end))}' > "$T/body"; then
    echo "unreadable $file" >&2; FAILED=$((FAILED + 1)); SRC_ERR=1; continue
  fi
  post_json /api/v1/skills/ingest "$T/body"
  case "$CODE" in
    202)
      echo "202 $file $(jq -r '.data.id // "-"' "$T/resp")"
      ACCEPTED=$((ACCEPTED + 1)) ;;
    422)
      echo "422 $file $(jq -r '.errors[0] | "\(.source.pointer // "") \(.detail // .title // "")"' "$T/resp" 2>/dev/null)"
      REJECTED=$((REJECTED + 1))
      jq -c '{provenance: .prov} + (if .location then {location: .location} else {} end)' <<< "$rec" >> "$T/rejected" ;;
    401|403)
      if [ "$MODE" = hmac ]; then
        echo "$CODE $file key rejected (revoked?): stopping"
        STOPPED="key rejected"
      else
        echo "$CODE $file token rejected (revoked, or not a skills token?): stopping"
        STOPPED="token rejected"
      fi
      FAILED=$((FAILED + 1)); break ;;
    429)
      echo "429 $file rate limited: stopping; run again later"
      STOPPED="rate limited"; FAILED=$((FAILED + 1)); break ;;
    000)
      echo "000 $file transport error: stopping"
      STOPPED="transport error"; FAILED=$((FAILED + 1)); break ;;
    *)
      echo "$CODE $file server error"
      FAILED=$((FAILED + 1)) ;;
  esac
done 3< "$RECORDS"

echo "$TOTAL skills: $ACCEPTED accepted, $REJECTED rejected, $FAILED failed"

if [ "$REJECTED" -gt 0 ]; then
  echo "REJECTED skills need fixing:" >&2
  jq -r '"  " + (.provenance.file // "?")' "$T/rejected" >&2
fi

# --- complete ---------------------------------------------------------------------

why=""
[ "$SRC_ERR" = 0 ] || why="a source could not be read"
[ "$FAILED" = 0 ] || why="not every skill was accepted or rejected${STOPPED:+ ($STOPPED)}"
if [ -n "$why" ]; then
  echo "scan not completed: $why; nothing was retired" >&2
  exit 1
fi

jq -n --arg machine "$MACHINE" --slurpfile rej "$T/rejected" '
  {data: {machine: $machine, project_dirs: ($ARGS.positional), rejected: $rej}}' \
  --args "${PROJECTS[@]}" > "$T/complete" || { echo "cannot build the complete call" >&2; exit 1; }
post_json "/api/v1/skills/scans/$SCAN_ID/complete" "$T/complete"
if [ "$CODE" = 200 ]; then
  jq -r '.data.attributes | "unseen \(.unseen), retired \(.retired), purged \(.purged)"' "$T/resp"
else
  echo "complete call failed ($CODE)" >&2
  exit 1
fi

[ "$REJECTED" = 0 ] || exit 4
exit 0
