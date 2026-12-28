export type InputFormat = "journal" | "timeclock" | "timedot";

export declare const INPUT_FORMATS: readonly InputFormat[];
export declare const FORMAT_FEATURES: Readonly<Record<InputFormat, readonly string[]>>;

export interface FormatSupportResult {
  supported: boolean;
  missing: string[];
}

export declare function formatSupport(
  info: Pick<EngineInfo, "features"> | null | undefined,
  format: string
): FormatSupportResult;

export interface BridgeResultBase {
  ok: boolean;
  error?: string;
  unsupported?: boolean;
  warnings?: string[];
}

export interface BridgeOk<T> extends BridgeResultBase {
  ok: true;
  data: T;
}

export interface BridgeErr extends BridgeResultBase {
  ok: false;
  error: string;
}

export type BridgeResponse<T> = BridgeOk<T> | BridgeErr;

export interface DownloadProgress {
  loaded: number;
  total: number | null;
  url: string;
}

export interface InitOptions {
  wasmUrl?: string;
  glueUrl?: string;
  wasmBytes?: ArrayBuffer | ArrayBufferView;
  glueFactory?: (exports: Record<string, unknown>) => Record<string, unknown>;
  fs?: VirtualFS;
  isolated?: boolean;
  wasiEnv?: Record<string, string | null | undefined>;
  wasiShim?: unknown;
  useDstRule?: boolean;
  debug?: boolean;
  onProgress?: (progress: DownloadProgress) => void;
  onStdout?: (line: string) => void;
  onStderr?: (line: string) => void;
}

export interface WorkerInitOptions extends Omit<InitOptions, "fs" | "isolated" | "wasiShim" | "glueFactory"> {
  workerUrl?: string | URL;
  worker?: Worker;
  signal?: AbortSignal;
}

export interface VirtualStat {
  type: "file" | "directory";
  path: string;
  size: number;
}

export declare class VirtualFS {
  setFile(path: string, content: string | Uint8Array | ArrayBuffer | ArrayBufferView): string;
  setFiles(entries: Record<string, string | Uint8Array> | Map<string, string | Uint8Array> | Iterable<[string, string | Uint8Array]>): void;
  getBytes(path: string): Uint8Array | null;
  getFile(path: string): string | null;
  hasFile(path: string): boolean;
  deleteFile(path: string): boolean;
  renameFile(oldPath: string, newPath: string): boolean;
  stat(path: string): VirtualStat | null;
  clear(): void;
  list(prefix?: string): string[];
  toPreopenDirectory(wasiShim: unknown): unknown;
}

export declare const BridgeStorage: VirtualFS;
export declare function loadWasiShim(override?: unknown): Promise<unknown>;
export declare function createWasiEnvironment(options?: {
  fs?: VirtualFS;
  wasiShim?: unknown;
  wasiEnv?: Record<string, string | null | undefined>;
  onStdout?: (line: string) => void;
  onStderr?: (line: string) => void;
  useDstRule?: boolean;
  debug?: boolean;
}): Promise<unknown>;
export declare function posixTimeZone(date?: Date): string;
export declare function posixTimeZoneRule(year?: number): string;

export interface ForecastSpan {
  from?: string;
  to?: string;
}

export interface ParseOptions {
  forecast?: boolean | ForecastSpan;
  auto?: boolean;
  strict?: boolean;
  ignoreAssertions?: boolean;
  inferCosts?: boolean;
  inferEquity?: boolean;
  inferMarketPrices?: boolean;
  aliases?: string[];
  pivot?: string;
  today?: string;
  closeApplyAccount?: boolean;
  /** Virtual workspace path of the root file (e.g. `"2025/2025.journal"`) used to resolve relative `include` directives. */
  filePath?: string;
}

export interface CsvParseOptions extends ParseOptions {
  format?: "csv" | "tsv" | "ssv";
  separator?: string;
}

export interface LoadInfo {
  format: InputFormat;
  asOf?: string;
  utcOffsetMinutes?: number;
  parseMs?: number;
  txnCount?: number;
  fileCount?: number;
  filePath?: string;
}

export interface LoadResult extends BridgeResultBase {
  handle?: number;
  format?: InputFormat;
  asOf?: string;
  utcOffsetMinutes?: number;
  parseMs?: number;
  txnCount?: number;
  fileCount?: number;
  filePath?: string;
}

