// Cloudflare Worker on the route mormot2daily.fsb.dev/mcp: the public address of
// the MCP server. The rest of that host stays on GitHub Pages, so the site does
// not depend on the machine running the server.
export default {
  fetch(request) {
    const url = new URL(request.url);
    url.hostname = "mormot2daily-mcp.fsb.dev";
    return fetch(new Request(url, request));
  },
};
