/// mORMot2 Daily for agents: one read-only MCP endpoint over the editions
// - usage: mormot2daily.mcp [port] [--trace]   (default 8090, loopback only)
// - --trace also logs the start of each request body, to study a new client
// - no account, no token, no model call: everything served is already public
program mormot2daily.mcp;

{$I mormot.defines.inc}

{$ifdef OSWINDOWS}
  {$apptype console}
{$endif OSWINDOWS}

uses
  {$I mormot.uses.inc}
  sysutils,
  mormot.core.base,
  mormot.core.os,
  mormot.core.unicode,
  mormot.core.text,
  mormot.core.datetime,
  mormot.core.rtti,
  mormot.core.variants,
  mormot.core.json,
  mormot.core.threads,
  mormot.net.http,
  mormot.net.server,
  {$ifdef OSPOSIX}
  mormot.lib.openssl11, // https to fetch data.json: Windows has its own
  {$endif OSPOSIX}
  mormot.ai.mcp,
  mormot.ai.mcp.server,
  daily.dualera,
  daily.editions;

const
  SITE = 'https://mormot2daily.fsb.dev';
  REFRESH_SECS = 10 * 60; // the site itself is served with max-age=600

type
  TWhatsNewParams = record
    since: RawUtf8;
    units: RawUtf8;
    min_severity: RawUtf8;
  end;

  TWhatsNewTool = class(TMcpToolBase<TWhatsNewParams>)
  protected
    fEditions: TEditions;
    function ExecuteTyped(const aParams: TWhatsNewParams;
      const aAuthCtx: TMcpAuthContext): variant; override;
  public
    property Editions: TEditions read fEditions write fEditions;
  end;

  /// the dual-era transport, plus a trace of what each client really sends
  TDailyTransport = class(TMcpDualEraHttpTransport)
  protected
    function OnPost(Ctxt: THttpServerRequestAbstract): cardinal; override;
    function OnHealth(Ctxt: THttpServerRequestAbstract): cardinal;
    procedure Annotate(aTools: PDocVariantData);
  public
    Trace: boolean;
    constructor Create(aServer: TMcpServer); override;
    procedure Start; override;
  end;


{ TWhatsNewTool }

function TWhatsNewTool.ExecuteTyped(const aParams: TWhatsNewParams;
  const aAuthCtx: TMcpAuthContext): variant;
var
  builder: TMcpResponseBuilder;
begin
  builder := TMcpResponseBuilder.Create;
  try
    try
      builder.AddText(_Safe(fEditions.WhatsNew(
        aParams.since, aParams.units, aParams.min_severity))^.ToJson);
      result := builder.Build;
    except
      on E: EEditions do
      begin
        // a tool error, not a protocol one: the model reads it and retries
        builder.AddText(StringToUtf8(E.Message));
        result := builder.Build;
        _Safe(result)^.AddOrUpdateValue('isError', true);
      end;
    end;
  finally
    builder.Free;
  end;
end;


{ TDailyTransport }

constructor TDailyTransport.Create(aServer: TMcpServer);
begin
  inherited Create(aServer);
  OnToolsList := Annotate;
  // clients should only trust icons of the server's own host: the site's logo is
  ServerInfo := _JsonFast(FormatUtf8('{"title":"mORMot2 Daily",' +
    '"description":"What changed in the mORMot2 framework, reviewed daily",' +
    '"websiteUrl":"%/","icons":[' +
    '{"src":"%/assets/android-chrome-192x192.png","mimeType":"image/png",' +
    '"sizes":["192x192"]},' +
    '{"src":"%/assets/android-chrome-512x512.png","mimeType":"image/png",' +
    '"sizes":["512x512"]}]}', [SITE, SITE, SITE]));
end;

procedure TDailyTransport.Start;
begin
  inherited Start;
  SetRoute('/health', urmGet, OnHealth);
end;

function TDailyTransport.OnHealth(Ctxt: THttpServerRequestAbstract): cardinal;
begin
  Ctxt.OutContent := 'ok';
  Ctxt.OutContentType := TEXT_CONTENT_TYPE;
  result := HTTP_SUCCESS;
end;

procedure TDailyTransport.Annotate(aTools: PDocVariantData);
var
  i: PtrInt;
