# mORMot2 Daily for agents

A small read-only MCP server: people connect their own agent to it, and the agent
builds their morning briefing from the published editions.

**Connector address: `https://mormot2daily.fsb.dev/mcp`**, no sign-in.

```
GitHub Actions -> Pages (data.json) <- conditional GET, every 10 min <- this server <- agents
```

GitHub stays the only producer. The server holds no account, no token and no user
data, and calls no model. What a person cares about lives in their own prompt, for
example:

> Every morning at 7:30, call `whats_new` for `mormot.rest` and `mormot.net`, and give
> me what changed since yesterday in five lines.

People find the address, the steps for each client and prompts to copy on
[the site](https://mormot2daily.fsb.dev/agent.html) (`page_agent` in
`scripts/build_site.py`). Keep that page in step with the tools below.

## Tools

| Tool | Answers with |
|---|---|
| `whats_new(since?, units?, min_severity?)` | the changes since a date, the latest edition by default |
| `search_changes(query, since?, until?, units?, min_severity?)` | the changes holding every word of `query`: texts, units, public API names, or a commit id |
| `get_edition(date?)` | one edition: introduction, summary, upgrade advice and changes |

Units match by prefix. At most 40 changes are returned, most severe first within an
edition; `omitted` counts the rest. Texts are in English, like `data.json`.

## Protocol versions

mormot2-ai speaks MCP `2026-07-28` only. `daily.dualera.pas` adds
the 2025 handshake on the same endpoint. Seen on 2026-12-12 and 13:

| Client | Opens with |
|---|---|
| Claude Code 2.1.346 | `server/discover`, `2026-07-28` |
| ChatGPT (`openai-mcp/1.0.0`) | `server/discover`, `2026-07-28` |
| Claude, as a connector (`Claude-User`) | `initialize`, `2025-11-25`, then `server/discover`, `2026-07-28` |
| Codex 0.160.0 | `initialize`, `2025-06-18` |

Start the server with `--trace` to see what another client sends.

## Build, run, test

```bash
MORMOT2=/path/to/mORMot2 MORMOT2_AI=/path/to/mormot2-ai server/build.sh
server/bin/mormot2daily.mcp 8090      # loopback only
python server/smoke.py                # against http://127.0.0.1:8090
```

To try it on a local build of the site, serve that build and set `DAILY_SITE` to its
address, then give `smoke.py` the address of its `data.json` as a second argument.

It needs FPC 3.2.2 or newer, the [mORMot2 static files](https://github.com/synopse/mORMot2/tree/master/static)
matching the sources, and a mormot2-ai that has `mormot.ai.mcp.legacy`. On Linux it
also loads OpenSSL at run time.

## Deployment

```
agent -> mormot2daily.fsb.dev/mcp -> Cloudflare Worker -> mormot2daily-mcp.fsb.dev (Nginx) -> 127.0.0.1:8190
```

The site itself is on GitHub Pages, which cannot answer a POST: `deploy/worker.js`, on
the route `mormot2daily.fsb.dev/mcp`, forwards that one path and leaves the rest of the
site alone. People only ever get the public address, so the machine behind it can
change. `deploy/` also holds the systemd unit and the Nginx front. The server never
listens beyond loopback, and leaves TLS and rate limiting to Nginx.

To update: build on Linux, replace `/opt/mormot2daily-mcp/mormot2daily.mcp`, then
`systemctl restart mormot2daily-mcp` and
`python server/smoke.py https://mormot2daily.fsb.dev`.