export type IntervalUnit = "day" | "days" | "week" | "weeks" | "month" | "months" | "quarter" | "quarters" | "year" | "years";
export type IntervalOption =
  | "none"
  | "daily"
  | "weekly"
  | "biweekly"
  | "monthly"
  | "bimonthly"
  | "quarterly"
  | "yearly"
  | { unit: IntervalUnit; count?: number };

export type ValueOption =
  | "then"
  | "end"
  | "now"
  | string
  | { type?: "then" | "end" | "now"; date?: string; currency?: string };

export type OutputFormat = "json" | "txt" | "csv" | "tsv" | "html" | "ledger" | "svg" | "chart";

export interface SvgOptions {
  styles?: boolean;
  dark?: boolean;
  width?: number;
  plotHeight?: number;
  dateScale?: boolean;
  ids?: string;
}

export interface ReportOptions {
  period?: string;
  interval?: IntervalOption;
  accountListMode?: "flat" | "tree";
  depth?: number | string;
  foldDepth?: number;
  drop?: number;
  empty?: boolean;
  average?: boolean;
  rowTotal?: boolean;
  noTotal?: boolean;
  percent?: boolean;
  invert?: boolean;
  sortAmount?: boolean;
  real?: boolean;
  date2?: boolean;
  statuses?: Array<"Unmarked" | "Pending" | "Cleared">;
  pivot?: string;
  balanceCalc?: "change" | "budget" | "valuechange" | "gain" | "postingsCount" | "transactionsCount";
  balanceAccum?: "perPeriod" | "cumulative" | "historical";
  cost?: null | "toCost" | "toTransactedCost";
  value?: null | ValueOption;
  valueCurrency?: string;
  inferPrices?: boolean;
  today?: string;
  format?: OutputFormat;
  declarables?: "all" | "used" | "declared" | "undeclared" | "unused";
  values?: boolean;
  checks?: string[];
  asserts?: string[];
  inferMarketPrices?: boolean;
  showReverse?: boolean;
  showAliases?: boolean;
  summary?: boolean;
  closeMode?: "clopen" | "close" | "open" | "retain" | "assert" | "assign";
  closeAccount?: string;
  openAccount?: string;
  retainAccount?: string;
  closeDescription?: string;
  openDescription?: string;
  assertionType?: "=" | "==" | "=*" | "==*";
  lots?: boolean;
  investment?: string;
  pnl?: string;
  activityMode?: "txns" | "postings";
  chartReport?: string;
  svg?: SvgOptions;
}

export interface SourceSpan {
  startLine: number;
  endLine: number;
}

export interface SourcePos {
  file: string;
  line: number;
  column: number;
}

export interface AmountJSON {
  acommodity: string;
  aquantity: {
    decimalMantissa: number;
    decimalPlaces: number;
    floatingPoint: number;
  };
  astyle: Record<string, unknown>;
  acost: unknown;
}

export interface BalanceAssertionJSON {
  amount: AmountJSON;
  inclusive: boolean;
  total: boolean;
  line: number;
}

export interface RichPosting {
  account: string;
  amount: string;
  amounts: AmountJSON[];
  tags: [string, string][];
  status: "Unmarked" | "Pending" | "Cleared";
  date: string | null;
  date2: string | null;
  realness: "RealPosting" | "VirtualPosting" | "BalancedVirtualPosting";
  comment: string;
  balanceAssertion: BalanceAssertionJSON | null;
  isGenerated: boolean;
}

export interface RichTransaction {
  id: number;
  date: string;
  date2: string | null;
  status: "Unmarked" | "Pending" | "Cleared";
  code: string;
  description: string;
  payee: string;
  note: string;
  comment: string;
  tags: [string, string][];
  isGenerated: boolean;
  isModified: boolean;
  sourceSpan: SourceSpan | null;
  postings: RichPosting[];
  rawText: string;
  source: string;
  editable: boolean;
  blockedReason: string | null;
}

export interface CheckResult {
  name: string;
  valid: boolean;
  error?: string;
  rule?: string;
}

export interface ChartResult {
  chart: Record<string, unknown>;
  svg: string;
  csv: string;
}

export interface EngineInfo extends BridgeResultBase {
  bridgeVersion: number;
  hledgerLib: string | null;
  formats?: InputFormat[];
  clock?: { asOf: string; utcOffsetMinutes: number };
  activeHandles?: number;
  features: string[];
}

export interface MemoryStats {
  ok: true;
  wasmMemoryBytes: number | null;
  activeHandles: number | null;
  isLoaded: boolean;
  format: InputFormat | null;
}

