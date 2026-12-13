/// the published editions, pulled from the static site and queried in memory
// - GitHub stays the only producer: this unit never writes anything upstream,
//   it follows data.json with a conditional GET, so an unchanged day costs a 304
unit daily.editions;

{$I mormot.defines.inc}

interface

uses
  sysutils,
  mormot.core.base,
  mormot.core.os,
  mormot.core.unicode,
  mormot.core.text,
  mormot.core.datetime,
  mormot.core.data,
  mormot.core.variants,
  mormot.core.json,
  mormot.core.threads,
  mormot.net.http,
  mormot.net.client;

const
  /// more entries than this make a briefing nobody reads
  // - the answer reports how many were left out, never drops them silently
  MAX_ENTRIES = 40;

type
  /// raised on a request the caller can fix (bad date, unknown severity)
  EEditions = class(ESynException);

  /// thread-safe in-memory copy of the published data.json
  TEditions = class
  private
    fLock: TRWLightLock;
    fDoc: variant;      // the whole payload, replaced as one value
    fETag: RawUtf8;
    fUrl: RawUtf8;
    fSite: RawUtf8;
    fCacheFile: TFileName;
    function Load(const aJson: RawUtf8): boolean;
    function Snapshot: variant;
  public
    /// aSite is the public origin, e.g. https://mormot2daily.fsb.dev
    constructor Create(const aSite: RawUtf8; const aCacheFile: TFileName);
    /// one conditional GET; keeps the previous content on any failure
    // - returns a one-line outcome for the log
    function Refresh: RawUtf8;
    /// TSynBackgroundTimer callback
    procedure OnTimer(Sender: TSynBackgroundTimer; const Msg: RawUtf8);
    /// date of the newest edition, '' before the first successful load
    function Latest: RawUtf8;
    /// the changes of every edition dated aSince or later
    // - aSince='' means the newest edition only
    // - aUnits is a comma-separated list of unit names or prefixes
    function WhatsNew(const aSince, aUnits, aMinSeverity: RawUtf8): variant;
  end;

/// true if aUnit is aPrefix itself or lives below it
// - 'mormot.rest' matches mormot.rest.client, not mormot.restful
function UnitMatches(const aUnit, aPrefix: RawUtf8): boolean;


implementation

const
  SEVERITIES: array[0..3] of RawUtf8 = (
    'low', 'medium', 'high', 'critical');

function SeverityRank(const aSeverity: RawUtf8): PtrInt;
begin
  for result := 0 to high(SEVERITIES) do
    if IdemPropNameU(SEVERITIES[result], aSeverity) then
      exit;
  result := -1;
end;

function UnitMatches(const aUnit, aPrefix: RawUtf8): boolean;
var
  p: RawUtf8;
begin
  p := LowerCase(TrimU(aPrefix));
  if EndWith(p, '.*') then
    SetLength(p, length(p) - 2);
  result := (p <> '') and
            StartWithExact(LowerCase(aUnit) + '.', p + '.');
end;

function AnyUnitMatches(aUnits: PDocVariantData;
  const aPrefixes: TRawUtf8DynArray): boolean;
var
  u, p: PtrInt;
begin
  result := true;
  for u := 0 to aUnits^.Count - 1 do
    for p := 0 to high(aPrefixes) do
      if UnitMatches(VariantToUtf8(aUnits^.Values[u]), aPrefixes[p]) then
        exit;
  result := false;
end;

function IsIsoDate(const aText: RawUtf8): boolean;
begin
  result := (length(aText) = 10) and
            (aText[5] = '-') and
            (aText[8] = '-') and
            (Iso8601ToDateTime(aText) <> 0);
end;


{ TEditions }

constructor TEditions.Create(const aSite: RawUtf8; const aCacheFile: TFileName);
begin
  inherited Create;
  fSite := aSite;
  fUrl := aSite + '/data.json';
  fCacheFile := aCacheFile;
  // serve yesterday's copy straight away if the site is unreachable at startup
  if fCacheFile <> '' then
    Load(StringFromFile(fCacheFile));
end;

function TEditions.Load(const aJson: RawUtf8): boolean;
var
  doc: variant;
  list: PDocVariantData;
begin
  result := false;
  if aJson = '' then
    exit;
  doc := _JsonFast(aJson);
  if not _Safe(doc)^.GetAsArray('editions', list) or
     (list^.Count = 0) then
    exit;
  fLock.WriteLock;
  try
    fDoc := doc;
  finally
    fLock.WriteUnLock;
  end;
  result := true;
end;

function TEditions.Snapshot: variant;
begin
  fLock.ReadLock;
  try
    result := fDoc;
  finally
    fLock.ReadUnLock;
  end;
end;

function TEditions.Refresh: RawUtf8;
var
  body, head, headers: RawUtf8;
  status: integer;
