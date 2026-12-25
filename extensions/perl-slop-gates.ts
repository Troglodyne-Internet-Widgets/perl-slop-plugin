/**
 * perl-slop-gates — Pi port of hooks/skill-gates.pl.
 *
 * Refuses (blocks) tool calls until the skills they need are loaded, and
 * injects prompt reminders, exactly as the Claude Code hook did. Pi loads
 * skills by the model reading skills/<name>/SKILL.md (or via /skill:<name>),
 * so "loaded" here means: a successful read of that SKILL.md, or a /skill:
 * input, since the last compaction.
 *
 * The shell parsing is a port of shell_commands() in ./shell, verified
 * against the Perl original on a differential corpus; hooks/skill-gates.pl
 * and t/skill-gates.t remain the test oracle for gate behaviour.
 * Fail-open throughout: any error allows the action, mirroring the Perl
 * hook. PERL_SLOP_GATES=0 disables the extension.
 *
 * Skill names in .perl-slop.json may carry a plugin prefix
 * (e.g. "perl-slop:reading-perl", "simple-english:simple-english"); Pi
 * skills are bare names, so prefixes are stripped for lookup.
 */
import { execFile, execFileSync } from "node:child_process";
import { accessSync, existsSync, readFileSync, statSync, X_OK } from "node:fs";
import { homedir } from "node:os";
import path from "node:path";
import { isToolCallEventType, type ExtensionAPI } from "@earendil-works/pi-coding-agent";
import { bareCommand, bareText, shellCommands, wordsAfter, type Word } from "./shell";

// ------------------------------------------------------------------ config

