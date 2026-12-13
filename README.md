# Totemic plugins

Plugins that connect your coding agent to Totemic: it gets tools to search your memory,
and Totemic finds the one of your own skills that fits the task in hand. In Claude Code
your sessions also become memory.

## Install in Claude Code

1. `/plugin marketplace add malcolmsgc/totemic-plugins`
2. `/plugin install totemic@totemic`

Claude Code asks for one value, your plugin token. Make it on Totemic's Connect page
(Claude Code → Use a key instead). Saving your sessions comes with the plugin.

A Claude Code install does not reach Claude chat or cloud sessions. For Claude chat, add
Totemic as a connector (Connect → Claude).

What the plugin does and what it sends to Totemic:
[plugins/totemic/README.md](plugins/totemic/README.md).

## Install in Codex

In a terminal:

    codex plugin marketplace add malcolmsgc/totemic-plugins
    codex plugin add totemic@totemic
    codex mcp login totemic

The last command opens your browser to sign in to Totemic.

If you added a `totemic` MCP server by hand, run `codex mcp remove totemic` first.

Or open Codex in the ChatGPT desktop app: Plugins → Add → Add a marketplace with `malcolmsgc/totemic-plugins`,
then + beside totemic, and sign in.

**Saving sessions.** Connect → Codex → Save sessions gives one command to paste. It adds the
hooks and starts Codex so you can trust them. Codex runs no hook until you trust it in a
terminal; the app then runs them too. Detail:
[plugins/totemic-codex-hooks/README.md](plugins/totemic-codex-hooks/README.md).

## Install in Grok Build

Before you add it, delete any `totemic` entry you added by hand to `~/.cursor/mcp.json`.

1. Open Customize, choose Add Marketplace, then Import from GitHub, and enter
   `malcolmsgc/totemic-plugins`.
2. Add the `totemic` plugin.
3. Open Customize, then Manage, then MCPs, and click Sign In beside `totemic`.
   Approve Totemic's page in your browser.

**Saving sessions.** Connect → Grok Build → Save sessions.

For Codex and Grok Build, read
[plugins/totemic-agent/README.md](plugins/totemic-agent/README.md) too: which hooks each
app has, and how to scan your skills.

## Licence

Apache License 2.0: see [LICENSE](LICENSE).