begin
  if fETag <> '' then
    head := 'If-None-Match: ' + fETag;
  status := 0;
  body := HttpGet(fUrl, head, @headers, {notsocket=}false, @status, 20000);
  if status = HTTP_NOTMODIFIED then
    exit('unchanged');
  if status <> HTTP_SUCCESS then
    exit(FormatUtf8('failed: HTTP %, keeping edition %', [status, Latest]));
  if not Load(body) then
    exit(FormatUtf8('failed: unusable payload, keeping edition %', [Latest]));
  FindNameValue(headers, 'ETAG:', fETag);
  if fCacheFile <> '' then
    FileFromString(body, fCacheFile);
  result := FormatUtf8('loaded % bytes, latest edition %',
    [length(body), Latest]);
end;

procedure TEditions.OnTimer(Sender: TSynBackgroundTimer; const Msg: RawUtf8);
begin
  try
    ConsoleWrite('% refresh %', [NowUtcToString, Refresh]);
  except
    on E: Exception do // a network error must not end the timer thread
      ConsoleWrite('% refresh %: %', [NowUtcToString, E.ClassName, E.Message]);
  end;
end;

function TEditions.Latest: RawUtf8;
var
  doc: variant;
  list: PDocVariantData;
begin
  result := '';
  doc := Snapshot;
  if _Safe(doc)^.GetAsArray('editions', list) and
     (list^.Count > 0) then
    result := _Safe(list^.Values[0])^.U['date']; // newest first
end;

function TEditions.WhatsNew(
  const aSince, aUnits, aMinSeverity: RawUtf8): variant;
var
  doc: variant;
  list, entries, units, edition, entry: PDocVariantData;
  prefixes: TRawUtf8DynArray;
  since, date: RawUtf8;
  minrank, rank, e, i, kept, matched: PtrInt;
  res, outeditions, outentries: TDocVariantData;
begin
  doc := Snapshot;
  if not _Safe(doc)^.GetAsArray('editions', list) then
    raise EEditions.CreateU('No edition is loaded yet, retry in a minute');
  since := TrimU(aSince);
  if since = '' then
    since := _Safe(list^.Values[0])^.U['date']
  else if not IsIsoDate(since) then
    raise EEditions.CreateUtf8('since must be YYYY-MM-DD, not "%"', [aSince]);
  minrank := 0;
  if TrimU(aMinSeverity) <> '' then
  begin
    minrank := SeverityRank(TrimU(aMinSeverity));
    if minrank < 0 then
      raise EEditions.CreateUtf8('min_severity must be low, medium, high or ' +
        'critical, not "%"', [aMinSeverity]);
  end;
  if TrimU(aUnits) <> '' then
    CsvToRawUtf8DynArray(pointer(aUnits), prefixes, ',', {trim=}true);

  kept := 0;
  matched := 0;
  outeditions.InitFast(dvArray);
  for e := 0 to list^.Count - 1 do
  begin
    edition := _Safe(list^.Values[e]);
    date := edition^.U['date'];
    if date < since then
      break; // newest first, and ISO dates sort as text
    outentries.Clear;
    outentries.InitFast(dvArray);
    if edition^.GetAsArray('entries', entries) then
      // most severe first, so that the cap drops the least important ones
      for rank := high(SEVERITIES) downto minrank do
        for i := 0 to entries^.Count - 1 do
        begin
          entry := _Safe(entries^.Values[i]);
          if SeverityRank(entry^.U['severity']) <> rank then
            continue;
          if (prefixes <> nil) and
             not (entry^.GetAsArray('units', units) and
                  AnyUnitMatches(units, prefixes)) then
            continue;
          inc(matched);
          if kept >= MAX_ENTRIES then
            continue;
          inc(kept);
          outentries.AddItem(_ObjFast([
            'headline',     entry^.U['headline'],
            'severity',     entry^.U['severity'],
            'category',     entry^.U['category'],
            'action',       entry^.U['action'],
            'units',        entry^.Value['units'],
            'what_changed', entry^.U['what_changed'],
            'impact',       entry^.U['impact'],
            'url',          entry^.U['url']]));
        end;
    if outentries.Count = 0 then
      continue;
    outeditions.AddItem(_ObjFast([
      'date',       date,
      'title',      edition^.U['title'],
      'risk_level', edition^.U['risk_level'],
      'url',        fSite + '/edition/' + date + '.html',
      'entries',    variant(outentries)]));
  end;
  res.InitObject([
    'since',          since,
    'latest_edition', _Safe(list^.Values[0])^.U['date'],
    'matched',        matched,
    'omitted',        matched - kept,
    'editions',       variant(outeditions)], JSON_FAST);
  result := variant(res);
end;


end.
