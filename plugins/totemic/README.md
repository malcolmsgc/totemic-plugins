# Totemic plugin for Claude Code

Connects Claude Code to your Totemic server. It posts your prompts and the agent's
replies to Totemic, so your sessions become memory you can search. It gives the agent
Totemic's tools to search that memory, work in shared channels, and find, register and
manage your skills, with the `totemic-skills` skill to say when to ask which of your own
skills fits the task. It keeps Totemic's list of your installed skills current, and can
suggest a skill before you ask.

It contains:

- `skills/totemic-skills/`: when and how to call Totemic's `find_skills` tool, and
  how to read its answer.
- `.mcp.json`: the `totemic` MCP server, at `<totemic_url>/api/v1/mcp`, authenticated
  with your token.
- `.mcp.json` also declares `totemic-skills`, a second server that lets Claude Code load
  your Totemic skills natively over MCP. It needs Claude Code 2.1.331 or later: older
  versions show it as failed in `/mcp`, and `find_skills` and `get_skill` keep working.
- `hooks/`: the hooks below, wired in `hooks/hooks.json`.
- `scanner/`: the skills scanner, which finds your Claude Code skills and sends each to
  Totemic. `hooks/totemic_scan.sh` runs it.

## What the hooks do

| Event | Script | What it does |
|---|---|---|
| `SessionStart` | `totemic_scan.sh` | Runs the skills scanner in the background when a scan is due, so the session never waits for it. |
| `UserPromptSubmit`, `Stop` (async) | `totemic_hook.sh --plugin` | Posts your prompt and the agent's reply to this session's Totemic channel. The same script the settings-file install runs. |
| `PostToolUse`, any tool | `totemic_collect.sh` | Fetches the skills Totemic suggests for this session, at a limited rate, and hands them to the agent as context, one line each ("Totemic suggests skill ..."). Skips a subagent's tool calls. |
| `PostToolUse`, `Skill` and `find_skills` | `totemic_events.sh` | Tells Totemic which skill the agent ran, and which skills a `find_skills` reply offered, so neither is suggested again. |
| `UserPromptExpansion` | `totemic_expand.sh` | Tells Totemic which skill you ran as `/name`. |

`totemic_lib.sh` holds what the other hooks share. Their state (the session's channel id,
the throttle stamp, the ids to acknowledge, when the last scan ran) lives in the plugin's
data directory (`${CLAUDE_PLUGIN_DATA}`), which survives plugin updates. The scanner keeps
its own files in `~/.totemic/`: `machine-id` (this machine's id), `scan.lock` (one scan at
a time), and your `scan-exclude`, if you write one. No hook prints a secret, a
path or a skill name, and every hook exits 0, so a Totemic failure never blocks a turn.

Skill suggestions are experimental and off by default. They arrive only in the folders you
turn them on for, under "Push suggestions" on Totemic's integrations page.

**The hooks run only under Claude Code.** Copilot CLI, Devin and Junie load Claude Code
plugins too; there each hook checks that `CLAUDECODE=1` and that `CLAUDE_CODE_SESSION_ID`
is the payload's session id, and does nothing otherwise. Cursor, Copilot CLI and Devin
are also recognised by their own signals. Other harnesses join the allowlist
(`totemic_harness`) once each is checked.

## Install

In Claude Code, run:

    /plugin marketplace add malcolmsgc/totemic-plugins
    /plugin install totemic@totemic

The plugin sends Totemic the skills it finds on this machine and in your projects: that
is how it suggests them.

Claude Code asks for five values when the plugin is enabled. Totemic's integrations page
shows the first four. All but the URL are secrets: Claude Code keeps them out of your
settings files.

- `totemic_url`: your Totemic server's base URL, without a trailing slash.
- `totemic_token`: a Totemic personal access token with the `mcp` scope (the MCP
  endpoint checks only that one).
- `totemic_key_id` and `totemic_key_secret`: the HMAC key pair minted on Totemic's
  integrations page (the secret is shown once). The hooks and the scanner sign their
  requests with it.
- `totemic_skills_token` (optional): leave it empty. See "Limiting what the scanner can
  do" below.

To change a value later: `/plugin`, then configure `totemic`.

### Where it runs

The `/plugin install` above turns the plugin on for every project on this machine. To
keep it to some projects, use one of these instead, in a terminal, from the project's
folder:

- **One project, just for you:**
  `claude plugin install totemic@totemic --scope local`. Claude Code records this in
  the project's own settings for you (`.claude/settings.local.json`), which are not
  shared.
- **One project, for everyone who clones it:**
  `claude plugin install totemic@totemic --scope project`, recorded in the project's
  `.claude/settings.json`. Only the on switch is shared: each person sets their own
  values.
- **Everywhere but one project:** install as above, then run
  `claude plugin disable totemic@totemic --scope local` in that project.

Your values belong to you, not to a project: set once, they apply wherever the plugin is
on. Where it is on, the hooks post that project's sessions to Totemic. The scanner sends
that project's skills and also your personal skills, skills synced from claude.ai, and the
skills of every plugin you have installed in any project. To leave some out, see
"Choosing what is scanned".

**Turn on auto-update for the `totemic` marketplace** (`/plugin`, Marketplaces), so a
new version of the hooks reaches you, and **restart Claude Code after an update**: a
running session keeps the hooks it started with. The integrations page shows when the
hooks a session posts with are out of date.

**If you installed the settings-file hook** (the `hooks` snippet from Totemic's
integrations page in `~/.claude/settings.json`, running `~/.totemic/totemic_hook.sh`),
**remove it** once the plugin is installed. Until you do, each turn is posted twice, and
Totemic keeps only one of them. The plugin's hooks ignore the `TOTEMIC_*` variables that
snippet's setup left in your environment, and never read a `.totemic/.env`.

## Choosing what is scanned

The scanner reads your personal skills, the skills of your installed plugins, skills
synced from claude.ai, and the skills of the project you start Claude Code in. To leave
some out, list them in `~/.totemic/scan-exclude`, one pattern per line:

    # a folder of skills
    ~/.claude/skills/drafts/*
    # every skill of one project
    ~/work/client-project

- A line is a shell glob. `*` also matches `/`, and a leading `~/` stands for your home
  folder. Lines starting with `#` and blank lines are ignored.
- A pattern is matched against each `SKILL.md` path and each project folder. A project
  folder that matches leaves out the skills stored in it, but not the skills of a plugin
  installed for that project. A plugin's skills can only be left out everywhere, with a
  pattern for its folder, such as `~/.claude/plugins/cache/<marketplace>/<plugin>/*`.
- Skills you exclude that Totemic already has are removed after the next scan. For a
  project, that is the next scan started in that project: a scan only looks at the
  project it runs in.
- A line with only `*` turns scanning off. Nothing is sent and nothing already sent is
  removed. To remove skills, exclude them and let one scan run before you turn it off.

A change to this file takes effect at the next scan. The plugin scans at a session start
once its last scan is over a day old. To scan sooner, run the command under "Skills
scanner" on the integrations page.

## Limiting what the scanner can do

By default the scanner signs with your hook key pair. To give it a token that can only
send skills:

1. On Totemic's integrations page, under "Skills scanner", click "Generate a skills
   token" and copy it (it is shown once).
2. In Claude Code, run `/plugin`, configure `totemic`, and paste it as the skills token.

The scanner then uses that token instead of the key pair.

## Limits

- Right after Claude Code starts, or after its connection to Totemic's MCP server is
  renewed, `find_skills` can offer a skill the hooks already suggested in that session.
- A suggestion arrives with the agent's next tool call, not before its first one, and a
  subagent's tool calls never carry one.
