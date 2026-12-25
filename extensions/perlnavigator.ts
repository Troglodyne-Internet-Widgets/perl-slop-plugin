/**
 * Perlnavigator LSP client for Pi.
 *
 * Pi has no LSP client, so this is a hand-rolled JSON-RPC-over-stdio
 * client that spawns `perlnavigator --stdio` (Debian's package needs the
 * flag; upstream is https://github.com/bscan/PerlNavigator) and exposes
 * its diagnostics, definition, hover, completion, symbols and formatting
 * to the model as tools.
 *
 * The server asks `workspace/configuration` for the `perlnavigator`
 * section per document, so settings travel inside the client instead of
 * per-machine editor config: perlPath is the absolute path of the `perl`
 * on PATH (here, the perlbrew perl), and the perlcritic/perltidy profiles
 * and includePaths come from the workspace root when they exist there.
 *
 * Learned from probing the Debian 0.6.0 server: other requests must wait
 * for the first publishDiagnostics after didOpen, because the server
 * fetches document settings and runs its checks asynchronously on didOpen
 * and the formatting handler reads that settings cache. The Perl
 * reference client is bin/perlnavigator-client.pl.
 */
import { spawn, spawnSync, type ChildProcessWithoutNullStreams } from "node:child_process";
import { existsSync, readFileSync, statSync } from "node:fs";
import path from "node:path";
import { Type } from "typebox";
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";

type JsonObject = Record<string, unknown>;

interface Position {
  line: number;
  character: number;
}

interface Range {
  start: Position;
  end: Position;
}

interface Diagnostic {
  range: Range;
  severity?: number;
  message?: string;
  source?: string;
}

interface Location {
  uri: string;
  range: Range;
}

const DIAGNOSTICS_TIMEOUT_MS = 15_000;
const REQUEST_TIMEOUT_MS = 30_000;

const fileUri = (file: string): string =>
  "file://" + file.replace(/([^A-Za-z0-9\/._~-])/g, (c) => `%${c.charCodeAt(0).toString(16).toUpperCase().padStart(2, "0")}`);