export interface MutationResult extends BridgeResultBase {
  data?: string;
  rawText?: string;
  file?: string;
  deleted?: number;
  transaction?: RichTransaction;
}

export interface FormatTransactionInput {
  date: string;
  date2?: string;
  status?: "Unmarked" | "Pending" | "Cleared" | "" | "!" | "*";
  code?: string;
  description?: string;
  payee?: string;
  note?: string;
  comment?: string;
  format?: "journal" | "ledger";
  postings: Array<{
    account: string;
    amount?: string;
    status?: "Unmarked" | "Pending" | "Cleared" | "" | "!" | "*";
    comment?: string;
    realness?: "real" | "virtual" | "balancedVirtual" | "RealPosting" | "VirtualPosting" | "BalancedVirtualPosting";
    balanceAssertion?: {
      amount: string;
      type?: "=" | "==" | "=*" | "==*";
      inclusive?: boolean;
      total?: boolean;
    };
  }>;
}

export interface TimeDiagnostic {
  line: number;
  severity: "error" | "warning";
  code: string;
  message: string;
}

export interface TimeclockInspection {
  asOf: string;
  utcOffsetMinutes: number;
  entries: Array<{
    code: string;
    timestamp: string;
    date: string;
    time: string;
    account: string;
    description: string;
    comment: string;
    tags: [string, string][];
    sourceLine: number;
    rawLine: string;
  }>;
  sessions: Array<{
    account: string;
    description: string;
    comment: string;
    tags: [string, string][];
    startTime: string;
    endTime: string;
    startDate: string;
    endDate: string;
    isOpen: boolean;
    crossesMidnight: boolean;
    durationSeconds: number;
    durationHours: number;
    startLine: number;
    endLine: number | null;
  }>;
  diagnostics: TimeDiagnostic[];
}

export interface TimedotInspection {
  days: Array<{
    date: string;
    description: string;
    comment: string;
    tags: [string, string][];
    sourceLine: number;
    endLine: number;
    totalHours: number;
    entries: TimedotInspection["entries"];
  }>;
  entries: Array<{
    date: string;
    account: string;
    rawNotation: string;
    hours: number;
    letterGroups: Array<{ letter: string; hours: number }>;
    tags: [string, string][];
    comment: string;
    sourceLine: number;
  }>;
  diagnostics: TimeDiagnostic[];
}

export interface CsvPreview {
  separator: string;
  headers: string[];
  rows: string[][];
  rowCount: number;
  columnCount: number;
}

export declare class HledgerSession {
  static init(options?: InitOptions): Promise<HledgerSession>;

  readonly fs: VirtualFS;
  readonly isLoaded: boolean;
  readonly format: InputFormat | null;
  readonly loadInfo: LoadInfo | null;

  loadFile(text: string, format: InputFormat, options?: ParseOptions): Promise<LoadResult>;
  loadTimeclock(text: string, options?: ParseOptions): Promise<LoadResult>;
  loadTimedot(text: string, options?: ParseOptions): Promise<LoadResult>;
  loadJournal(journalText: string, forecastOrOptions?: boolean | ParseOptions, extraOptions?: ParseOptions): Promise<LoadResult>;
  parseCsv(csvText: string, rulesText: string, options?: CsvParseOptions | boolean): Promise<LoadResult>;
  parseCsvPreview(csvText: string, separator?: string): Promise<BridgeResponse<CsvPreview>>;

