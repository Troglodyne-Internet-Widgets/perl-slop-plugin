/**
 * perl-slop-gates — Pi port of hooks/skill-gates.pl.
 *
 * Refuses (blocks) tool calls until the skills they need are loaded, and
 * injects prompt reminders, exactly as the Claude Code hook did. Pi loads
 * skills by the model reading skills/<name>/SKILL.md (or via /skill:<name>),
 * so "loaded" here means: a successful read of that SKILL.md, or a /skill:
 * input, since the last compaction.
 *
 * Status: skeleton with the gates wired and working, except the shell
 * lexer. The Perl original's bulk is a quote/heredoc/expansion-aware shell
 * parser (shell_commands()); the detectors below are a deliberately simple
 * approximation (single-quote stripping, no heredoc body parsing). Port
 * shell_commands() faithfully and keep hooks/skill-gates.pl + t/skill-gates.t
 * as the test oracle. Fail-open throughout: any error allows the action,
 * mirroring the Perl hook. PERL_SLOP_GATES=0 disables the extension.
 *
 * Skill names in .perl-slop.json may carry a plugin prefix
 * (e.g. "perl-slop:reading-perl", "simple-english:simple-english"); Pi
 * skills are bare names, so prefixes are stripped for lookup.
 */
import { execFile, execFileSync } from "node:child_process";
import { existsSync, readFileSync } from "node:fs";
import { homedir } from "node:os";
import path from "node:path";
import { isToolCallEventType, type ExtensionAPI } from "@earendil-works/pi-coding-agent";

// ------------------------------------------------------------------ config

const BASE = {
  edit: ["reading-perl"],
  commit: ["data-perl", "testing-perl", "reviewing-perl"],
  prose: ["information-security", "situational-awareness"],
  signal: ["killing-processes"],
  copy: ["copying-files"],
  pr: ["pull-requests"],
  debug: ["debugging-perl"],
} as const;

const PERL_EXT = /\.(?:pm|pl|t|psgi)$/;
const PROSE_CHECK_SECONDS = 5;
const READS_BEFORE_NUDGE = 10;

const bare = (name: string) => name.split(":").pop() ?? name;
const list = (names: string[]) =>
  names.length === 1 ? names[0] : names.length === 2 ? `${names[0]} and ${names[1]}` : `${names.slice(0, -1).join(", ")} and ${names[names.length - 1]}`;

// ------------------------------------------------------------------ state

/** skill name (bare) -> epoch ms of last load, since last compaction */
const loadedAt = new Map<string, number>();
let readsThisTurn = 0;
let nudgeFiredForPrompt: string | undefined;

const recordLoad = (name: string) => loadedAt.set(bare(name), Date.now());
const isLoaded = (name: string) => loadedAt.has(bare(name));

function deny(reason: string) {
  return { block: true, reason };
}

function loadGate(skills: readonly string[], action: string, retry: string) {
  const missing = [...new Set(skills.map(bare))].filter((s) => !isLoaded(s));
  if (!missing.length) return;
  return deny(
    `Load ${list(missing)} with the Skill tool (read its SKILL.md, or use /skill:<name>) before ${action}, then ${retry}. ` +
      `A skill counts once it is loaded after the last compaction.`,
  );
}

// ------------------------------------------------------------- filesystem

const abs = (cwd: string, p: string) => (path.isAbsolute(p) ? p : path.resolve(cwd, p));

function checkoutRoot(from: string): string | undefined {
  let dir = path.resolve(from);
  while (true) {
    if (existsSync(path.join(dir, ".git"))) return dir;
    const up = path.dirname(dir);
    if (up === dir) return undefined;
    dir = up;
  }
}

function isPerlFile(file: string, content?: string): boolean {
  if (PERL_EXT.test(file)) return true;
  const first = content?.split("\n")[0];
  if (first !== undefined) return /^#!.*\bperl\b/.test(first);
  try {
    return /^#!.*\bperl\b/.test(readFileSync(file, "utf8").split("\n")[0] ?? "");
  } catch {
    return false;
  }
}