const BASE = {
  edit: ["reading-perl"],
  commit: ["data-perl", "testing-perl", "reviewing-perl"],
  prose: ["information-security", "situational-awareness"],
  signal: ["killing-processes"],
  copy: ["copying-files"],
  history: ["keeping-history-linear"],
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

function proseCheck(dir: string, prose: string): Promise<string | undefined> {
  const root = checkoutRoot(dir);
  if (!root) return Promise.resolve(undefined);
  const named = loadConfig(root).prose_check;
  if (typeof named !== "string") return Promise.resolve(undefined);
  const check = path.resolve(root, named);
  const about = `The prose check of ${root}, ${named},`;
  if (!existsSync(check) || !isFileExecutable(check)) {
    return Promise.resolve(`${about} is not an executable file. Ask the user to fix it or take it out of .perl-slop.json. Do not post or commit another way.`);
  }
  return new Promise((resolve) => {
    const child = execFile(check, [], { cwd: root, timeout: PROSE_CHECK_SECONDS * 1000, maxBuffer: 1 << 20 }, (err, stdout, stderr) => {
      const said = `${stdout ?? ""}${stderr ?? ""}`.trim();
      if (!err) return resolve(undefined);
      const timedOut = (err as { killed?: boolean }).killed === true;
      const reason = timedOut
        ? `it gave no answer in ${PROSE_CHECK_SECONDS} seconds`
        : said || `it exited ${(err as { code?: number }).code ?? "nonzero"} with no reason`;
      resolve(`${about} refused this:\n${reason}\nTake out what it names, then try again. If the check is wrong, ask the user. Do not post or commit another way.`);
    });
    child.stdin?.end(prose);
  });
}

function isFileExecutable(file: string): boolean {
  try {
    return statSync(file).isFile() && (() => { try { accessSync(file, X_OK); return true; } catch { return false; } })();
  } catch {
    return false;
  }
}

const PROSE_FILE_FLAGS = new Set(["--body-file", "--file", "--input", "-F"]);

/** The prose a command posts: heredocs, here strings, and the words after
 *  the prose flags of gh, glab and git (echo and printf pass their words
 *  through, so all of theirs). File-valued flags read the file instead. */
function commandProse(command: string, dir: string): string {
  const prose: string[] = [];
  for (const simple of shellCommands(command)) {
    prose.push(...simple.input);
    const m = bareText(simple.words).match(/^(?:\S*\/)?(gh|glab|git|echo|printf)(?!\S)/);
    if (!m) continue;
    const program = m[1];
    const reads = program !== "echo" && program !== "printf";
    const words = [...simple.words];
    while (words.length) {
      const word = words.shift()!;
      if (program === "git" && word.text === "-C") { words.shift(); continue; }
      let file: string | undefined;
      if (reads && PROSE_FILE_FLAGS.has(word.text)) {
        const value = words.shift();
        if (value === undefined) continue;
        const fromFile = value.text.match(/^[^=\s]+=@(.+)$/s);
        if (fromFile) file = fromFile[1];
        else if (value.text.includes("=")) prose.push(value.text);
        else file = value.text;
      } else if (reads && /^--(?:body-file|file|input)=(.+)$/s.test(word.text)) {
        file = word.text.match(/^--(?:body-file|file|input)=(.+)$/s)![1];
      } else {
        prose.push(word.text);
      }
      if (file === undefined || file === "-") continue;
      try {
        prose.push(readFileSync(path.resolve(dir, file), "utf8"));
      } catch { /* a file that cannot be read is left out */ }
    }
  }
  return prose.join("\n");
}

/** Every string in a tool input, in key order (for MCP prose checks). */
function stringsIn(data: unknown): string[] {
  const out: string[] = [];
  const todo: unknown[] = [data];
  while (todo.length) {
    const item = todo.shift();
    if (item && typeof item === "object" && !Array.isArray(item)) {
      for (const key of Object.keys(item as Record<string, unknown>).sort()) todo.unshift((item as Record<string, unknown>)[key]);
    } else if (Array.isArray(item)) {
      todo.unshift(...item);
    } else if (typeof item === "string") {
      out.push(item);
    }
  }
  return out;
}

// --------------------------------------------------- lexer-based detectors
// Ported from hooks/skill-gates.pl, on top of ./shell (shell_commands()).
// Patterns are written as the Perl ones are, with `use re '/aasx'`: no /m,
// so ^ is the start of the string only; Perl's \z is JS $ (and Perl's $
// also matches before a trailing newline, JS $ does not).

const COMMAND_START_RX = /(?:^|[;&|(\n]|\bthen\b|\bdo\b)\s*/;
const ASSIGNMENT_RX = /\w+=\S*/;
const RUNNER_RX = /(?:sudo|env|xargs|nohup|nice|time|exec|command|timeout\s+\S+)/;
const KEYWORD_RX = /(?:then|do|else|[\{!])/;
const WRAPPER_RX = new RegExp(`(?:${RUNNER_RX.source}|${KEYWORD_RX.source})(?:\\s+(?:-\\S+|${ASSIGNMENT_RX.source}))*\\s+`);
const FIND_EXEC_RX = /\s-(?:exec|execdir|ok|okdir)\s+/;
const PROGRAM_RX = new RegExp(`(?:^(?:${ASSIGNMENT_RX.source}\\s+)*(?:${WRAPPER_RX.source})*|${FIND_EXEC_RX.source})(?:\\S*/)?`);

const SED_IN_PLACE_RX = /(?:^|\s|\/)sed\s+(?:-\w*\s+)*-\w*i/;
const PERL_IN_PLACE_RX = /(?:^|\s|\/)perl[\d.]*\s+(?:-\w+\s+)*-(?![IMmdDexXCV])\w*i/;
const WRITING_PROGRAM_RX = new RegExp(`${PROGRAM_RX.source}(?:python[\d.]*|tee|cp|mv|install|patch)(?![\w.-])`);
const WRITES_RX = new RegExp(`${SED_IN_PLACE_RX.source}|${PERL_IN_PLACE_RX.source}|${WRITING_PROGRAM_RX.source}`);

const GH_VERB_RX = /(?:create|comment|edit|review|close|reopen|merge)/;
const GLAB_VERB_RX = /(?:create|note|update|close|reopen|merge)/;
const WRITE_METHOD_RX = /(?:POST|PATCH|PUT)/;
const API_SEND_FLAG_RX = new RegExp(`(?:-[fF]|--(?:raw-)?field|--input|-X\\s*${WRITE_METHOD_RX.source}|--method[=\s]+${WRITE_METHOD_RX.source})`);
const GH_POST_RX = new RegExp(`(?:gh\\s+(?:issue|pr)\\s+${GH_VERB_RX.source}|gh\\s+(?:release|gist)\\s+(?:create|edit)|glab\\s+(?:issue|mr)\\s+${GLAB_VERB_RX.source})(?![\w-])`);
const GH_API_SEND_RX = new RegExp(`gh\\s+api\\b[^;&|\n]*?\\s(?:${API_SEND_FLAG_RX.source})(?![\w-])`);
const PUBLISH_RX = new RegExp(`${COMMAND_START_RX.source}${GH_POST_RX.source}|${COMMAND_START_RX.source}${GH_API_SEND_RX.source}`);

const SUDO_RX = /sudo\s+(?:-\S+\s+)*/;
const XARGS_RX = /xargs\s+(?:-\S+\s+)*/;
const SIGNAL_RX = new RegExp(`${COMMAND_START_RX.source}(?:${SUDO_RX.source})?(?:${XARGS_RX.source})?(?:kill|pkill|killall|pgrep)(?![\w-])`);

const WORDS_BEFORE_FLAG_RX = /(?:[^;&|\n]*?\s)?/;
const CP_TREE_FLAG_RX = /-(?:[A-Za-z]*[rRa])|--(?:recursive|archive)(?![\w-])/;
const TAR_EXTRACT_FLAG_RX = /-(?:[A-Za-z]*x)|--(?:extract|get)(?![\w-])/;
const COPY_RX = new RegExp(
  `${COMMAND_START_RX.source}(?:${SUDO_RX.source})?(?:${XARGS_RX.source})?(?:(?:rsync|dd)(?![\\w-])` +
    `|cp\\s+${WORDS_BEFORE_FLAG_RX.source}(?:${CP_TREE_FLAG_RX.source})` +
    `|scp\\s+${WORDS_BEFORE_FLAG_RX.source}-[A-Za-z0-9]*r` +
    `|tar\\s+(?:[A-Za-z]*x[A-Za-z]*\\s|${WORDS_BEFORE_FLAG_RX.source}(?:${TAR_EXTRACT_FLAG_RX.source})))`,
);

const DEBUG_WRAPPER_RX = /(?:sudo|setsid|timeout\s+\S+|env)/;
const PERL_PROGRAM_RX = /(?:\S*\/)?perl[\d.]*/;
const PERL_DEBUG_RX = new RegExp(`${PERL_PROGRAM_RX.source}\\s+(?:[^\\s;&|]+\\s+)*?-[wWXcnpastTUl]*d[eE]?(?=\\s|$)`);
const DEBUGGER_RX = new RegExp(`${COMMAND_START_RX.source}(?:${ASSIGNMENT_RX.source}\\s+)*(?:${DEBUG_WRAPPER_RX.source}\\s+)*${PERL_DEBUG_RX.source}|\\bPERLDB_OPTS=`);

const LOOP_RX = /^(?:(?:then|do|else|elif|time|[\{!])\s+)*(for|while|until|select)(?=\s|$)/;
const INNER_SHELL_RX = new RegExp(`${PROGRAM_RX.source}(?:ba|da|[kz])?sh\\s+(?:-\\S+\\s+)*?-[A-Za-z]*c(?=\\s|$)`);
const EVAL_RX = new RegExp(`${PROGRAM_RX.source}eval(?=\\s|$)`);
const PR_CREATE_RX = new RegExp(`${COMMAND_START_RX.source}gh\\s+pr\\s+create(?![\\w-])`);
const ASSIGNEE_RX = /(?<!\S)(?:--assignee(?:=|\s+|$)|-a\s*)(\S*)/g;

const COMMIT_RX = new RegExp(`${COMMAND_START_RX.source}git\\s+(?:-\\S+\\s+\\S+\\s+)*commit(?![\\w-])`);
const isCommit = (command: string) => COMMIT_RX.test(bareCommand(command));
const isSignal = (command: string) => SIGNAL_RX.test(bareCommand(command));
const isCopy = (command: string) => COPY_RX.test(bareCommand(command));
const isDebugger = (command: string) => DEBUGGER_RX.test(bareCommand(command));
const isPublish = (command: string) => PUBLISH_RX.test(bareCommand(command));

// A Bash command that shapes the history of a branch: one that joins, moves
// or undoes commits, a push that replaces what the remote has, and the
// opening and merging of a pull request.  The switches of git, such as -C
// dir, can come before its command.  A force push is -f in a cluster,
// --force and its two safer forms, or a refspec that starts with +.
const GIT_PROGRAM_RX = /git(?:\s+-[Cc]\s+\S+|\s+--[\w-]+(?:=\S+)?)*\s+/;
const FORCE_PUSH_RX = new RegExp(
  `push\\s+${WORDS_BEFORE_FLAG_RX.source}(?:-[A-Za-z]*f(?![\\w-])|--force(?:-with-lease|-if-includes)?(?![\\w-])|\\+\\S)`,
);
// The group around the whole alternation matters: interpolating .source
// does not add the grouping Perl's qr{} interpolation gives for free.
const HISTORY_GIT_RX = new RegExp(`(?:(?:rebase|merge|pull|cherry-pick|revert)(?![\\w-])|${FORCE_PUSH_RX.source})`);
const HISTORY_RX = new RegExp(
  `${COMMAND_START_RX.source}(?:${SUDO_RX.source})?(?:${GIT_PROGRAM_RX.source}${HISTORY_GIT_RX.source}|gh\\s+pr\\s+(?:create|merge)(?![\\w-]))`,
);
const isHistory = (command: string) => HISTORY_RX.test(bareCommand(command));

/** The directory a command runs its git in: the one after `git -C`, or the
 *  last `cd` that starts a command, or the cwd. */
function commandDir(command: string, cwd: string): string {
  let gitDir: Word | undefined;
  let cdDir: Word | undefined;
  for (const simple of shellCommands(command)) {
    gitDir ??= wordsAfter(simple.words, /\bgit\s+-C(?!\S)/)?.[0];
    const after = wordsAfter(simple.words, new RegExp(`${COMMAND_START_RX.source}cd(?!\S)`));
    if (after && after.length) cdDir = after[0];
  }
  const named = gitDir ?? cdDir;
  if (!named) return cwd;
  let dir = named.text;
  if (named.bare.startsWith("~") && process.env.HOME) dir = dir.replace(/^~(?=\/|$)/, process.env.HOME);
  return path.isAbsolute(dir) ? dir : path.resolve(cwd, dir);
}

function innerScript(words: Word[]): string | undefined {
  const after = wordsAfter(words, INNER_SHELL_RX);
  if (after) return after[0]?.text;
  const evalAfter = wordsAfter(words, EVAL_RX);
  return evalAfter ? evalAfter.map((w) => w.text).join(" ") : undefined;
}

/** What a Bash command expands or loops over, once each, in order —
 *  including the script of bash -c, sh -c and eval. */
function commandExpansions(command: string): string[] {
  const names: string[] = [];
  const scripts = [command];
  while (scripts.length) {
    const script = scripts.shift()!;
    for (const simple of shellCommands(script)) {
      names.push(...simple.expansions);
      const loop = bareText(simple.words).match(LOOP_RX);
      if (loop) names.push(`${loop[1] === "until" ? "an" : "a"} ${loop[1]} loop`);
      const inner = innerScript(simple.words);
      if (inner !== undefined) scripts.push(inner);
    }
  }
  return [...new Set(names)];
}

function expansionGate(command: string) {
  const found = commandExpansions(command);
  if (!found.length) return;
  return deny(
    `This command has ${list(found)}.  Do not put shell variables, command substitutions or loops in a Bash call. ` +
      `A value that is empty or unset when it runs changes what the command does, as rm -rf "$dir/" becomes rm -rf / when $dir is empty. ` +
      `Write each path and value out literally. Read the output of one command, then write the value into the next. ` +
      `Unroll a loop into one command for each item, in one call or in several. ` +
      `If the command needs logic, write a short script to your scratch directory, with the values in it, and run that file. ` +
      `A $ in single quotes, as in awk '{print $2}', is literal and allowed.`,
  );
}

/** The Perl files a Bash command writes, relative to `dir`: the file of
 *  each writing redirection, and each Perl file named by a command that
 *  writes, in its words or in what it reads. */
function writtenPerlFiles(command: string, dir: string): string[] {
  const named: string[] = [];
  for (const simple of shellCommands(command)) {
    named.push(...simple.writes);
    if (!WRITES_RX.test(bareText(simple.words))) continue;
    named.push(...simple.words.map((w) => w.text), ...simple.input);
  }
  const seen = new Set<string>();
  const files: string[] = [];
  for (const text of named) {
    for (const m of text.matchAll(/(?:[\w.~/-]+\/)?[\w.-]+[.](?:pm|pl|t|psgi)\b/g)) {
      if (!seen.has(m[0])) { seen.add(m[0]); files.push(m[0]); }
    }
  }
  return files.map((f) => (path.isAbsolute(f) ? f : path.resolve(dir, f)));
}

/** The arguments of the first `gh pr create` in a command, with a NUL for
 *  each blank in a word, so a quoted word stays one word and a flag inside
 *  a title does not start one. */
function prCreateArgs(command: string): string | undefined {
  for (const simple of shellCommands(command)) {
    const args = wordsAfter(simple.words, PR_CREATE_RX);
    if (args) return args.map((w) => w.text.replace(/\s/g, "\0")).join(" ");
  }
  return undefined;
}

function isUnassignedPr(command: string): boolean {
  const args = prCreateArgs(command);
  if (args === undefined) return false;
  const assignees: string[] = [];
  for (const m of args.matchAll(ASSIGNEE_RX)) assignees.push(...m[1].split(","));
  const wanted = process.env.PERL_SLOP_ASSIGNEE ?? "";
  if (!wanted) return assignees.length === 0;
  return !assignees.some((a) => a.toLowerCase() === wanted.toLowerCase());
}

const READ_PROGRAM_RX = /(?:grep|rg|ag|cat|head|tail|ls|find|perldoc|sed\s+-n)/;
const GIT_READ_RX = /(?:git\s+(?:-C\s+\S+\s+)?(?:grep|log|show|blame|diff|status))/;
const READ_COMMAND_RX = new RegExp(`^\\s*(?:cd\\s+\\S+\\s*&&\\s*)?(?:${READ_PROGRAM_RX.source}|${GIT_READ_RX.source})(?![\\w-])`);

// An MCP tool that posts, such as mcp__github__add_issue_comment. Read-only
// tools are left out. A tool name has no newline, so \S keeps the pattern
// from crossing one (Perl's \N).
const PUBLISH_VERB_RX = /(?:create|add|update|edit|post|submit|reply|merge)/;
const PUBLISH_NOUN_RX = /(?:issue|pull|merge_request|comment|review|discussion|release|note)/;
const PUBLISH_TOOL_RX = new RegExp(`^mcp__\\S*(?:${PUBLISH_VERB_RX.source}\\S*${PUBLISH_NOUN_RX.source}|${PUBLISH_NOUN_RX.source}\\S*${PUBLISH_VERB_RX.source})`, "i");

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

function commitGate(dir: string) {
  const root = checkoutRoot(dir);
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
      const dir = commandDir(command, ctx.cwd);
      if (isCommit(command)) {
        const blocked = commitGate(dir);
        if (blocked) return blocked;
        const reason = await proseCheck(dir, commandProse(command, dir));
        if (reason) return deny(reason);
      }
      if (isSignal(command)) return loadGate(["killing-processes"], "a command that signals a process or picks processes by pattern", "run it again");
      if (isCopy(command)) return loadGate(["copying-files"], "measure the copy and the free space, and run it again", "run it again");
      if (isDebugger(command)) return loadGate(["debugging-perl"], "a run of the perl debugger", "try it again");
      if (isHistory(command)) return loadGate(BASE.history, "a command that shapes the history of a branch, or opens or merges a pull request", "run it again");
      if (prCreateArgs(command) !== undefined) {
        const blocked = loadGate(["pull-requests"], "a pull request", "run it again");
        if (blocked) return blocked;
      }
      if (isPublish(command)) {
        const blocked = loadGate([...BASE.prose], "a post to an issue, a pull request, a review, a release or a gist", "post again");
        if (blocked) return blocked;
        const reason = await proseCheck(dir, commandProse(command, dir));
        if (reason) return deny(reason);
        if (isUnassignedPr(command)) return assigneeGate();
        return;
      }
      const perlFiles = writtenPerlFiles(command, dir);
      if (perlFiles.length) return editGate(ctx.cwd, perlFiles.map((p) => ({ path: p })));
      return expansionGate(command);
    }

    // MCP publish tools (mcp__<server>__<verb>…<noun>).
    if (/^mcp__/.test(event.toolName) && PUBLISH_TOOL_RX.test(event.toolName)) {
      const blocked = loadGate([...BASE.prose], "a post to an issue, a pull request, a review, a release or a gist", "post again");
      if (blocked) return blocked;
      const reason = await proseCheck(ctx.cwd, stringsIn(event.input).join("\n"));
      if (reason) return deny(reason);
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
        READ_COMMAND_RX.test(bareCommand(String(input.command ?? ""))));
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
