# Totemic plugin for Codex and Grok Build

Connects Codex and Grok Build to Totemic. It gives the agent Totemic's tools to search
your memory, work in shared channels, and find, register and manage your skills, with the
`totemic-skills` skill to say when to ask which of your own skills fits the task.

It contains:

- `mcp.json`: the `totemic` MCP server. You sign in to your Totemic account in the
  browser; there is no token to paste.
- `skills/totemic-skills/`: when and how to call Totemic's `find_skills` tool, and how to
  read its answer.

Install steps: [the repository's README](../../README.md).

**If you added a `totemic` MCP server by hand**, remove it before you install: in Codex
the one added by hand replaces the plugin's. In Codex, run `codex mcp remove totemic`. In Grok Build, delete the
`totemic` entry from `~/.cursor/mcp.json`: a fixed `Authorization` header there is
sent in place of the plugin's sign-in.

## Hooks

This plugin has no hooks. **In Codex**, install the `totemic-hooks` plugin beside it: it
posts your sessions to Totemic, hands the agent the skills Totemic suggests, and tells
Totemic which skills the agent read. Its steps: [its README](../totemic-codex-hooks/README.md).

**In Grok Build**, the hooks are a separate install: Connect → Grok Build → Save sessions in
your Totemic account. They post your sessions to Totemic and hand the agent the skills
Totemic suggests. They also scan your skills once a day.

In Codex your skills are not scanned for you: see "Scan your skills" below.

## Scan your skills

Totemic can only pick from skills it knows about. **Until you have scanned at least once,
`find_skills` offers none of your skills.**

1. Save a hook key to `~/.totemic/.env`: Connect → Codex (or Grok Build) → Save
   sessions in your Totemic account does it.
2. On the integrations page in your Totemic account, under "Skills scanner", copy the
   command and run it in a project directory. It needs `jq`, `curl` and `openssl`.

Run it again after you add or change skills, and in each project and on each machine
whose skills you want. To leave some skills out, see "Choosing what is scanned" in the
[Claude Code plugin's README](../totemic/README.md#choosing-what-is-scanned).