function looksLikePerlProject(root: string): boolean {
  return ["dist.ini", "Makefile.PL", "Build.PL", "cpanfile", "META.json"].some((n) =>
    existsSync(path.join(root, n)),
  ) || existsSync(path.join(root, "lib"));
}

function globRx(glob: string): RegExp {
  const rx = glob
    .split(/(\*\*|[*?])/)
    .map((p) => (p === "**" ? ".*" : p === "*" ? "[^/]*" : p === "?" ? "[^/]" : p.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")))
    .join("");
  return new RegExp(`^${rx}$`);
}

function loadConfig(root: string): Record<string, unknown> {
  try {
    const parsed = JSON.parse(readFileSync(path.join(root, ".perl-slop.json"), "utf8"));
    return parsed && typeof parsed === "object" && !Array.isArray(parsed) ? parsed : {};
  } catch {
    return {};
  }
}

function configured(root: string | undefined, gate: string, relPath: string): string[] {
  if (!root) return [];
  const globs = (loadConfig(root) as Record<string, unknown>)[gate];
  if (!globs || typeof globs !== "object") return [];
  const out: string[] = [];
  for (const [glob, names] of Object.entries(globs as Record<string, unknown>)) {
    if (globRx(glob).test(relPath)) out.push(...(Array.isArray(names) ? names.map(String) : [String(names)]));
  }
  return out;
}

function git(root: string, args: string[]): string | undefined {
  try {
    return execFileSync("git", ["-C", root, ...args], { encoding: "utf8", timeout: 5000 }).trim();
  } catch {
    return undefined;
  }
}

const headTime = (root: string) => {
  const out = git(root, ["log", "-1", "--format=%ct", "HEAD"]);
  const n = out ? Number(out) : NaN;
  return Number.isFinite(n) ? n * 1000 : undefined;
};

function changedFiles(root: string): string[] {
  const out = git(root, ["status", "--porcelain", "--untracked-files=all"]);
  if (!out) return [];
  return out
    .split("\n")
    .map((l) => (l.replace(/\s+$/, "").match(/^..\s(?:.*\s->\s)?(.+)$/)?.[1] ?? "").replace(/^"(.*)"$/, "$1"))
    .filter(Boolean);
}

// ------------------------------------------------------------- prose check

function proseCheck(root: string, prose: string): Promise<string | undefined> {
  const named = loadConfig(root).prose_check;
  if (typeof named !== "string") return Promise.resolve(undefined);
  const check = path.resolve(root, named);
  const about = `The prose check of ${root}, ${named},`;
  if (!existsSync(check)) {
    return Promise.resolve(`${about} is not an executable file. Ask the user to fix it or take it out of .perl-slop.json. Do not post or commit another way.`);
  }
  return new Promise((resolve) => {
    const child = execFile(check, [], { cwd: root, timeout: PROSE_CHECK_SECONDS * 1000, maxBuffer: 1 << 20 }, (err, stdout, stderr) => {
      const said = `${stdout ?? ""}${stderr ?? ""}`.trim();
      if (!err) return resolve(undefined);
      resolve(`${about} refused this:\n${said || `it exited ${(err as { code?: number }).code ?? "nonzero"}`}\nTake out what it names, then try again.`);
    });
    child.stdin?.end(prose);
  });
}

// ---------------------------------------------------------- shell helpers
// Approximation of the Perl shell_commands() lexer. TODO: port the real
// lexer; until then single-quoted spans are blanked and heredoc bodies
// are not specially handled (quoted heredocs are the common safe case).

function stripSingleQuotes(cmd: string): string {
  return cmd.replace(/'([^'\\]|\\.)*'/g, (m) => " ".repeat(m.length));
}

// Split a command line into command segments at ;, &, | and newlines, then
// strip leading wrappers (sudo, env, xargs, setsid, command). A gate fires
// if any segment's command head matches. TODO: this is a crude stand-in for
// the Perl shell_commands() lexer (quotes, heredocs, $() nesting).
function segments(cmd: string): string[] {
  return stripSingleQuotes(cmd)
    .split(/[;&|\n]+/)
    .map((s) => s.trim().replace(/^((?:sudo|env|setsid|command)\s+(?:-\S+\s+)*|xargs\s+(?:-\S+\s+)*)+/, ""))
    .filter(Boolean);
}
const anySegment = (cmd: string, rx: RegExp) => segments(cmd).some((s) => rx.test(s));

const isCommit = (c: string) => anySegment(c, /^git\s+(?:-\S+\s+\S+\s+)*commit(?![\w-])/);
const isSignal = (c: string) => anySegment(c, /^(?:kill|pkill|killall|pgrep)(?![\w-])/);
const isCopy = (c: string) =>
  anySegment(c, /^(?:rsync|dd)(?![\w-])/) ||
  anySegment(c, /^cp\s+[^\n]*?-[A-Za-z]*[rRa]/) ||
  anySegment(c, /^scp\s+[^\n]*?-[A-Za-z0-9]*r/) ||
  anySegment(c, /^tar\s+(?:[A-Za-z]*x[A-Za-z]*\s|[^\n]*?-[A-Za-z]*x)/);
const isDebugger = (c: string) =>
  anySegment(c, /^perl[\d.]*\s+(?:-\S+\s+)*?-[wWXcnpastTUl]*d[eE]?(?=\s|$)/) || /\bPERLDB_OPTS=/.test(c);
const prCreateArgs = (cmd: string): string[] | undefined => {
  const seg = segments(cmd).find((s) => /^gh\s+pr\s+create(?![\w-])/.test(s));
  return seg ? seg.replace(/^gh\s+pr\s+create(?![\w-])/, "").trim().split(/\s+/).filter(Boolean) : undefined;
};
const isPublish = (c: string) =>
  anySegment(c, /^gh\s+(?:issue|pr)\s+(?:create|comment|edit|review|close|reopen|merge)/) ||
  anySegment(c, /^gh\s+(?:release|gist)\s+(?:create|edit)/) ||
  anySegment(c, /^glab\s+(?:issue|mr)\s+(?:create|note|update|close|reopen|merge)/) ||
  anySegment(c, /^gh\s+api\b[^\n]*?\s(?:-[fF]|--(?:raw-)?field|--input|-X\s+(?:POST|PATCH|PUT)|--method[=\s]+(?:POST|PATCH|PUT))/);

const PUBLISH_TOOL_RX = /^mcp__\S*(?:create|add|update|edit|post|submit|reply|merge)\S*(?:issue|pull|merge_request|comment|review|discussion|release|note)|^mcp__\S*(?:issue|pull|merge_request|comment|review|discussion|release|note)\S*(?:create|add|update|edit|post|submit|reply|merge)/i;

function writtenPerlFiles(cmd: string, cwd: string): string[] {
  const bare = stripSingleQuotes(cmd);
  const files = new Set<string>();
  for (const m of bare.matchAll(/(?:^|[\s;&|])(?:\d+)?>>?\s*([^\s;&|]+)/g)) files.add(m[1]);
  for (const m of bare.matchAll(/(?:^|[\s;&|])(?:tee|cp|mv|install|patch)\s+([^\n;&|]+)/g)) {
    for (const w of m[1].split(/\s+/)) if (PERL_EXT.test(w)) files.add(w);
  }
  if (/(?:^|[\s;&|])sed\s+(?:-\w*\s+)*-\w*i|perl[\d.]*\s+(?:-\w+\s+)*-(?![IMmdDexXCV])\w*i/.test(bare)) {
    for (const m of bare.matchAll(/\b([^\s;&|]+\.(?:pm|pl|t|psgi))\b/g)) files.add(m[1]);
  }
  return [...files].filter((f) => PERL_EXT.test(f)).map((f) => abs(cwd, f));
}

// Expansion gate: parameters, command/arithmetic substitution, backquotes,
// and leading loops. Single-quoted text is literal (blanked above).
// TODO: heredoc-quoted bodies, inner bash -c/eval scripts, ssh remotes.
function expansionGate(cmd: string): { block: true; reason: string } | undefined {
  const bare = stripSingleQuotes(cmd);
  const found = new Set<string>();
  if (/\$\{/.test(bare)) found.add("${...}");
  if (/\$\(\(/.test(bare)) found.add("$((...))");
  else if (/\$\(/.test(bare)) found.add("$(...)");
  if (/`/.test(bare)) found.add("`...`");
  if (/\$[A-Za-z0-9_?#@*!$-]/.test(bare)) found.add("a shell parameter");
  const loop = bare.match(/(?:^|[;&|\n]\s*)(for|while|until|select)(?=\s|$)/);
  if (loop) found.add(`a ${loop[1]} loop`);
  if (!found.size) return undefined;
  return deny(
    `This command has ${list([...found])}. Do not put shell variables, command substitutions or loops in a bash call: ` +
      `an empty or unset value changes what runs (rm -rf "$dir/" becomes rm -rf /). Write each path and value out literally, ` +
      `unroll a loop into one command per item, or write a short script to a scratch directory and run that file. ` +
      `A $ in single quotes, as in awk '{print $2}', is literal and allowed.`,
  );
}

// ------------------------------------------------------------------ gates

function editGate(cwd: string, files: { path: string; content?: string }[]) {
  const needed = new Set<string>(BASE.prose);
  const perlFiles: string[] = [];
  for (const f of files) {
    const root = checkoutRoot(f.path);
    if (isPerlFile(f.path, f.content)) {
      needed.add("reading-perl");
      perlFiles.push(f.path);
    }
    for (const s of configured(root, "before_edit", root ? path.relative(root, f.path) : f.path)) needed.add(bare(s));
  }
  const missing = [...needed].filter((s) => !isLoaded(s));
  if (!missing.length) return;
  return deny(
    `Load ${list(missing)} (read its SKILL.md, or use /skill:<name>) before an edit to ${list(perlFiles.length ? perlFiles : files.map((f) => f.path))}, then make the edit again. ` +
      `A skill counts once it is loaded after the last compaction.`,
  );
}

function commitGate(cwd: string) {
  const root = checkoutRoot(cwd);
  if (!root) return;
  const changed = changedFiles(root);
  const needed = new Set<string>(BASE.prose);
  if (changed.some((p) => isPerlFile(path.join(root, p)))) for (const s of BASE.commit) needed.add(s);
  for (const p of changed) for (const s of configured(root, "before_commit", p)) needed.add(bare(s));
  const since = headTime(root) ?? -1;
  const missing = [...needed].filter((s) => (loadedAt.get(s) ?? -2) <= since);
  if (!missing.length) return;
  return deny(
    `Before this commit, load ${list(missing)} and apply each to the changes, then commit again. ` +
      `Each must be loaded after the last commit in this repository, and after the last compaction.`,
  );
}

function assigneeGate() {
  const wanted = process.env.PERL_SLOP_ASSIGNEE ?? "";
  return deny(
    wanted
      ? `Pass --assignee ${wanted} to gh pr create, then run it again. PERL_SLOP_ASSIGNEE names the account that reviews these pull requests.`
      : "Pass --assignee @me to gh pr create, then run it again. @me is the account that gh runs as, so the pull request reaches the inbox of the user.",
  );
}

function isUnassignedPr(args: string[]): boolean {
  const wanted = process.env.PERL_SLOP_ASSIGNEE ?? "";
  const assignees: string[] = [];
  for (let i = 0; i < args.length; i++) {
    const a = args[i];
    if (a === "--assignee" && args[i + 1]) assignees.push(...args[++i].split(","));
    else if (a.startsWith("--assignee=")) assignees.push(...a.slice("--assignee=".length).split(","));
    else if (a === "-a" && args[i + 1]) assignees.push(...args[++i].split(","));
  }
  return wanted ? !assignees.some((a) => a.toLowerCase() === wanted.toLowerCase()) : assignees.length === 0;
}

// Prompt reminders (Claude's UserPromptSubmit). Injected via
// before_agent_start as a custom message instead of additionalContext.
const SLOW_RX = /\b(?:slow(?:er|ly|ness)?|profil\w*|time[ds]?[ -]?out|timing[ ]out|performance|takes?(?: too)?long|faster)\b/i;
const STUCK_RX =
  /\bdebugger\b|\bperl\s+-d\b|\$DB::single\b|\bstumped\b|\bshould(?:n't|\s+not)?\s+have\s+(?:refused|died|failed|stopped|caught|rejected)\b|\bbug\s+is\s+real\b|\bit\s+did\s+(?:indeed|in\s+fact|actually)\b/i;
const UPSTREAM_RX = /\bupstream\b|\b(?:PR|pull\s+request)s?\s+(?:to|on|for)\s+(?!(?:master|main)\b)\S/i;

// ------------------------------------------------------------ load tracking

const SKILL_READ_RX = /(?:^|[\\/])skills[\\/]+([^\\/]+)[\\/]+SKILL\.md$/;

function reconstructFromSession(ctx: { sessionManager: { buildContextEntries(): unknown[] } }) {
  loadedAt.clear();
  for (const entry of ctx.sessionManager.buildContextEntries()) {
    const text = JSON.stringify(entry);
    for (const m of text.matchAll(/skills[\\/]+([^"\\/]+)[\\/]+SKILL\.md/g)) recordLoad(m[1]);
    for (const m of text.matchAll(/\/skill:([A-Za-z0-9-]+)/g)) recordLoad(m[1]);
  }
}

function currentPromptKey(ctx: { sessionManager: { buildContextEntries(): Array<{ id?: string; message?: { role?: string } }> } }): string {
  const entries = ctx.sessionManager.buildContextEntries();
  for (let i = entries.length - 1; i >= 0; i--) {
    if (entries[i].message?.role === "user") return entries[i].id ?? "unknown";
  }
  return "unknown";
}

// ------------------------------------------------------------------ entry

export default function (pi: ExtensionAPI) {
  if (process.env.PERL_SLOP_GATES === "0") return;

  pi.on("session_start", (_event, ctx) => reconstructFromSession(ctx));

  pi.on("session_compact", () => loadedAt.clear());

  pi.on("input", (event) => {
    const m = event.text.match(/^\/skill:([A-Za-z0-9-]+)/);
    if (m) recordLoad(m[1]);
  });

  pi.on("before_agent_start", (event, ctx) => {
    if (event.messageType !== "user") return;
    const reminders: string[] = [];
    const proseMissing = BASE.prose.filter((s) => !isLoaded(s));
    if (proseMissing.length) {
      reminders.push(
        `Load ${list(proseMissing)} (read its SKILL.md, or use /skill:<name>) before you reply, and before you write any code, comment, commit message, issue or pull request.`,
      );
    }
    const root = checkoutRoot(ctx.cwd);
    const perlProject = root !== undefined && looksLikePerlProject(root);
    if (UPSTREAM_RX.test(event.prompt) && !isLoaded("pull-requests")) {
      reminders.push("This can be about a pull request to another project. If it is, load pull-requests before you search, change or write anything for it.");
    }
    if (perlProject && SLOW_RX.test(event.prompt) && !isLoaded("profiling-perl")) {
      reminders.push("This is about speed. Load profiling-perl before concluding anything, and measure before and after a change.");
    }
    if (perlProject && STUCK_RX.test(event.prompt) && !isLoaded("debugging-perl")) {
      reminders.push("This can be about a program that did what its code seems not to allow. If it is, load debugging-perl, and run the program to that branch under perl -d rather than read on.");
    }
    if (!reminders.length) return;
    return { message: { customType: "perl-slop", content: reminders.join("  "), display: false } };
  });

  pi.on("tool_call", async (event, ctx) => {
    if (isToolCallEventType("edit", event)) {
      if (event.input.edits.some((e) => /\$DB::single\b/.test(e.newText))) {
        const blocked = loadGate(["debugging-perl"], "a run of the perl debugger, or a breakpoint in the code", "try it again");
        if (blocked) return blocked;
      }
      return editGate(ctx.cwd, [{ path: abs(ctx.cwd, event.input.path) }]);
    }

    if (isToolCallEventType("write", event)) {
      if (/\$DB::single\b/.test(event.input.content)) {
        const blocked = loadGate(["debugging-perl"], "a run of the perl debugger, or a breakpoint in the code", "try it again");
        if (blocked) return blocked;
      }
      return editGate(ctx.cwd, [{ path: abs(ctx.cwd, event.input.path), content: event.input.content }]);
    }

    if (isToolCallEventType("bash", event)) {
      const command = event.input.command;
      if (isCommit(command)) {
        const blocked = commitGate(ctx.cwd);
        if (blocked) return blocked;
        const reason = await proseCheck(checkoutRoot(ctx.cwd) ?? ctx.cwd, command);
        if (reason) return deny(reason);
      }
      if (isSignal(command)) return loadGate(["killing-processes"], "a command that signals a process or picks processes by pattern", "run it again");
      if (isCopy(command)) return loadGate(["copying-files"], "measure the copy and the free space, and run it again", "run it again");
      if (isDebugger(command)) return loadGate(["debugging-perl"], "a run of the perl debugger", "try it again");
      const prArgs = prCreateArgs(command);
      if (prArgs) {
        const blocked = loadGate(["pull-requests"], "a pull request", "run it again");
        if (blocked) return blocked;
        if (isUnassignedPr(prArgs)) return assigneeGate();
      }
      if (isPublish(command)) {
        const blocked = loadGate([...BASE.prose], "a post to an issue, a pull request, a review, a release or a gist", "post again");
        if (blocked) return blocked;
        const reason = await proseCheck(checkoutRoot(ctx.cwd) ?? ctx.cwd, command);
        if (reason) return deny(reason);
      }
      const perlFiles = writtenPerlFiles(command, ctx.cwd);
      if (perlFiles.length) return editGate(ctx.cwd, perlFiles.map((p) => ({ path: p })));
      return expansionGate(command);
    }

    // MCP publish tools (mcp__<server>__<verb>…<noun>).
    if (/^mcp__/.test(event.toolName) && PUBLISH_TOOL_RX.test(event.toolName)) {
      return loadGate([...BASE.prose], "a post to an issue, a pull request, a review, a release or a gist", "post again");
    }
    return;
  });

  pi.on("tool_result", (event, ctx) => {
    if (event.isError) return;
    const input = event.input as Record<string, unknown>;

    if (event.toolName === "read" && typeof input.path === "string") {
      const m = input.path.match(SKILL_READ_RX);
      if (m) recordLoad(m[1]);
    }

    // Read-nudge bookkeeping: reset on edits, count reads.
    if (event.toolName === "edit" || event.toolName === "write") {
      readsThisTurn = 0;
      return;
    }
    const isRead =
      ["read", "grep", "find", "ls"].includes(event.toolName) ||
      (event.toolName === "bash" &&
        /^\s*(?:cd\s+\S+\s*&&\s*)?(?:grep|rg|ag|cat|head|tail|ls|find|perldoc|sed\s+-n|git\s+(?:-C\s+\S+\s+)?(?:grep|log|show|blame|diff|status))\b/.test(
          String(input.command ?? ""),
        ));
    if (!isRead || readsThisTurn >= READS_BEFORE_NUDGE || isLoaded("debugging-perl")) return;
    readsThisTurn++;
    if (readsThisTurn < READS_BEFORE_NUDGE) return;
    const key = currentPromptKey(ctx);
    if (nudgeFiredForPrompt === key) return;
    nudgeFiredForPrompt = key;
    const text = event.content.find((c) => c.type === "text");
    if (text) {
      text.text +=
        `\n[perl-slop] This turn read the code ${readsThisTurn} times with no edit. If the program did something that the code seems not to allow, stop reading and load debugging-perl, then run the program to that branch under perl -d.`;
      return { content: event.content };
    }
    return;
  });

  pi.registerCommand("perl-slop-status", {
    description: "Show which perl-slop skills are loaded in this session",
    handler: async (_args, ctx) => {
      const names = [...loadedAt.keys()].sort();
      ctx.ui.notify(names.length ? `perl-slop skills loaded: ${names.join(", ")}` : "No perl-slop skills loaded yet.", "info");
    },
  });
}