const uriToPath = (uri: string): string =>
  decodeURIComponent(uri.replace(/^file:\/\//, ""));

function which(command: string): string | undefined {
  const found = spawnSync("which", [command], { encoding: "utf8" });
  return found.status === 0 ? found.stdout.trim() || undefined : undefined;
}

function workspaceRoot(cwd: string): string {
  const rev = spawnSync("git", ["rev-parse", "--show-toplevel"], { cwd, encoding: "utf8" });
  return rev.status === 0 && rev.stdout.trim() ? rev.stdout.trim() : cwd;
}

function perlnavigatorSettings(root: string): JsonObject {
  const settings: JsonObject = { perlPath: which("perl") ?? "perl" };
  if (existsSync(path.join(root, ".perlcriticrc"))) settings.perlcriticProfile = path.join(root, ".perlcriticrc");
  if (existsSync(path.join(root, ".perltidyrc"))) settings.perltidyProfile = path.join(root, ".perltidyrc");
  if (existsSync(path.join(root, "lib")) && statSync(path.join(root, "lib")).isDirectory()) {
    settings.includePaths = [path.join(root, "lib")];
  }
  return settings;
}

class PerlnavigatorClient {
  private child: ChildProcessWithoutNullStreams | undefined;
  private buffer = Buffer.alloc(0);
  private nextId = 1;
  private pending = new Map<number, { resolve: (msg: JsonObject) => void; reject: (err: Error) => void }>();
  private diagnostics = new Map<string, Diagnostic[]>();
  /** How many publishDiagnostics each uri has produced, so a wait can ask
   *  for a publish newer than the one current when a change was sent.  The
   *  server publishes compile and critic diagnostics separately, and its
   *  didChange check is debounced, so a trailing publish from the previous
   *  text can arrive after the change. */
  private diagnosticsEpoch = new Map<string, number>();
  private diagnosticsWaiters = new Map<string, Array<{ epoch: number; resolve: () => void; reject: (err: Error) => void }>>();
  /** uri -> the text and version the server last held, for re-syncing on edit. */
  private openDocuments = new Map<string, { text: string; version: number }>();
  private initialized = false;
  private root: string;

  constructor(cwd: string) {
    this.root = workspaceRoot(cwd);
  }

  private settings(): JsonObject {
    return perlnavigatorSettings(this.root);
  }

  private start(): ChildProcessWithoutNullStreams {
    if (this.child) return this.child;
    const child = spawn("perlnavigator", ["--stdio"], { stdio: ["pipe", "pipe", "ignore"] });
    this.child = child;
    child.stdout.on("data", (chunk: Buffer) => this.onData(chunk));
    // A write to a dead pipe emits EPIPE on stdin; unhandled, that crashes Pi.
    child.stdin.on("error", () => {});
    child.on("exit", () => this.dropChild(new Error("perlnavigator exited")));
    child.on("error", (err) => this.dropChild(err));
    return child;
  }

  /** Forget everything the dead child knew: pending requests and diagnostics
   *  waiters are rejected, and the open-document and diagnostics caches are
   *  cleared, so the next call starts a fresh server and re-opens the files
   *  instead of waiting on state the new server never saw. */
  private dropChild(err: Error): void {
    for (const { reject } of this.pending.values()) reject(err);
    this.pending.clear();
    for (const waiters of this.diagnosticsWaiters.values()) {
      for (const waiter of waiters) waiter.reject(err);
    }
    this.diagnosticsWaiters.clear();
    this.child = undefined;
    this.initialized = false;
    this.buffer = Buffer.alloc(0);
    this.openDocuments.clear();
    this.diagnostics.clear();
    this.diagnosticsEpoch.clear();
  }

  private onData(chunk: Buffer): void {
    this.buffer = Buffer.concat([this.buffer, chunk]);
    for (;;) {
      const headerEnd = this.buffer.indexOf("\r\n\r\n");
      if (headerEnd === -1) return;
      const headers = this.buffer.subarray(0, headerEnd).toString("utf8");
      const length = Number(headers.match(/Content-Length:\s*(\d+)/i)?.[1]);
      if (!Number.isFinite(length)) {
        this.buffer = this.buffer.subarray(headerEnd + 4);
        continue;
      }
      if (this.buffer.length < headerEnd + 4 + length) return;
      const body = this.buffer.subarray(headerEnd + 4, headerEnd + 4 + length).toString("utf8");
      this.buffer = this.buffer.subarray(headerEnd + 4 + length);
      try {
        this.onMessage(JSON.parse(body) as JsonObject);
      } catch {
        // A malformed frame is not worth taking the client down for.
      }
    }
  }

  private onMessage(msg: JsonObject): void {
    if (typeof msg.id === "number" && typeof msg.method === "string") {
      this.answerServerRequest(msg);
      return;
    }
    if (typeof msg.id === "number") {
      const waiter = this.pending.get(msg.id);
      if (waiter) {
        this.pending.delete(msg.id);
        if ("error" in msg) waiter.reject(new Error(JSON.stringify(msg.error)));
        else waiter.resolve(msg);
      }
      return;
    }
    if (msg.method === "textDocument/publishDiagnostics") {
      const params = msg.params as { uri: string; diagnostics?: Diagnostic[] } | undefined;
      if (params?.uri) {
        this.diagnostics.set(params.uri, params.diagnostics ?? []);
        const epoch = (this.diagnosticsEpoch.get(params.uri) ?? 0) + 1;
        this.diagnosticsEpoch.set(params.uri, epoch);
        const remaining: Array<{ epoch: number; resolve: () => void; reject: (err: Error) => void }> = [];
        for (const waiter of this.diagnosticsWaiters.get(params.uri) ?? []) {
          if (epoch > waiter.epoch) waiter.resolve();
          else remaining.push(waiter);
        }
        if (remaining.length) this.diagnosticsWaiters.set(params.uri, remaining);
        else this.diagnosticsWaiters.delete(params.uri);
      }
    }
  }

  private answerServerRequest(msg: JsonObject): void {
    let result: unknown = null;
    if (msg.method === "workspace/configuration") {
      const items = (msg.params as { items?: unknown[] } | undefined)?.items ?? [];
      result = Array.from({ length: items.length }, () => this.settings());
    } else if (msg.method === "workspace/workspaceFolders") {
      result = [{ uri: fileUri(this.root), name: path.basename(this.root) }];
    }
    this.send({ jsonrpc: "2.0", id: msg.id, result });
  }

  private send(msg: JsonObject): void {
    const child = this.start();
    if (child.stdin.destroyed || !child.stdin.writable) return;
    const body = JSON.stringify(msg);
    child.stdin.write(`Content-Length: ${Buffer.byteLength(body)}\r\n\r\n${body}`);
  }

  request<T = unknown>(method: string, params?: unknown): Promise<T> {
    const id = this.nextId++;
    return new Promise<T>((resolve, reject) => {
      const timer = setTimeout(() => {
        this.pending.delete(id);
        reject(new Error(`perlnavigator: no answer to ${method} in ${REQUEST_TIMEOUT_MS / 1000}s`));
      }, REQUEST_TIMEOUT_MS);
      this.pending.set(id, {
        resolve: (msg) => {
          clearTimeout(timer);
          resolve(msg.result as T);
        },
        reject: (err) => {
          clearTimeout(timer);
          reject(err);
        },
      });
      this.send({ jsonrpc: "2.0", id, method, params });
    });
  }

  private notify(method: string, params?: unknown): void {
    this.send({ jsonrpc: "2.0", method, params });
  }

  async ensureInitialized(): Promise<void> {
    if (this.initialized) return;
    await this.request("initialize", {
      processId: null,
      rootUri: fileUri(this.root),
      workspaceFolders: null,
      capabilities: { workspace: { configuration: true } },
    });
    this.notify("initialized", {});
    this.initialized = true;
  }

  /** Open the document if needed, re-sync it when the file has changed
   *  since the server last saw it, and wait until the server has run its
   *  checks on the current text (publishDiagnostics), so later requests
   *  see the fetched document settings and the current version. */
  async ensureOpen(file: string): Promise<string> {
    await this.ensureInitialized();
    const uri = fileUri(path.resolve(file));
    const text = readFileSync(uriToPath(uri), "utf8");
    const held = this.openDocuments.get(uri);
    // Only wait when opening or re-syncing: a call on unchanged text uses
    // the cached diagnostics.  Capture the epoch first, so the wait below
    // blocks for a publish produced by this change, not a trailing one
    // from the previous text.
    const epoch = this.diagnosticsEpoch.get(uri) ?? 0;
    if (!held) {
      this.notify("textDocument/didOpen", {
        textDocument: { uri, languageId: "perl", version: 1, text },
      });
      this.openDocuments.set(uri, { text, version: 1 });
    } else if (held.text !== text) {
      // No range: a full-document replacement, which the server's
      // TextDocuments manager accepts.
      const version = held.version + 1;
      this.notify("textDocument/didChange", {
        textDocument: { uri, version },
        contentChanges: [{ text }],
      });
      // The server debounces didChange by a second; a save validates at
      // once, so the wait below sees the new text promptly instead of
      // possibly resolving on a straggler publish from the previous one.
      this.notify("textDocument/didSave", { textDocument: { uri } });
      this.openDocuments.set(uri, { text, version });
    } else {
      return uri;
    }
    await this.waitForFreshDiagnostics(uri, epoch);
    return uri;
  }

  /** Wait for a publishDiagnostics newer than `epoch`, then for publishes
   *  to go quiet: a validation that was already running when the change
   *  was sent can publish the previous text after the new one, and the
   *  latest publish is the one for the current text. */
  private async waitForFreshDiagnostics(uri: string, epoch: number): Promise<void> {
    await new Promise<void>((resolve, reject) => {
      const timer = setTimeout(
        () => reject(new Error(`perlnavigator: no diagnostics for ${uri} in ${DIAGNOSTICS_TIMEOUT_MS / 1000}s`)),
        DIAGNOSTICS_TIMEOUT_MS,
      );
      const waiters = this.diagnosticsWaiters.get(uri) ?? [];
      waiters.push({
        epoch,
        resolve: () => {
          clearTimeout(timer);
          resolve();
        },
        reject: (err) => {
          clearTimeout(timer);
          reject(err);
        },
      });
      this.diagnosticsWaiters.set(uri, waiters);
    });
    const deadline = Date.now() + DIAGNOSTICS_TIMEOUT_MS;
    let lastEpoch = this.diagnosticsEpoch.get(uri) ?? 0;
    let quietSince = Date.now();
    while (Date.now() - quietSince < 300) {
      if (Date.now() > deadline) throw new Error(`perlnavigator: diagnostics for ${uri} did not settle`);
      if (!this.child) throw new Error("perlnavigator exited");
      await new Promise((r) => setTimeout(r, 50));
      const current = this.diagnosticsEpoch.get(uri) ?? 0;
      if (current !== lastEpoch) {
        lastEpoch = current;
        quietSince = Date.now();
      }
    }
  }

  diagnosticsFor(uri: string): Diagnostic[] {
    return this.diagnostics.get(uri) ?? [];
  }

  async shutdown(): Promise<void> {
    if (!this.child) return;
    try {
      await this.request("shutdown", undefined);
      this.notify("exit");
    } catch {
      // Shutting down an already-dead server is fine.
    }
    this.child.kill();
    this.dropChild(new Error("perlnavigator shut down"));
  }
}

const SEVERITY_NAMES: Record<number, string> = { 1: "error", 2: "warning", 3: "information", 4: "hint" };

function formatLocation(location: Location): string {
  return `${uriToPath(location.uri)}:${location.range.start.line + 1}:${location.range.start.character + 1}`;
}

function applyEdits(text: string, edits: Array<{ range: Range; newText: string }>): string {
  const lines = text.split("\n");
  const ordered = [...edits].sort(
    (a, b) => b.range.start.line - a.range.start.line || b.range.start.character - a.range.start.character,
  );
  for (const edit of ordered) {
    const { start, end } = edit.range;
    const replacement = edit.newText.split("\n");
    const first = (lines[start.line] ?? "").slice(0, start.character) + replacement[0];
    const last = replacement[replacement.length - 1] + (lines[end.line] ?? "").slice(end.character);
    lines.splice(start.line, end.line - start.line + 1, first, ...replacement.slice(1, -1), last);
  }
  return lines.join("\n");
}

function textResult(text: string, details: Record<string, unknown> = {}) {
  return { content: [{ type: "text" as const, text }], details };
}

export default function (pi: ExtensionAPI) {
  if (process.env.PERL_SLOP_GATES === "0") return;
  let client: PerlnavigatorClient | undefined;

  const getClient = (cwd: string) => {
    client ??= new PerlnavigatorClient(cwd);
    return client;
  };

  pi.on("session_start", (_event, ctx) => {
    if (!which("perlnavigator")) {
      ctx.ui.notify("perl-slop: `perlnavigator` not found on PATH — LSP support is disabled (install: apt install perlnavigator).", "warning");
    }
  });

  pi.on("session_shutdown", async () => {
    await client?.shutdown();
    client = undefined;
  });

  const fileParam = Type.Object({ path: Type.String({ description: "Path to the Perl file." }) });
  const positionParams = Type.Object({
    path: Type.String({ description: "Path to the Perl file." }),
    line: Type.Number({ description: "0-based line." }),
    character: Type.Number({ description: "0-based character." }),
  });

  pi.registerTool({
    name: "perl_diagnostics",
    label: "Perl diagnostics",
    description:
      "Run Perlnavigator's syntax check and Perl::Critic over a Perl file and return its diagnostics. Use this before editing a file you did not just write.",
    parameters: fileParam,
    async execute(_id, params, _signal, _onUpdate, ctx) {
      try {
        const uri = await getClient(ctx.cwd).ensureOpen(params.path);
        const diagnostics = getClient(ctx.cwd).diagnosticsFor(uri);
        if (!diagnostics.length) return textResult(`No diagnostics for ${params.path}.`);
        return textResult(
          diagnostics
            .map((d) => `${params.path}:${d.range.start.line + 1}:${d.range.start.character + 1} ${SEVERITY_NAMES[d.severity ?? 0] ?? "diagnostic"}${d.source ? ` (${d.source})` : ""}: ${d.message ?? ""}`)
            .join("\n"),
        );
      } catch (err) {
        return textResult(`perlnavigator diagnostics failed: ${(err as Error).message}`);
      }
    },
  });

  pi.registerTool({
    name: "perl_definition",
    label: "Perl definition",
    description: "Go to the definition of the symbol at a 0-based line and character in a Perl file.",
    parameters: positionParams,
    async execute(_id, params, _signal, _onUpdate, ctx) {
      try {
        const uri = await getClient(ctx.cwd).ensureOpen(params.path);
        const result = await getClient(ctx.cwd).request<Location | Location[] | null>("textDocument/definition", {
          textDocument: { uri },
          position: { line: params.line, character: params.character },
        });
        if (!result) return textResult(`No definition at ${params.path}:${params.line + 1}:${params.character + 1}.`);
        const locations = Array.isArray(result) ? result : [result];
        return textResult(locations.map(formatLocation).join("\n"));
      } catch (err) {
        return textResult(`perlnavigator definition failed: ${(err as Error).message}`);
      }
    },
  });

  pi.registerTool({
    name: "perl_hover",
    label: "Perl hover",
    description: "Hover information for the symbol at a 0-based line and character in a Perl file.",
    parameters: positionParams,
    async execute(_id, params, _signal, _onUpdate, ctx) {
      try {
        const uri = await getClient(ctx.cwd).ensureOpen(params.path);
        const result = await getClient(ctx.cwd).request<{ contents?: unknown } | null>("textDocument/hover", {
          textDocument: { uri },
          position: { line: params.line, character: params.character },
        });
        const contents = result?.contents;
        if (!contents) return textResult(`No hover information at ${params.path}:${params.line + 1}:${params.character + 1}.`);
        const text = typeof contents === "string" ? contents : JSON.stringify(contents, null, 2);
        return textResult(text);
      } catch (err) {
        return textResult(`perlnavigator hover failed: ${(err as Error).message}`);
      }
    },
  });

  pi.registerTool({
    name: "perl_completion",
    label: "Perl completion",
    description: "Completions offered by Perlnavigator at a 0-based line and character in a Perl file.",
    parameters: positionParams,
    async execute(_id, params, _signal, _onUpdate, ctx) {
      try {
        const uri = await getClient(ctx.cwd).ensureOpen(params.path);
        const result = await getClient(ctx.cwd).request<
          Array<{ label: string }> | { items?: Array<{ label: string }> } | null
        >("textDocument/completion", {
          textDocument: { uri },
          position: { line: params.line, character: params.character },
        });
        const items = Array.isArray(result) ? result : (result?.items ?? []);
        if (!items.length) return textResult(`No completions at ${params.path}:${params.line + 1}:${params.character + 1}.`);
        return textResult(items.map((item) => item.label).join("\n"));
      } catch (err) {
        return textResult(`perlnavigator completion failed: ${(err as Error).message}`);
      }
    },
  });

  pi.registerTool({
    name: "perl_symbols",
    label: "Perl document symbols",
    description: "The packages, subs and other symbols declared in a Perl file, with their positions.",
    parameters: fileParam,
    async execute(_id, params, _signal, _onUpdate, ctx) {
      try {
        const uri = await getClient(ctx.cwd).ensureOpen(params.path);
        const result = await getClient(ctx.cwd).request<Array<{
          name: string;
          kind?: number;
          range?: Range;
          location?: Location;
          children?: unknown[];
        }> | null>("textDocument/documentSymbol", { textDocument: { uri } });
        if (!result?.length) return textResult(`No symbols in ${params.path}.`);
        const lines: string[] = [];
        const walk = (symbols: Array<{ name: string; kind?: number; range?: Range; location?: Location; children?: Array<{ name: string; kind?: number; range?: Range; location?: Location; children?: unknown[] }> }>, indent: string) => {
          for (const sym of symbols) {
            const range = sym.range ?? sym.location?.range;
            lines.push(`${indent}${sym.name}${range ? ` ${range.start.line + 1}:${range.start.character + 1}` : ""}`);
            if (sym.children?.length) walk(sym.children as never, indent + "  ");
          }
        };
        walk(result, "");
        return textResult(lines.join("\n"));
      } catch (err) {
        return textResult(`perlnavigator symbols failed: ${(err as Error).message}`);
      }
    },
  });

  pi.registerTool({
    name: "perl_workspace_symbol",
    label: "Perl workspace symbol",
    description: "Search all Perl modules Perlnavigator can see for a symbol by name, and return where each one is defined.",
    parameters: Type.Object({ query: Type.String({ description: "The symbol name to search for." }) }),
    async execute(_id, params, _signal, _onUpdate, ctx) {
      try {
        await getClient(ctx.cwd).ensureInitialized();
        const result = await getClient(ctx.cwd).request<Location[] | null>("workspace/symbol", { query: params.query });
        if (!result?.length) return textResult(`No symbol named ${params.query}.`);
        return textResult(result.map(formatLocation).join("\n"));
      } catch (err) {
        return textResult(`perlnavigator workspace symbol failed: ${(err as Error).message}`);
      }
    },
  });

  pi.registerTool({
    name: "perl_format",
    label: "Perl format",
    description:
      "Return the Perlnavigator/perltidy formatting of a Perl file. This does not edit the file: use the returned text with the edit tool if you want it applied, so the edit gates still run.",
    parameters: fileParam,
    async execute(_id, params, _signal, _onUpdate, ctx) {
      try {
        const uri = await getClient(ctx.cwd).ensureOpen(params.path);
        const edits = await getClient(ctx.cwd).request<Array<{ range: Range; newText: string }> | null>(
          "textDocument/formatting",
          { textDocument: { uri }, options: { tabSize: 4, insertSpaces: true } },
        );
        if (!edits?.length) return textResult(`${params.path} needs no formatting.`);
        return textResult(applyEdits(readFileSync(path.resolve(params.path), "utf8"), edits));
      } catch (err) {
        return textResult(`perlnavigator formatting failed: ${(err as Error).message}`);
      }
    },
  });
}
