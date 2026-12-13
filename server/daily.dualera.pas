unit daily.dualera;

{ Codex 0.160 still opens with "initialize" 2025-06-18 and needs this path,
  while Claude Code 2.1.346 speaks 2026-07-28 (both seen on 2026-12-12).

  The Streamable HTTP listener of the MCP server, dual era: the mormot2-ai
  TMcpStreamableHttpTransport (revision 2026-07-28, stateless,
  per-request _meta, no "initialize") UNCHANGED for a modern request, plus a compatibility path on the same endpoint for the clients of
  the 2025 revisions - Codex and the official TypeScript SDK 1.x client:
  "initialize" -> "notifications/initialized" -> requests carrying the
  MCP-Protocol-Version header and no _meta.

  Routing of a POST on the endpoint:
  - MCP-Protocol-Version: 2026-07-28 -> the modern transport, exactly as
    before (its own Origin check, bearer check BEFORE parsing, SSE stream,
    subscriptions/listen...). Only a successful tools/list or
    server/discover is answered here, to add the tool annotations and the
    server description (see OnToolsList, ServerInfo) - any other outcome, and
    every other method, goes to the modern handler untouched;
  - any other value, or none: the Origin and the bearer are checked BEFORE
    anything is parsed, exactly like the modern path (401 + WWW-Authenticate
    with resource_metadata), then
     - a body carrying the modern _meta protocol version is still handed to
       the modern transport (whatever the header: it answers -32020/-32022
       as before);
     - "initialize" is answered by the mormot2-ai legacy bridge
       (TMcpLegacyStdioBridge, the stdio one: its routing works on any
       JSON-RPC body): the requested version echoed when supported
       (2025-11-25, 2025-06-18, 2025-03-26, 2024-11-05), else the latest
       2025-11-25; capabilities; serverInfo; plus our "instructions";
     - "notifications/initialized" (and any other notification or client
       response) -> 202 without body; "ping" -> an empty result;
     - any other request: MCP-Protocol-Version in the supported legacy set,
       or absent (2025-03-26 semantics) - an unknown value is refused 400
       with JSON-RPC -32000 - then the bridge completes its _meta and the
       UNCHANGED modern core executes it, its result adapted back to the
       legacy schemas by the bridge (AdaptResponse);
     - the answer is application/json when the client accepts it (SSE only
       when it does not); a JSON-RPC result or tool error is HTTP 200 (never
       404: a legacy client reads it as "session expired"), but a parse error,
       an invalid request, an unsupported MCP-Protocol-Version or a bad
       request of the core is HTTP 400, and an insufficient scope is 403.
  - No protocol session: no Mcp-Session-Id is ever issued (the 2025 revisions
    allow it); one sent by a client is ignored.
  - GET (the legacy standalone SSE stream), PUT, PATCH and DELETE (session
    teardown) are answered 405 with "Allow: POST".
  - McpAllowAnonymousDiscovery (default false): when true, a request WITHOUT
    any bearer may "initialize", "ping", "notifications/initialized" and
    "tools/list" on the legacy path (ChatGPT's mixed authentication mode) -
    the body is then parsed before the authorization; tools/call and every
    other method still need a valid token (401). A presented but invalid
    token is always refused before parsing.

  How it plugs in without modifying mormot2-ai: the base transport owns its
  THttpAsyncServer privately and routes its published methods by RTTI. This
  subclass publishes one more method, mcp_attach (route /mcp-attach), and
  calls it once from Start over the loopback: the request context names the
  HTTP server (THttpServerRequest.Server), whose router then gets our
  handlers - the modern callbacks are taken where mormot2-ai registered
  them (see MCP_UPSTREAM_PUBLISHED_PATH), kept to delegate to, and our
  POST/GET/PUT/PATCH/DELETE handlers are installed on the CONFIGURED
  Endpoint; when it is not /mcp, /mcp answers
  404 to every verb, so that only the configured endpoint serves MCP.
  /mcp-attach answers 404 to everyone.

  Thread-safety: every field is set before or during Start, then read-only;
  a request gets its own bridge instance. }

interface

{$I mormot.defines.inc}

uses
  sysutils,
  mormot.core.base,
  mormot.core.os,
  mormot.core.unicode,
  mormot.core.text,
  mormot.core.buffers,
  mormot.core.variants,
  mormot.core.json,
  mormot.core.log,
  mormot.net.sock,
  mormot.net.http,
  mormot.net.server,
  mormot.net.client,
  mormot.ai.mcp,
  mormot.ai.mcp.server,
  mormot.ai.mcp.legacy;

const
  /// the semantics of a 2025-era request without MCP-Protocol-Version
  // ("the server SHOULD assume protocol version 2025-03-26")
  MCP_COMPAT_DEFAULT_LEGACY_VERSION = '2025-03-26';
  /// the JSON-RPC code of an unsupported MCP-Protocol-Version header (HTTP 400)
  MCP_COMPAT_UNSUPPORTED_VERSION = -32000;
  /// the route of the loopback call of Start (404 for everyone else)
  MCP_COMPAT_ATTACH_URI = '/mcp-attach';
  /// where mormot2-ai really routes its endpoint: Start publishes the
  // published method "mcp" with Route.RunMethods, i.e. on the name of the
  // method - always /mcp, whatever Endpoint says (only its DELETE route is
  // registered on Endpoint)
  MCP_UPSTREAM_PUBLISHED_PATH = '/mcp';

type
  /// raised when the compatibility routes cannot be installed
  EMcpCompat = class(ESynException);

  /// completes the "tools" array of a tools/list result (e.g. annotations)
  // - called concurrently from the HTTP worker threads: must be thread-safe
  TOnMcpToolsList = procedure(aTools: PDocVariantData) of object;

  {$M+}
  /// the dual-era Streamable HTTP transport
  TMcpDualEraHttpTransport = class(TMcpStreamableHttpTransport)
  protected
    fHttp: THttpServerGeneric;
    fModern: array[TUriRouterMethod] of TOnHttpServerRequest;
    fAllowAnonymousDiscovery: boolean;
    fInstructions: RawUtf8;
    fOnToolsList: TOnMcpToolsList;
    fServerInfo: variant;
    fLog: TSynLogClass;
    /// the loopback call naming the HTTP server, then our routes
    procedure Attach;
    /// the callback registered on aUri for aMethod (nil if none)
    function RouteHandler(const aUri: RawUtf8;
      aMethod: TUriRouterMethod): TOnHttpServerRequest;
    /// aHandler for aMethod on aUri: replaces the callback in place when one
    // is registered, else registers the route
    procedure SetRoute(const aUri: RawUtf8; aMethod: TUriRouterMethod;
      const aHandler: TOnHttpServerRequest);
    // -- route callbacks --
    function OnPost(Ctxt: THttpServerRequestAbstract): cardinal; virtual;
    function OnOtherVerb(Ctxt: THttpServerRequestAbstract): cardinal;
    function OnNotServed(Ctxt: THttpServerRequestAbstract): cardinal;
    // -- the two eras --
    function ServeModernDiscovery(Ctxt: THttpServerRequest;
      out aStatus: cardinal): boolean;
    function ServeLegacy(Ctxt: THttpServerRequest;
      const aVersion: RawUtf8): cardinal;
    // -- helpers --
    function OriginAllowed(Ctxt: THttpServerRequest): boolean;
    function Challenge(Ctxt: THttpServerRequest;
      aResult: TMcpTokenResult): cardinal;
    function Answer(Ctxt: THttpServerRequest; const aJson: RawUtf8;
      aStatus: cardinal = HTTP_SUCCESS): cardinal;
    function ProtocolError(Ctxt: THttpServerRequest;
      const aId: variant; aCode: integer; const aMessage: RawUtf8): cardinal;
    function CompleteInitialize(const aResponse: RawUtf8): RawUtf8;
    function CompleteToolsList(const aResponse: RawUtf8): RawUtf8;
    function CompleteDiscover(const aResponse: RawUtf8): RawUtf8;
    procedure CompleteServerInfo(aInfo: PDocVariantData);
  public
    /// initialize with the MCP server
    constructor Create(aServer: TMcpServer); override;
    /// start the modern transport, then install the compatibility routes
    // - raise EMcpCompat if they cannot be installed (fail closed: the
    // listener is then stopped by the caller)
    procedure Start; override;
    /// stop the listener
    procedure Stop; override;
    /// let a request without bearer initialize and list the tools (legacy
    // path only) - default false: every request needs a token
    property AllowAnonymousDiscovery: boolean
      read fAllowAnonymousDiscovery write fAllowAnonymousDiscovery;
    /// the "instructions" of the initialize result ('' = none)
    property Instructions: RawUtf8
      read fInstructions write fInstructions;
    /// what to add to serverInfo, both eras: title, websiteUrl, icons...
    // - the core only knows a name and a version
    property ServerInfo: variant
      read fServerInfo write fServerInfo;
    /// called on the tools of every successful tools/list, both eras
    property OnToolsList: TOnMcpToolsList
      read fOnToolsList write fOnToolsList;
    /// where the compatibility path logs
    property Log: TSynLogClass
      read fLog write fLog;
  published
    /// the loopback call of Start: names the HTTP server, answers 404
    function mcp_attach(Ctxt: THttpServerRequest): cardinal;
  end;
  {$M-}

/// true if aVersion is a 2025-era revision answered by the compatibility path
function IsMcpLegacyVersion(const aVersion: RawUtf8): boolean;

/// the comma-separated revisions this transport speaks, latest first
function McpCompatSupportedVersions: RawUtf8;


implementation

function IsMcpLegacyVersion(const aVersion: RawUtf8): boolean;
var
  i: PtrInt;
begin
  result := true;
  for i := 0 to high(MCP_LEGACY_PROTOCOL_VERSIONS) do
    if MCP_LEGACY_PROTOCOL_VERSIONS[i] = aVersion then
      exit;
  result := false;
end;

function McpCompatSupportedVersions: RawUtf8;
var
  i: PtrInt;
begin
  result := MCP_PROTOCOL_VERSION;
  for i := 0 to high(MCP_LEGACY_PROTOCOL_VERSIONS) do
    result := result + ', ' + MCP_LEGACY_PROTOCOL_VERSIONS[i];
end;

/// a request whose _meta carries the protocol version: a modern one
function IsModernShaped(const aDoc: TDocVariantData): boolean;
var
  params, meta: PDocVariantData;
begin
  result := aDoc.GetAsDocVariant('params', params) and
            params^.IsObject and
            params^.GetAsDocVariant('_meta', meta) and
            meta^.IsObject and
            (meta^.GetValueIndex(MCP_META_PROTOCOL_VERSION) >= 0);
end;

/// the methods a client may call without a token (AllowAnonymousDiscovery)
function IsDiscoveryMethod(const aMethod: RawUtf8): boolean;
begin
  result := (aMethod = 'initialize') or
            (aMethod = 'notifications/initialized') or
            (aMethod = 'ping') or
            (aMethod = 'tools/list');
end;

/// the value of the Accept header ('' if absent)
// - McpHeaderValue matches "ACCEPT:" exactly, never Accept-Encoding
function AcceptHeader(Ctxt: THttpServerRequest): RawUtf8;
begin
  result := LowerCaseU(McpHeaderValue(Ctxt.InHeaders, 'ACCEPT'));
end;

/// JSON unless the client accepts only an event stream
function WantsJson(Ctxt: THttpServerRequest): boolean;
var
  accept: RawUtf8;
begin
  accept := AcceptHeader(Ctxt);
  result := (accept = '') or
            (PosEx('application/json', accept) > 0) or
            (PosEx('application/*', accept) > 0) or
            (PosEx('*/*', accept) > 0) or
            (PosEx('text/event-stream', accept) = 0);
end;

/// one SSE "message" event carrying a single-line JSON message
function SseMessage(const aJson: RawUtf8): RawUtf8;
begin
  result := 'event: message'#13#10'data: ' + aJson + #13#10#13#10;
end;


{ TMcpDualEraHttpTransport }

constructor TMcpDualEraHttpTransport.Create(aServer: TMcpServer);
begin
  inherited Create(aServer);
  fLog := TSynLog;
end;

procedure TMcpDualEraHttpTransport.Start;
begin
  if IsActive then
    exit;
  // our routes go on Endpoint: never the loopback route of the start
  if (Endpoint = '') or
     (Endpoint[1] <> '/') or
     (Endpoint = MCP_COMPAT_ATTACH_URI) then
    raise EMcpCompat.CreateUtf8('%.Start: invalid Endpoint "%"',
      [self, Endpoint]);
  fHttp := nil;
  FillCharFast(fModern, SizeOf(fModern), 0);
  inherited Start;
  Attach;
end;

procedure TMcpDualEraHttpTransport.Stop;
begin
  inherited Stop;
  fHttp := nil;
  FillCharFast(fModern, SizeOf(fModern), 0);
end;

function TMcpDualEraHttpTransport.mcp_attach(Ctxt: THttpServerRequest): cardinal;
begin
  // the server is the same object whoever calls: recording it is harmless,
  // and nothing else is ever done here
  if fHttp = nil then
    fHttp := Ctxt.Server;
  result := HTTP_NOTFOUND;
end;

procedure TMcpDualEraHttpTransport.Attach;
var
  host, error: RawUtf8;
  client: THttpClientSocket;
  attempt: integer;
  m: TUriRouterMethod;
begin
  host := BindAddress;
  if (host = '') or
     (host = '0.0.0.0') then
    host := '127.0.0.1'
  else if host = '::' then
    host := '::1';
  error := '';
  for attempt := 1 to 5 do
  begin
    try
      client := THttpClientSocket.Open(host, UInt32ToUtf8(Port), nlTcp, 5000);
      try
        client.Get(MCP_COMPAT_ATTACH_URI, 0);
      finally
        client.Free;
      end;
    except
      on E: Exception do
        error := StringToUtf8(E.Message);
    end;
    if fHttp <> nil then
      break;
    SleepHiRes(20 * attempt);
  end;
  if fHttp = nil then
    raise EMcpCompat.CreateUtf8('%.Start: the compatibility routes could ' +
      'not be installed on %:% (%)', [self, host, Port, error]);
  // the callbacks of the modern transport, kept to delegate to: mormot2-ai
  // routes POST/GET/OPTIONS/PUT/PATCH by RTTI on the name of its published
  // method (MCP_UPSTREAM_PUBLISHED_PATH, whatever Endpoint says), and only
  // DELETE on Endpoint
  for m := low(m) to high(m) do
    if m in [urmPost, urmGet, urmOptions, urmPut, urmPatch] then
      fModern[m] := RouteHandler(MCP_UPSTREAM_PUBLISHED_PATH, m);
  fModern[urmDelete] := RouteHandler(Endpoint, urmDelete);
  if not Assigned(fModern[urmPost]) then
    raise EMcpCompat.CreateUtf8('%.Start: no POST route on % (the published ' +
      'method of mormot2-ai)', [self, MCP_UPSTREAM_PUBLISHED_PATH]);
  // our handlers on the CONFIGURED endpoint, for
  // every verb: in place when it is the published path, else new routes -
  // not a Route.Rewrite(Endpoint -> /mcp): TUriRouter.Process only replaces
  // the URL of a rewritten request and returns 0, so the request goes to
  // OnRequest (unset here: 404), never to the callback routed on the target
  SetRoute(Endpoint, urmPost, OnPost);
  for m := low(m) to high(m) do
    if m in [urmGet, urmPut, urmPatch, urmDelete] then
      SetRoute(Endpoint, m, OnOtherVerb);
  if Endpoint <> MCP_UPSTREAM_PUBLISHED_PATH then
  begin
    // the CORS preflight answered as on the published path (no CORS header
    // here: CorsEnabled is false for agents)
    if Assigned(fModern[urmOptions]) then
      SetRoute(Endpoint, urmOptions, fModern[urmOptions]);
    // the published path no longer serves MCP: one endpoint, the configured
    // one (the router cannot remove a route: 404 for every verb)
    for m := low(m) to high(m) do
      if m in [urmPost, urmGet, urmOptions, urmPut, urmPatch] then
        if Assigned(RouteHandler(MCP_UPSTREAM_PUBLISHED_PATH, m)) then
          SetRoute(MCP_UPSTREAM_PUBLISHED_PATH, m, OnNotServed);
  end;
end;

function TMcpDualEraHttpTransport.RouteHandler(const aUri: RawUtf8;
  aMethod: TUriRouterMethod): TOnHttpServerRequest;
var
  node: TUriTreeNode;
begin
  result := nil;
  node := fHttp.Route.Lookup(aUri, URIROUTERMETHOD[aMethod]);
  if node <> nil then
    result := node.Data.Execute;
end;

procedure TMcpDualEraHttpTransport.SetRoute(const aUri: RawUtf8;
  aMethod: TUriRouterMethod; const aHandler: TOnHttpServerRequest);
var
  node: TUriTreeNode;
begin
  node := fHttp.Route.Lookup(aUri, URIROUTERMETHOD[aMethod]);
  if (node <> nil) and
     Assigned(node.Data.Execute) then
    // no client request was served yet: the listener started a moment ago
    // and only answered our loopback call
    node.Data.Execute := aHandler
  else
    fHttp.Route.Run([aMethod], aUri, aHandler);
end;

function TMcpDualEraHttpTransport.OnOtherVerb(
  Ctxt: THttpServerRequestAbstract): cardinal;
var
  m: TUriRouterMethod;
begin
  // the legacy GET stream and DELETE of a session do not exist here: 405,
  // with the one method the endpoint answers (RFC 9110 15.5.6)
  Ctxt.SetOutCustomHeader(['Allow: POST']);
  if UriMethod(Ctxt.Method, m) and
     Assigned(fModern[m]) then
    result := fModern[m](Ctxt)
  else
    result := HTTP_NOTALLOWED;
end;

function TMcpDualEraHttpTransport.OnNotServed(
  Ctxt: THttpServerRequestAbstract): cardinal;
begin
  // the published path of mormot2-ai when another endpoint is configured
  result := HTTP_NOTFOUND;
end;

function TMcpDualEraHttpTransport.OnPost(
  Ctxt: THttpServerRequestAbstract): cardinal;
var
  req: THttpServerRequest;
  version, method: RawUtf8;
begin
  req := Ctxt as THttpServerRequest;
  version := TrimU(McpHeaderValue(req.InHeaders, 'MCP-PROTOCOL-VERSION'));
  if version = MCP_PROTOCOL_VERSION then
  begin
    // the modern revision: the transport of mormot2-ai, untouched - only a
    // successful discovery is completed here (tool annotations, serverInfo)
    method := McpHeaderValue(req.InHeaders, 'MCP-METHOD');
    if ((Assigned(fOnToolsList) and
         (method = 'tools/list')) or
        (_Safe(fServerInfo)^.IsObject and
         (method = 'server/discover'))) and
       ServeModernDiscovery(req, result) then
      exit;
    result := fModern[urmPost](Ctxt);
  end
  else
    result := ServeLegacy(req, version);
end;

function TMcpDualEraHttpTransport.OriginAllowed(
  Ctxt: THttpServerRequest): boolean;
var
  origin: RawUtf8;
begin
  // the rule of TMcpStreamableHttpTransport.ValidateOrigin: no Origin (an
  // agent, not a browser) or the configured one
  origin := McpHeaderValue(Ctxt.InHeaders, 'ORIGIN');
  result := (CorsOrigins = '*') or
            (origin = '') or
            (origin = CorsOrigins);
end;

function TMcpDualEraHttpTransport.Challenge(Ctxt: THttpServerRequest;
  aResult: TMcpTokenResult): cardinal;
begin
  // the very answer of TMcpStreamableHttpTransport.SendAuthChallenge
  Ctxt.SetOutCustomHeader(['WWW-Authenticate: ',
    fServer.AuthChallenge(aResult, '')]);
  Ctxt.OutContentType := JSON_CONTENT_TYPE_VAR;
  Ctxt.OutContent := '{"error":"' + MCP_TOKEN_ERROR[aResult] + '"}';
  result := fServer.AuthHttpStatus(aResult);
end;

function TMcpDualEraHttpTransport.Answer(Ctxt: THttpServerRequest;
  const aJson: RawUtf8; aStatus: cardinal): cardinal;
begin
  if (aStatus = HTTP_SUCCESS) and
     not WantsJson(Ctxt) then
  begin
    // a client accepting only an event stream: one buffered "message" event
    Ctxt.SetOutCustomHeader(['Cache-Control: no-cache']);
    Ctxt.OutContentType := 'text/event-stream';
    Ctxt.OutContent := SseMessage(aJson);
  end
  else
  begin
    Ctxt.OutContentType := JSON_CONTENT_TYPE_VAR;
    Ctxt.OutContent := aJson;
  end;
  result := aStatus;
end;

function TMcpDualEraHttpTransport.ProtocolError(Ctxt: THttpServerRequest;
  const aId: variant; aCode: integer; const aMessage: RawUtf8): cardinal;
begin
  result := Answer(Ctxt, fServer.Processor.CreateError(aId, aCode, aMessage),
    HTTP_BADREQUEST);
end;

function TMcpDualEraHttpTransport.CompleteInitialize(
  const aResponse: RawUtf8): RawUtf8;
var
  doc: TDocVariantData;
  res, caps, info: PDocVariantData;
begin
  result := aResponse;
  if not doc.InitJson(aResponse, JSON_FAST_FLOAT) or
     not doc.GetAsDocVariant('result', res) then
    exit;
  // the tools are what this server offers, whatever the bridge derived
  if res^.GetAsDocVariant('capabilities', caps) and
     (caps^.GetValueIndex('tools') < 0) then
    caps^.AddValue('tools', _ObjFast([]));
  if res^.GetAsDocVariant('serverInfo', info) then
    CompleteServerInfo(info);
  if fInstructions <> '' then
    res^.AddOrUpdateValue('instructions', RawUtf8ToVariant(fInstructions));
  result := doc.ToJson;
end;

procedure TMcpDualEraHttpTransport.CompleteServerInfo(aInfo: PDocVariantData);
var
  extra: PDocVariantData;
  i: PtrInt;
begin
  extra := _Safe(fServerInfo);
  for i := 0 to extra^.Count - 1 do
    aInfo^.AddOrUpdateValue(extra^.Names[i], extra^.Values[i]);
end;

function TMcpDualEraHttpTransport.CompleteDiscover(
  const aResponse: RawUtf8): RawUtf8;
var
  doc: TDocVariantData;
  res, meta, info: PDocVariantData;
begin
  result := aResponse;
  if not doc.InitJson(aResponse, JSON_FAST_FLOAT) or
     not doc.GetAsDocVariant('result', res) or
     not res^.GetAsDocVariant('_meta', meta) or
     not meta^.GetAsDocVariant(MCP_META_SERVER_INFO, info) then
    exit;
  CompleteServerInfo(info);
  result := doc.ToJson;
end;

function TMcpDualEraHttpTransport.CompleteToolsList(
  const aResponse: RawUtf8): RawUtf8;
var
  doc: TDocVariantData;
  res, tools: PDocVariantData;
begin
  result := aResponse;
  if not Assigned(fOnToolsList) or
     not doc.InitJson(aResponse, JSON_FAST_FLOAT) or
     not doc.GetAsDocVariant('result', res) or
     not res^.GetAsArray('tools', tools) then
    exit;
  fOnToolsList(tools);
  result := doc.ToJson;
end;

function TMcpDualEraHttpTransport.ServeModernDiscovery(
  Ctxt: THttpServerRequest; out aStatus: cardinal): boolean;
var
  auth: TMcpAuthContext;
  body, error, scope, response: RawUtf8;
  doc: TDocVariantData;
  idx: PtrInt;
  status: integer;
begin
  // the happy path only: whatever the modern transport would refuse or
  // answer differently is left to it, which answers exactly as before (a
  // tools/list is read-only: running it twice changes nothing)
  result := false;
  aStatus := 0;
  if (McpHeaderValue(Ctxt.InHeaders, 'ORIGIN') <> '') or
     (fServer.AuthorizeToken(Ctxt.AuthBearer, auth) <> mtrValid) or
     (PosEx('application/json', LowerCaseU(Ctxt.InContentType)) = 0) then
    exit;
  body := ReadRequestBody(Ctxt);
  if not McpInitJsonComplete(doc, body, JSON_FAST_FLOAT) or
     not doc.IsObject then
    exit;
  idx := doc.GetValueIndex('id');
  if (idx < 0) or
     not McpIsValidRequestId(doc.Values[idx]) or
     ((doc.U['method'] <> 'tools/list') and
      (doc.U['method'] <> 'server/discover')) or
     not McpValidateRequestHeaders(Ctxt.InHeaders, body, fServer, error) or
     not fServer.PreflightRequest(body, error, status) then
    exit;
  response := fServer.ExecuteRequest(body, auth, scope);
  if (scope <> '') or
     (McpHttpStatus(response) <> HTTP_MCP_SUCCESS) then
    exit;
  // the answer of the modern transport, as one buffered SSE event
  Ctxt.SetOutCustomHeader(['Cache-Control: no-cache']);
  Ctxt.OutContentType := 'text/event-stream';
  if doc.U['method'] = 'tools/list' then
    response := CompleteToolsList(response)
  else
    response := CompleteDiscover(response);
  Ctxt.OutContent := SseMessage(response);
  aStatus := HTTP_SUCCESS;
  result := true;
end;

function TMcpDualEraHttpTransport.ServeLegacy(Ctxt: THttpServerRequest;
  const aVersion: RawUtf8): cardinal;
var
  auth: TMcpAuthContext;
  token: TMcpTokenResult;
  anonymous: boolean;
  body, method, version, request, response, scope: RawUtf8;
  doc: TDocVariantData;
  id: variant;
  bridge: TMcpLegacyStdioBridge;
  route: TMcpLegacyRoute;
begin
  // --- no browser origin (DNS rebinding), as the modern path ---
  if not OriginAllowed(Ctxt) then
  begin
    result := HTTP_FORBIDDEN;
    exit;
  end;
  // --- authorization BEFORE anything is parsed, as the modern path ---
  token := fServer.AuthorizeToken(Ctxt.AuthBearer, auth);
  anonymous := false;
  if token <> mtrValid then
    if fAllowAnonymousDiscovery and
       (token = mtrMissing) then
      // mixed mode (setting): no bearer at all may still discover - decided
      // once the method is known, below
      anonymous := true
    else
    begin
      result := Challenge(Ctxt, token);
      exit;
    end;
  // --- a JSON body, a single JSON-RPC object ---
  if PosEx('application/json', LowerCaseU(Ctxt.InContentType)) = 0 then
  begin
    if anonymous then
      result := Challenge(Ctxt, token)
    else
      result := 415; // Unsupported Media Type, as the modern path
    exit;
  end;
  body := ReadRequestBody(Ctxt);
  if not McpInitJsonComplete(doc, body, JSON_FAST_FLOAT) then
  begin
    if anonymous then
      result := Challenge(Ctxt, token)
    else if McpJsonFailureCode(body) = JSONRPC_PARSE_ERROR then
      result := ProtocolError(Ctxt, Null, JSONRPC_PARSE_ERROR, 'Parse error')
    else
      result := ProtocolError(Ctxt, Null, JSONRPC_INVALID_REQUEST,
        'Request body must be a single JSON-RPC object');
    exit;
  end;
  if not doc.IsObject then
  begin
    if anonymous then
      result := Challenge(Ctxt, token)
    else
      result := ProtocolError(Ctxt, Null, JSONRPC_INVALID_REQUEST,
        'Request body must be a single JSON-RPC object (no batching)');
    exit;
  end;
  if not doc.GetAsRawUtf8('method', method) then
    method := '';
  if anonymous and
     not IsDiscoveryMethod(method) then
  begin
    // tools/call and the rest: always a token
    result := Challenge(Ctxt, token);
    exit;
  end;
  // --- a modern request whatever its header: the modern transport ---
  // (it answers -32020/-32022 exactly as before; 401 for an anonymous call)
  if IsModernShaped(doc) then
  begin
    result := fModern[urmPost](Ctxt);
    exit;
  end;
  // --- the 2025 revision of this request ---
  id := doc.GetValueOrNull('id');
  version := aVersion;
  if method <> 'initialize' then // initialize negotiates in its body
    if version = '' then
      version := MCP_COMPAT_DEFAULT_LEGACY_VERSION
    else if not IsMcpLegacyVersion(version) then
    begin
      result := ProtocolError(Ctxt, id, MCP_COMPAT_UNSUPPORTED_VERSION,
        'Bad Request: Unsupported protocol version: ' + version +
        ' (supported versions: ' + McpCompatSupportedVersions + ')');
      exit;
    end;
  // --- the legacy bridge of mormot2-ai, one per request (no session) ---
  bridge := TMcpLegacyStdioBridge.Create(fServer);
  try
    if method <> 'initialize' then
    begin
      // what "initialize" declared on a stdio connection, this request
      // declares by its header: the bridge then completes its _meta
      request := FormatUtf8('{"jsonrpc":"2.0","id":0,"method":"initialize",' +
        '"params":{"protocolVersion":%,"capabilities":{}}}',
        [QuotedStrJson(version)]);
      bridge.Route(request, response);
    end;
    request := body;
    route := bridge.Route(request, response);
    case route of
      lrAnswered:
        if response = '' then
          result := HTTP_ACCEPTED // notifications/initialized
        else
        begin
          if method = 'initialize' then
          begin
            response := CompleteInitialize(response);
            fLog.Add.Log(sllDebug, 'MCP: initialize % (header %) -> %',
              [_Safe(doc.Value['params'])^.U['protocolVersion'], aVersion,
               bridge.ProtocolVersion], self);
          end;
          result := Answer(Ctxt, response);
        end;
      lrRewritten:
        begin
          // the unchanged modern core, with the verified actor
          response := fServer.ExecuteRequest(request, auth, scope);
          if scope <> '' then
          begin
            // RFC 6750: what to step up with, as the modern transport
            Ctxt.SetOutCustomHeader(['WWW-Authenticate: ',
              fServer.AuthChallenge(mtrInsufficientScope, scope)]);
            result := Answer(Ctxt, response, HTTP_FORBIDDEN);
            exit;
          end;
          response := bridge.AdaptResponse(response);
          if method = 'tools/list' then
            response := CompleteToolsList(response);
          result := Answer(Ctxt, response);
        end;
    else
      // lrPassThrough: a notification or a client response (acknowledged),
      // or an envelope the core refuses - with its own error
      if doc.GetValueIndex('id') < 0 then
        result := HTTP_ACCEPTED
      else
      begin
        response := fServer.ExecuteRequest(body, auth, scope);
        if McpHttpStatus(response) = HTTP_MCP_BAD_REQUEST then
          result := Answer(Ctxt, response, HTTP_BADREQUEST)
        else
          result := Answer(Ctxt, response);
      end;
    end;
  finally
    bridge.Free;
  end;
end;

end.
