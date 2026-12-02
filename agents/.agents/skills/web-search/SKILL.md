---
name: web-search
description: Search the web — general queries, current events, documentation lookups, anything not answerable from local files or the repo. Use when a question needs information from the internet rather than the local context. Think Google Search for agents.
---

# Web Search

Use the `claude` CLI in headless mode. It searches the web and returns a
post-processed summary with source links. A simple query takes 30–60s, so set
your bash tool timeout to at least 180s. For complicated, multi-step research
queries set the bash tool timeout to 1000s.

**Always prefix with `env -u ANTHROPIC_API_KEY`** — pi (and any other agent
harness) exports its own `ANTHROPIC_API_KEY` into the bash environment, and
the CLI gives that env var precedence over the stored claude.ai login. Without
the prefix every search bills the API key (WebSearch is ~$10/1000 searches on
the API, bundled in the subscription); with it, the sub-claude uses its own
Keychain login.

```bash
env -u ANTHROPIC_API_KEY claude -p "Search the web: <what to look up>. Purpose: <why you need it, so results are summarized for your goal>. Cite sources." --allowed-tools WebSearch WebFetch
```

Notes:
- Always pass `--allowed-tools WebSearch WebFetch` — without it the CLI answers
  from memory instead of searching, and unrestricted tools would need permissions.
- `WebFetch` lets it read a specific page; include the URL in the prompt when you
  already know where the answer lives.
- Add `--model sonnet` for cheaper/faster answers, `--model opus` for hard
  research questions. Default is fine for most searches.
- Ask for source URLs in the prompt; the output is markdown, safe to quote.
- Run from any directory; no state or setup needed.

Examples:

```bash
# straight lookup
env -u ANTHROPIC_API_KEY claude -p "Search the web: latest stable Node.js version and release date. Cite sources." --allowed-tools WebSearch WebFetch

# targeted read of a known page
env -u ANTHROPIC_API_KEY claude -p "Fetch https://nodejs.org/en/about/previous-releases and tell me the EOL date of Node 22." --allowed-tools WebSearch WebFetch
```