  runReport<T = unknown>(name: string, query?: string, options?: ReportOptions | null): Promise<BridgeResponse<T>>;
  accounts(query?: string, options?: ReportOptions | null): Promise<BridgeResponse<string[]>>;
  balance<T = unknown>(query?: string, options?: ReportOptions | null): Promise<BridgeResponse<T>>;
  multiBalance<T = unknown>(query?: string, options?: ReportOptions | null): Promise<BridgeResponse<T>>;
  check(query?: string, options?: ReportOptions | null): Promise<BridgeResponse<CheckResult[]>>;
  checkStrict(query?: string, options?: ReportOptions | null): Promise<BridgeResponse<CheckResult[]>>;
  register<T = unknown>(query?: string, options?: ReportOptions | null): Promise<BridgeResponse<T>>;
  aregister<T = unknown>(query?: string, options?: ReportOptions | null): Promise<BridgeResponse<T>>;
  print<T = unknown>(query?: string, options?: ReportOptions | null): Promise<BridgeResponse<T>>;
  printText(query?: string, options?: ReportOptions | null): Promise<BridgeResponse<string>>;
  prices<T = unknown>(query?: string, options?: ReportOptions | null): Promise<BridgeResponse<T>>;
  payees(query?: string, options?: ReportOptions | null): Promise<BridgeResponse<string[]>>;
  commodities(query?: string, options?: ReportOptions | null): Promise<BridgeResponse<string[]>>;
  tags<T = string[] | Record<string, string[]>>(query?: string, options?: ReportOptions | null): Promise<BridgeResponse<T>>;
  descriptions(query?: string, options?: ReportOptions | null): Promise<BridgeResponse<string[]>>;
  codes(query?: string, options?: ReportOptions | null): Promise<BridgeResponse<string[]>>;
  notes(query?: string, options?: ReportOptions | null): Promise<BridgeResponse<string[]>>;
  files(): Promise<BridgeResponse<{ files: Array<{ path: string; depth: number; lines: number }>; auxFiles: Array<{ path: string; includes: string[] }> }>>;
  accountTypes(): Promise<BridgeResponse<Array<{ account: string; type: string | null }>>>;
  stats<T = Record<string, unknown>>(query?: string, options?: ReportOptions | null): Promise<BridgeResponse<T>>;
  activity<T = unknown>(query?: string, options?: ReportOptions | null): Promise<BridgeResponse<T>>;
  holdings<T = unknown>(query?: string, options?: ReportOptions | null): Promise<BridgeResponse<T>>;
  lots<T = unknown>(query?: string, options?: ReportOptions | null): Promise<BridgeResponse<T>>;
  roi<T = unknown>(query?: string, options?: ReportOptions | null): Promise<BridgeResponse<T>>;
  close<T = unknown>(query?: string, options?: ReportOptions | null): Promise<BridgeResponse<T>>;
  balancesheet<T = unknown>(query?: string, options?: ReportOptions | null): Promise<BridgeResponse<T>>;
  balancesheetequity<T = unknown>(query?: string, options?: ReportOptions | null): Promise<BridgeResponse<T>>;
  incomestatement<T = unknown>(query?: string, options?: ReportOptions | null): Promise<BridgeResponse<T>>;
  cashflow<T = unknown>(query?: string, options?: ReportOptions | null): Promise<BridgeResponse<T>>;
  budget<T = unknown>(query?: string, options?: ReportOptions | null): Promise<BridgeResponse<T>>;
  chart(reportName?: string, query?: string, options?: ReportOptions): Promise<BridgeResponse<ChartResult>>;

  getJournalJSON(): Promise<BridgeResponse<RichTransaction[]> & { format?: InputFormat | "csv" }>;
  getDirectives(): Promise<BridgeResponse<Record<string, unknown>>>;
  inspectTimeclock(text: string, options?: { now?: string }): Promise<BridgeResponse<TimeclockInspection>>;
  inspectTimedot(text: string): Promise<BridgeResponse<TimedotInspection>>;

  balanceTransaction(txnText: string, optionsOrForecast?: boolean | ParseOptions): Promise<MutationResult>;
  previewTransaction(txnText: string, optionsOrForecast?: boolean | ParseOptions): Promise<MutationResult>;
  formatTransaction(txnObj: FormatTransactionInput): Promise<BridgeResponse<string>>;
  updateTransaction(index: number, txnText: string, optionsOrForecast?: boolean | ParseOptions): Promise<MutationResult>;
  updateTransactionInFile(index: number, txnText: string, optionsOrForecast?: boolean | ParseOptions): Promise<MutationResult>;
  deleteTransaction(index: number, optionsOrForecast?: boolean | ParseOptions): Promise<MutationResult>;
  deleteTransactions(indices: number[], optionsOrForecast?: boolean | ParseOptions): Promise<MutationResult>;
  deleteTransactionsInFile(indices: number[], optionsOrForecast?: boolean | ParseOptions): Promise<MutationResult>;

  engineInfo(): Promise<EngineInfo>;
  memoryStats(): Promise<MemoryStats>;
  setTimeZone(tzString: string): Promise<BridgeResultBase & { clock?: { asOf: string; utcOffsetMinutes: number } }>;
  dispose(): Promise<void>;
}

