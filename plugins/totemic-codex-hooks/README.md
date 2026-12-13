# Totemic hooks for Codex

Hooks that connect your Codex sessions to Totemic. Install them beside the `totemic`
plugin, which gives Codex Totemic's tools.

| Event | What it does |
|---|---|
| Your prompt, and Codex's reply | Posts them to this session's Totemic channel, so your sessions become memory you can search. |
| After each tool call | Hands the agent the skills Totemic suggests for this session, one line each ("Totemic suggests skill ..."). |
| After a shell command that reads a `SKILL.md`, or a `find_skills` call | Tells Totemic which skill the agent read, or which skills `find_skills` offered. |

Skill suggestions are experimental and off by default. They arrive only in the folders you
turn them on for, under "Push suggestions" on Totemic's integrations page.

## Install

In your Totemic account, open Connect → Codex → Save sessions. It gives you one paste for
a terminal: it saves your credentials in `~/.totemic/.env`, adds this plugin and starts
`codex`. When Codex says 4 hooks are new, choose **Trust all and continue**. The hooks
read only `~/.totemic/.env`, never a project's `.totemic/.env`.

Or step by step:

1. Save your credentials in `~/.totemic/.env`. Save sessions shows the file's contents.
2. Install the plugin:

       codex plugin marketplace add malcolmsgc/totemic-plugins
       codex plugin add totemic-hooks@totemic

3. Trust the hooks in a terminal. Start `codex`: it says 4 hooks are new, so choose
   **Trust all and continue**. The Codex app can't trust hooks, but once they're trusted
   in a terminal it runs them too. No `codex` command? On a Mac it is inside the ChatGPT
   desktop app: `/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex`.

The hooks need `jq`, `openssl` and `curl`. Without them, or without the credentials file,
they do nothing. Every hook exits without an error, so a Totemic failure never blocks a
turn, and no hook prints a secret, a path or a skill name.

**Trust them again after an update.** Codex trusts hooks by the plugin's contents, so a
new version of this plugin turns the hooks off until you trust them again: in a terminal,
start `codex` and choose **Trust all and continue**.
This plugin changes rarely, and an update of the `totemic` plugin leaves the hooks trusted.

**If you set up Codex from the integrations page's older hooks recipe** (the `[hooks]`
tables in `~/.codex/config.toml` that run `~/.totemic/totemic_hook.sh`), remove those
tables once this plugin is installed, so each turn is not posted twice.

## How a skill read is reported

Codex has no command for running a skill: the agent reads the skill's `SKILL.md` with a
shell command. The hook sends Totemic the path of each `SKILL.md` file the command names
(at most five), and never a file the command writes to. Totemic can only recognise skills
you have scanned: see "Scan your skills" in the `totemic` plugin's README.
