#!/usr/bin/env python3
"""Smoke test of a running MCP server: python server/smoke.py [base_url]

Compares the answers with the published data.json, so it needs the network.
"""
import json
import sys
import urllib.error
import urllib.request

BASE = sys.argv[1] if len(sys.argv) > 1 else "http://127.0.0.1:8090"
SITE = "https://mormot2daily.fsb.dev/data.json"
MODERN = "2026-07-28"
failures = 0


def check(name: str, ok: bool, detail: object = "") -> None:
    global failures
    failures += not ok
    print(("ok   " if ok else "FAIL ") + name, "" if ok else detail)


def post(body: dict, headers: dict) -> tuple[int, str]:
    req = urllib.request.Request(BASE + "/mcp", json.dumps(body).encode(), {
        "Content-Type": "application/json",
        "Accept": "application/json, text/event-stream",
        "User-Agent": "smoke/1.0", **headers})
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            return r.status, r.read().decode()
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode()


def modern(method: str, params: dict | None = None) -> dict:
    """One 2026-07-28 request: no handshake, the version travels in _meta."""
    params = dict(params or {})
    params["_meta"] = {
        "io.modelcontextprotocol/protocolVersion": MODERN,
        "io.modelcontextprotocol/clientCapabilities": {},
        "io.modelcontextprotocol/clientInfo": {"name": "smoke", "version": "1"}}
    headers = {"MCP-Protocol-Version": MODERN, "Mcp-Method": method}
    if "name" in params:
        headers["Mcp-Name"] = params["name"]
    status, text = post({"jsonrpc": "2.0", "id": 1, "method": method,
                         "params": params}, headers)
    for line in text.splitlines():          # SSE: the last data line is the answer
        if line.startswith("data:"):
            text = line[5:]
    try:
        return {"http": status, **json.loads(text)}
    except ValueError:
        return {"http": status, "raw": text}


def whats_new(**args: str) -> tuple[dict, dict]:
    res = modern("tools/call", {"name": "whats_new", "arguments": args})
    result = res.get("result") or {}
    text = (result.get("content") or [{}])[0].get("text", "")
    try:
        return json.loads(text), res
    except ValueError:
        return {}, res


req = urllib.request.Request(SITE, headers={"User-Agent": "smoke/1.0"})
published = json.load(urllib.request.urlopen(req, timeout=60))["editions"]
newest = published[0]

disc = modern("server/discover")
check("server/discover", "result" in disc, disc)


def has_logo(info: dict) -> bool:
    """The site's logo is announced, and every size of it is really served."""
    icons = info.get("icons") or []
    for icon in icons:
        get = urllib.request.Request(icon["src"], headers={"User-Agent": "smoke/1.0"})
        with urllib.request.urlopen(get, timeout=30) as r:
            if r.headers.get_content_type() != icon["mimeType"]:
                return False
    return bool(icons) and bool(info.get("title"))


check("server/discover announces the logo", has_logo(
    disc["result"]["_meta"]["io.modelcontextprotocol/serverInfo"]), disc)
tools = modern("tools/list")
check("tools/list", [t["name"] for t in tools.get("result", {}).get("tools", [])]
      == ["whats_new"], tools)

out, res = whats_new()
check("no argument: newest edition", [e["date"] for e in out.get("editions", [])]
      == [newest["date"]], res)
check("no argument: every change counted",
      out.get("matched") == len(newest["entries"]), out.get("matched"))

since = published[6]["date"]
span = [e for e in published if e["date"] >= since]


def under(unit: str, prefix: str) -> bool:
    return (unit.lower() + ".").startswith(prefix + ".")


want = [x for e in span for x in e["entries"]
        if any(under(u, "mormot.net") for u in x["units"])
        and x["severity"] in ("high", "critical")]
out, res = whats_new(since=since, units="mormot.net.*", min_severity="high")
got = [x for e in out.get("editions", []) for x in e["entries"]]
check("filters match data.json", out.get("matched") == len(want)
      and len(got) == min(len(want), 40), (out.get("matched"), len(want), res))

out, res = whats_new(since="2000-01-01")
total = sum(len(e["entries"]) for e in published)
check("cap is reported", out.get("matched") == total
      and out.get("omitted") == total - 40, (out.get("matched"), out.get("omitted")))

for bad in ({"since": "yesterday"}, {"min_severity": "huge"}):
    out, res = whats_new(**bad)
    check(f"rejects {bad}", (res.get("result") or {}).get("isError") is True, res)

check("tools are announced read-only", all(
    t.get("annotations", {}).get("readOnlyHint") is True
    for t in tools["result"]["tools"]), tools)

# The 2025 revisions, as Codex speaks them: handshake first, then no _meta.
OLD = "2025-06-18"


def legacy(method: str, params: dict | None = None, **extra: object) -> tuple[int, dict]:
    headers = {} if method == "initialize" else {"MCP-Protocol-Version": OLD}
    status, text = post({"jsonrpc": "2.0", "method": method,
                         "params": params or {}, **extra}, headers)
    return status, json.loads(text) if text else {}


status, res = legacy("initialize", {
    "protocolVersion": OLD, "capabilities": {},
    "clientInfo": {"name": "smoke", "version": "1"}}, id=0)
check("2025 initialize", status == 200
      and res["result"]["protocolVersion"] == OLD, (status, res))
check("2025 initialize announces the logo", has_logo(res["result"]["serverInfo"]), res)
status, res = legacy("notifications/initialized")
check("2025 initialized", status == 202, (status, res))
status, res = legacy("tools/list", id=1)
check("2025 tools/list", status == 200 and
      res["result"]["tools"][0]["annotations"]["readOnlyHint"] is True, (status, res))
status, res = legacy("tools/call", {"name": "whats_new", "arguments": {}}, id=2)
check("2025 tools/call", status == 200 and json.loads(
    res["result"]["content"][0]["text"])["matched"] == len(newest["entries"]), (status, res))

sys.exit(1 if failures else 0)