begin
  // without these hints a client assumes the worst and asks before each call
  for i := 0 to aTools^.Count - 1 do
    _Safe(aTools^.Values[i])^.AddOrUpdateValue('annotations', _ObjFast([
      'readOnlyHint',    true,
      'destructiveHint', false,
      'openWorldHint',   false]));
end;

function TDailyTransport.OnPost(Ctxt: THttpServerRequestAbstract): cardinal;
var
  version, body, method, status: RawUtf8;
begin
  FindNameValue(Ctxt.InHeaders, 'MCP-PROTOCOL-VERSION:', version);
  body := Ctxt.InContent;
  result := inherited OnPost(Ctxt);
  if result = HTTP_ASYNCRESPONSE then
    status := 'stream' // accepted: the answer follows as an SSE response
  else
    status := UInt32ToUtf8(result);
  method := _Safe(_JsonFast(body))^.U['method'];
  if length(method) > 40 then
    SetLength(method, 40);
  // never the client IP, nor what a user asked for. The quoting is what keeps
  // a hostile method name from forging a log line
  ConsoleWrite('% % % version=% agent=%', [NowUtcToString, status,
    QuotedStrJson(method), QuotedStrJson(version), QuotedStrJson(Ctxt.UserAgent)]);
  if not Trace then
    exit;
  if length(body) > 500 then
    SetLength(body, 500);
  ConsoleWrite('  %', [QuotedStrJson(body)]);
end;

procedure WaitForStop;
begin
  {$ifdef OSPOSIX}
  // systemd gives no usable stdin: only SIGTERM or Ctrl-C ends the service
  SynDaemonIntercept;
  while SynDaemonTerminated = 0 do
    SleepHiRes(200);
  {$else}
  ConsoleWaitForEnterKey;
  {$endif OSPOSIX}
end;


var
  server: TMcpServer;
  transport: TDailyTransport;
  editions: TEditions;
  timer: TSynBackgroundTimer;
  tool: TWhatsNewTool;
  toolRef: IMcpTool;
  port: integer;
  cache: TFileName;
begin
  port := 8090;
  if ParamCount > 0 then
    port := StrToIntDef(ParamStr(1), port);
  // FPC 3.2 has no RTTI for the fields of a plain record
  if not RecordHasFields(TypeInfo(TWhatsNewParams)) then
    Rtti.RegisterFromText(TypeInfo(TWhatsNewParams),
      'since,units,min_severity:RawUtf8');

  cache := GetEnvironmentVariable('STATE_DIRECTORY'); // set by systemd
  if cache = '' then
    cache := Executable.ProgramFilePath;
  editions := TEditions.Create(SITE, MakePath([cache, 'data.json']));
  try
    ConsoleWrite('% refresh %', [NowUtcToString, editions.Refresh]);
    timer := TSynBackgroundTimer.Create('editions');
    server := TMcpServer.Create('mormot2-daily', '0.1.0');
    try
      timer.Enable(editions.OnTimer, REFRESH_SECS);
      tool := TWhatsNewTool.Create('whats_new',
        'What changed in the mORMot2 framework (synopse/mORMot2), from the ' +
        'reviewed mORMot2 Daily editions. Use it for a morning briefing. ' +
        'since: ISO date YYYY-MM-DD, all editions from that day on; omit it ' +
        'for the latest edition only. units: comma-separated unit names or ' +
        'prefixes, e.g. "mormot.rest, mormot.net.client"; omit it for all. ' +
        'min_severity: low, medium, high or critical. At most 40 changes are ' +
        'returned, most severe first within each edition; "omitted" counts ' +
        'the rest. Read-only. Texts are in English: translate them for the ' +
        'user, but keep unit, type and method names verbatim.');
      toolRef := tool; // owned by reference count from here on
      tool.Editions := editions;
      tool.MarkOptional(['since', 'units', 'min_severity']);
      server.RegisterTool(toolRef);
      server.Start;
      transport := TDailyTransport.Create(server);
      try
        transport.Port := port;
        transport.BindAddress := '127.0.0.1'; // a tunnel or proxy does the TLS
        transport.Trace := FindCmdLineSwitch('-trace');
        transport.Start;
        ConsoleWrite('% listening on http://127.0.0.1:%/mcp (MCP %)',
          [NowUtcToString, port, McpCompatSupportedVersions]);
        WaitForStop;
      finally
        transport.Free;
      end;
    finally
      timer.Free;
      server.Free;
    end;
  finally
    editions.Free;
  end;
end.