export interface AsyncVirtualFS {
  setFile(path: string, content: string | Uint8Array, signal?: AbortSignal | null): Promise<string>;
  setFiles(entries: Record<string, string | Uint8Array> | Map<string, string | Uint8Array>, signal?: AbortSignal | null): Promise<void>;
  getFile(path: string, signal?: AbortSignal | null): Promise<string | null>;
  getBytes(path: string, signal?: AbortSignal | null): Promise<Uint8Array | null>;
  hasFile(path: string, signal?: AbortSignal | null): Promise<boolean>;
  deleteFile(path: string, signal?: AbortSignal | null): Promise<boolean>;
  renameFile(oldPath: string, newPath: string, signal?: AbortSignal | null): Promise<boolean>;
  stat(path: string, signal?: AbortSignal | null): Promise<VirtualStat | null>;
  clear(signal?: AbortSignal | null): Promise<void>;
  list(prefix?: string, signal?: AbortSignal | null): Promise<string[]>;
}

export declare class HledgerWorkerSession {
  static init(options?: WorkerInitOptions): Promise<HledgerWorkerSession>;

  readonly fs: AsyncVirtualFS;
  readonly isLoaded: boolean;
  readonly format: InputFormat | null;
  readonly loadInfo: LoadInfo | null;
  readonly terminated: boolean;

  loadFile(text: string, format: InputFormat, options?: ParseOptions, signal?: AbortSignal | null): Promise<LoadResult>;
  loadTimeclock(text: string, options?: ParseOptions, signal?: AbortSignal | null): Promise<LoadResult>;
  loadTimedot(text: string, options?: ParseOptions, signal?: AbortSignal | null): Promise<LoadResult>;
  loadJournal(journalText: string, forecastOrOptions?: boolean | ParseOptions, signal?: AbortSignal | null): Promise<LoadResult>;
  loadJournal(journalText: string, forecast: boolean, extraOptions: ParseOptions, signal?: AbortSignal | null): Promise<LoadResult>;
  parseCsv(csvText: string, rulesText: string, options?: CsvParseOptions | boolean, signal?: AbortSignal | null): Promise<LoadResult>;
  parseCsvPreview(csvText: string, separator?: string, signal?: AbortSignal | null): Promise<BridgeResponse<CsvPreview>>;

  runReport<T = unknown>(name: string, query?: string, options?: ReportOptions | null, signal?: AbortSignal | null): Promise<BridgeResponse<T>>;
  accounts(query?: string, options?: ReportOptions | null, signal?: AbortSignal | null): Promise<BridgeResponse<string[]>>;
  balance<T = unknown>(query?: string, options?: ReportOptions | null, signal?: AbortSignal | null): Promise<BridgeResponse<T>>;
  multiBalance<T = unknown>(query?: string, options?: ReportOptions | null, signal?: AbortSignal | null): Promise<BridgeResponse<T>>;
  check(query?: string, options?: ReportOptions | null, signal?: AbortSignal | null): Promise<BridgeResponse<CheckResult[]>>;
  checkStrict(query?: string, options?: ReportOptions | null, signal?: AbortSignal | null): Promise<BridgeResponse<CheckResult[]>>;
  register<T = unknown>(query?: string, options?: ReportOptions | null, signal?: AbortSignal | null): Promise<BridgeResponse<T>>;
  aregister<T = unknown>(query?: string, options?: ReportOptions | null, signal?: AbortSignal | null): Promise<BridgeResponse<T>>;
  print<T = unknown>(query?: string, options?: ReportOptions | null, signal?: AbortSignal | null): Promise<BridgeResponse<T>>;
  printText(query?: string, options?: ReportOptions | null, signal?: AbortSignal | null): Promise<BridgeResponse<string>>;
  prices<T = unknown>(query?: string, options?: ReportOptions | null, signal?: AbortSignal | null): Promise<BridgeResponse<T>>;
  payees(query?: string, options?: ReportOptions | null, signal?: AbortSignal | null): Promise<BridgeResponse<string[]>>;
  commodities(query?: string, options?: ReportOptions | null, signal?: AbortSignal | null): Promise<BridgeResponse<string[]>>;
  tags<T = string[] | Record<string, string[]>>(query?: string, options?: ReportOptions | null, signal?: AbortSignal | null): Promise<BridgeResponse<T>>;
  descriptions(query?: string, options?: ReportOptions | null, signal?: AbortSignal | null): Promise<BridgeResponse<string[]>>;
  codes(query?: string, options?: ReportOptions | null, signal?: AbortSignal | null): Promise<BridgeResponse<string[]>>;
  notes(query?: string, options?: ReportOptions | null, signal?: AbortSignal | null): Promise<BridgeResponse<string[]>>;
  files(signal?: AbortSignal | null): Promise<BridgeResponse<unknown>>;
  accountTypes(signal?: AbortSignal | null): Promise<BridgeResponse<Array<{ account: string; type: string | null }>>>;
  stats<T = Record<string, unknown>>(query?: string, options?: ReportOptions | null, signal?: AbortSignal | null): Promise<BridgeResponse<T>>;
  activity<T = unknown>(query?: string, options?: ReportOptions | null, signal?: AbortSignal | null): Promise<BridgeResponse<T>>;
  holdings<T = unknown>(query?: string, options?: ReportOptions | null, signal?: AbortSignal | null): Promise<BridgeResponse<T>>;
  lots<T = unknown>(query?: string, options?: ReportOptions | null, signal?: AbortSignal | null): Promise<BridgeResponse<T>>;
  roi<T = unknown>(query?: string, options?: ReportOptions | null, signal?: AbortSignal | null): Promise<BridgeResponse<T>>;
  close<T = unknown>(query?: string, options?: ReportOptions | null, signal?: AbortSignal | null): Promise<BridgeResponse<T>>;
  balancesheet<T = unknown>(query?: string, options?: ReportOptions | null, signal?: AbortSignal | null): Promise<BridgeResponse<T>>;
  balancesheetequity<T = unknown>(query?: string, options?: ReportOptions | null, signal?: AbortSignal | null): Promise<BridgeResponse<T>>;
  incomestatement<T = unknown>(query?: string, options?: ReportOptions | null, signal?: AbortSignal | null): Promise<BridgeResponse<T>>;
  cashflow<T = unknown>(query?: string, options?: ReportOptions | null, signal?: AbortSignal | null): Promise<BridgeResponse<T>>;
  budget<T = unknown>(query?: string, options?: ReportOptions | null, signal?: AbortSignal | null): Promise<BridgeResponse<T>>;
  chart(reportName?: string, query?: string, options?: ReportOptions, signal?: AbortSignal | null): Promise<BridgeResponse<ChartResult>>;

