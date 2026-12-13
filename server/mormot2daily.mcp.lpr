/// mORMot2 Daily for agents: one read-only MCP endpoint over the editions
// - usage: mormot2daily.mcp [port] [--trace]   (default 8090, loopback only)
// - DAILY_SITE reads the editions of another build of the site, for a test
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
  SITE_URL = 'https://mormot2daily.fsb.dev';
  REFRESH_SECS = 10 * 60; // the site itself is served with max-age=600

type
  /// one tool over the editions: a request the caller can fix is answered as a
  // tool error, which the model reads and retries, never as a protocol error
  TEditionsTool<T: record> = class(TMcpToolBase<T>)
  protected
    fEditions: TEditions;
    function Query(const aParams: T): variant; virtual; abstract;
    function ExecuteTyped(const aParams: T;
      const aAuthCtx: TMcpAuthContext): variant; override;
  public
    property Editions: TEditions read fEditions write fEditions;
  end;

  TWhatsNewParams = record
    since: RawUtf8;
    units: RawUtf8;
    min_severity: RawUtf8;
  end;

  TWhatsNewTool = class(TEditionsTool<TWhatsNewParams>)
  protected
    function Query(const aParams: TWhatsNewParams): variant; override;
  end;

  TSearchParams = record
    query: RawUtf8;
    since: RawUtf8;
    &until: RawUtf8;
    units: RawUtf8;
    min_severity: RawUtf8;
  end;

  TSearchTool = class(TEditionsTool<TSearchParams>)
  protected
    function Query(const aParams: TSearchParams): variant; override;
  end;

  TEditionParams = record
    date: RawUtf8;
  end;

  TEditionTool = class(TEditionsTool<TEditionParams>)
  protected
    function Query(const aParams: TEditionParams): variant; override;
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


{ TEditionsTool<T> }

function TEditionsTool<T>.ExecuteTyped(const aParams: T;
  const aAuthCtx: TMcpAuthContext): variant;
var
  builder: TMcpResponseBuilder;
begin
  builder := TMcpResponseBuilder.Create;
  try
    try
      builder.AddText(_Safe(Query(aParams))^.ToJson);
      result := builder.Build;
    except
      on E: EEditions do
      begin
        builder.AddText(StringToUtf8(E.Message));
        result := builder.Build;
        _Safe(result)^.AddOrUpdateValue('isError', true);
      end;
    end;
  finally
    builder.Free;
  end;
end;


{ the tools }

function TWhatsNewTool.Query(const aParams: TWhatsNewParams): variant;
begin
  result := Editions.WhatsNew(
    aParams.since, aParams.units, aParams.min_severity);
end;

function TSearchTool.Query(const aParams: TSearchParams): variant;
begin
  result := Editions.Search(aParams.query, aParams.since, aParams.&until,
    aParams.units, aParams.min_severity);
end;

function TEditionTool.Query(const aParams: TEditionParams): variant;
begin
  result := Editions.Edition(aParams.date);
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
    '"sizes":["512x512"]}]}', [SITE_URL, SITE_URL, SITE_URL]));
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

procedure AddTools(aServer: TMcpServer; aEditions: TEditions);
const
  FILTERS = 'units: comma-separated unit names or prefixes, e.g. ' +
    '"mormot.rest, mormot.net.client"; omit it for all. ' +
    'min_severity: low, medium, high or critical. ';
  LIMITS = 'At most 40 changes are returned, newest edition first and most ' +
    'severe first within each one; "omitted" counts the rest. ';
  TEXTS = 'Read-only. Texts are in English: translate them for the user, but ' +
    'keep unit, type and method names verbatim.';
var
  new: TWhatsNewTool;
  search: TSearchTool;
  edition: TEditionTool;
  ref: IMcpTool; // a tool is owned by reference count
begin
  // FPC 3.2 has no RTTI for the fields of a plain record
  if not RecordHasFields(TypeInfo(TWhatsNewParams)) then
    Rtti.RegisterFromText([
      TypeInfo(TWhatsNewParams), 'since,units,min_severity:RawUtf8',
      TypeInfo(TSearchParams),   'query,since,until,units,min_severity:RawUtf8',
      TypeInfo(TEditionParams),  'date:RawUtf8']);

  new := TWhatsNewTool.Create('whats_new',
    'What changed in the mORMot2 framework (synopse/mORMot2), from the ' +
    'reviewed mORMot2 Daily editions. Use it for a morning briefing. ' +
    'since: ISO date YYYY-MM-DD, all editions from that day on; omit it ' +
    'for the latest edition only. ' + FILTERS + LIMITS + TEXTS);
  ref := new;
  new.Editions := aEditions;
  new.MarkOptional(['since', 'units', 'min_severity']);
  aServer.RegisterTool(ref);

  search := TSearchTool.Create('search_changes',
    'Search all the mORMot2 Daily editions for past changes of the mORMot2 ' +
    'framework: when something changed, or everything about a topic. ' +
    'query: words that must all appear in a change, in any case: a topic, a ' +
    'unit, type or method name, or a commit id of 7 digits or more. Plain ' +
    'text, in English, no operators: prefer one or two words. since, until: ' +
    'ISO dates YYYY-MM-DD, both included; omit them for the whole history. ' +
    FILTERS + LIMITS + TEXTS);
  ref := search;
  search.Editions := aEditions;
  search.MarkOptional(['since', 'until', 'units', 'min_severity']);
  aServer.RegisterTool(ref);

  edition := TEditionTool.Create('get_edition',
    'One whole mORMot2 Daily edition: introduction, summary, risk level, ' +
    'upgrade advice and changes. Use it to read a given day or before an ' +
    'upgrade. date: ISO date YYYY-MM-DD; omit it for the latest edition. ' +
    'At most 40 changes are returned, most severe first; "omitted" counts ' +
    'the rest. ' + TEXTS);
  ref := edition;
  edition.Editions := aEditions;
  edition.MarkOptional(['date']);
  aServer.RegisterTool(ref);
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
  port: integer;
  cache: TFileName;
  site: RawUtf8;
begin
  port := 8090;
  if ParamCount > 0 then
    port := StrToIntDef(ParamStr(1), port);
  cache := GetEnvironmentVariable('STATE_DIRECTORY'); // set by systemd
  if cache = '' then
    cache := Executable.ProgramFilePath;
  StringToUtf8(GetEnvironmentVariable('DAILY_SITE'), site);
  if site = '' then
    site := SITE_URL;
  editions := TEditions.Create(site, MakePath([cache, 'data.json']));
  try
    ConsoleWrite('% refresh %', [NowUtcToString, editions.Refresh]);
    timer := TSynBackgroundTimer.Create('editions');
    server := TMcpServer.Create('mormot2-daily', '0.2.0');
    try
      timer.Enable(editions.OnTimer, REFRESH_SECS);
      AddTools(server, editions);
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