  getJournalJSON(signal?: AbortSignal | null): Promise<BridgeResponse<RichTransaction[]> & { format?: InputFormat | "csv" }>;
  getDirectives(signal?: AbortSignal | null): Promise<BridgeResponse<Record<string, unknown>>>;
  inspectTimeclock(text: string, options?: { now?: string }, signal?: AbortSignal | null): Promise<BridgeResponse<TimeclockInspection>>;
  inspectTimedot(text: string, signal?: AbortSignal | null): Promise<BridgeResponse<TimedotInspection>>;

  balanceTransaction(txnText: string, optionsOrForecast?: boolean | ParseOptions, signal?: AbortSignal | null): Promise<MutationResult>;
  previewTransaction(txnText: string, optionsOrForecast?: boolean | ParseOptions, signal?: AbortSignal | null): Promise<MutationResult>;
  formatTransaction(txnObj: FormatTransactionInput, signal?: AbortSignal | null): Promise<BridgeResponse<string>>;
  updateTransaction(index: number, txnText: string, optionsOrForecast?: boolean | ParseOptions, signal?: AbortSignal | null): Promise<MutationResult>;
  updateTransactionInFile(index: number, txnText: string, optionsOrForecast?: boolean | ParseOptions, signal?: AbortSignal | null): Promise<MutationResult>;
  deleteTransaction(index: number, optionsOrForecast?: boolean | ParseOptions, signal?: AbortSignal | null): Promise<MutationResult>;
  deleteTransactions(indices: number[], optionsOrForecast?: boolean | ParseOptions, signal?: AbortSignal | null): Promise<MutationResult>;
  deleteTransactionsInFile(indices: number[], optionsOrForecast?: boolean | ParseOptions, signal?: AbortSignal | null): Promise<MutationResult>;

  engineInfo(signal?: AbortSignal | null): Promise<EngineInfo>;
  memoryStats(signal?: AbortSignal | null): Promise<MemoryStats>;
  setTimeZone(tzString: string, signal?: AbortSignal | null): Promise<BridgeResultBase & { clock?: { asOf: string; utcOffsetMinutes: number } }>;
  dispose(signal?: AbortSignal | null): Promise<void>;
  terminate(): void;
}
