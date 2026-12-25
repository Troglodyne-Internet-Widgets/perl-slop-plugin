// Drive extensions/perl-slop-gates.ts through a mock Pi API and check the
// gates block what hooks/skill-gates.pl blocks.  Run with no environment
// for the main checks, EXTRA_ONLY=1 for the lexer-specific ones and
// DISABLED_ONLY=1 for the PERL_SLOP_GATES=0 switch (the extension keeps
// loaded-skill state at module level, so the three sets run in separate
// processes).  t/pi-gates.t runs all three.
//
// State is reset between groups with session_start and an empty
// buildContextEntries, which is what the extension reconstructs from, so a
// check proves its own loads rather than the ones a previous check made.
import { mkdtempSync, mkdirSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { piPaths, repoRoot } from "./lib.mjs";

const { createJiti } = await import(piPaths().jiti);

function makeApi() {
  const handlers = {};
  const commands = {};
  const notices = [];
  const api = {
    on: (name, fn) => { handlers[name] = fn; },
    registerCommand: (name, def) => { commands[name] = def; },
    registerFlag: () => {},
    registerTool: () => {},
    registerProvider: () => {},
  };
  const state = { entries: [] };
  const ctx = {
    cwd: "/tmp",
    ui: { notify: (m, k) => { notices.push(m); console.log(`  notify[${k}]: ${m}`); } },
    sessionManager: { buildContextEntries: () => state.entries },
  };
  return { api, handlers, commands, ctx, state, notices };
}

const jiti = createJiti(import.meta.url, {
  alias: { "@earendil-works/pi-coding-agent": piPaths().piDist },
});
const ext = await jiti.import(`${repoRoot()}/extensions/perl-slop-gates.ts`);

let fails = 0;
const check = (label, got, wantBlock, wantReason) => {
  const blocked = Boolean(got?.block);
  const reasonOk = !blocked || !wantReason || (got.reason ?? "").includes(wantReason);
  const ok = blocked === wantBlock && reasonOk;
  console.log(`${ok ? "PASS" : "FAIL"} ${label} -> ${blocked ? "blocked" : "allowed"}${got?.reason ? ` :: ${got.reason.slice(0, 110)}...` : ""}`);
  if (!ok) fails++;
};

if (process.env.DISABLED_ONLY) {
  process.env.PERL_SLOP_GATES = "0";
  const fresh = makeApi();
  ext.default(fresh.api);
  const ok = Object.keys(fresh.handlers).length === 0 && Object.keys(fresh.commands).length === 0;
  console.log(`${ok ? "PASS" : "FAIL"} PERL_SLOP_GATES=0 registers nothing`);
  if (!ok) fails++;
  console.log(fails ? `\n${fails} FAILURES` : "\nall checks passed");
  process.exit(fails ? 1 : 0);
}

const first = makeApi();
ext.default(first.api);
const { handlers, commands, ctx, state, notices } = first;

const call = (name, input, useCtx = ctx) =>
  handlers.tool_call({ type: "tool_call", toolCallId: "t1", toolName: name, input }, useCtx);

const reset = (entries = []) => {
  state.entries = entries;
  handlers.session_start({}, ctx);
};

const skillRead = (toolCallId, name, useCtx = ctx, useHandlers = handlers) =>
  useHandlers.tool_result(
    {
      type: "tool_result",
      toolCallId,
      toolName: "read",
      input: { path: `${repoRoot()}/skills/${name}/SKILL.md` },
      content: [{ type: "text", text: "x" }],
      isError: false,
    },
    useCtx,
  );

const loadProseAndReading = async (tag) => {
  await skillRead(`${tag}-r`, "reading-perl");
  await skillRead(`${tag}-i`, "information-security");
  await skillRead(`${tag}-s`, "situational-awareness");
};

reset();
check("edit .pm, no skills loaded", await call("edit", { path: "/tmp/foo.pm", edits: [{ oldText: "a", newText: "b" }] }), true, "reading-perl");
check("write .md, no skills loaded", await call("write", { path: "/tmp/x.md", content: "hi" }), true, "information-security");
check("bash git commit in /tmp (not a repo)", await call("bash", { command: "git commit -m x" }), false);
check("bash expansion $HOME", await call("bash", { command: "ls $HOME" }), true);
check("bash plain ls", await call("bash", { command: "ls -la" }), false);
check("bash single-quoted $2", await call("bash", { command: "awk '{print $2}' file" }), false);
check("bash pkill", await call("bash", { command: "pkill -f foo" }), true, "killing-processes");
check("bash cp -r", await call("bash", { command: "cp -r a b" }), true, "copying-files");
check("bash gh pr create, no assignee", await call("bash", { command: "gh pr create --title x" }), true, "keeping-history-linear");
check("bash perl -d", await call("bash", { command: "perl -d foo.pl" }), true, "debugging-perl");
check("bash redirect to .pm", await call("bash", { command: "cat > /tmp/y.pm" }), true, "reading-perl");

// A skill load counts once it is in the session history: session_start
// rebuilds the loaded set from buildContextEntries.
reset([{ message: { role: "user", content: "x" }, toolResult: { input: { path: `${repoRoot()}/skills/reading-perl/SKILL.md` } } }]);
check("edit .pm after session_start reconstruction, prose missing", await call("edit", { path: "/tmp/foo.pm", edits: [{ oldText: "a", newText: "b" }] }), true, "information-security");
await skillRead("recon-i", "information-security");
await skillRead("recon-s", "situational-awareness");
check("edit .pm after reconstruction plus prose loads", await call("edit", { path: "/tmp/foo.pm", edits: [{ oldText: "a", newText: "b" }] }), false);

// Compaction clears the loaded set.
handlers.session_compact({}, ctx);
check("edit .pm after session_compact", await call("edit", { path: "/tmp/foo.pm", edits: [{ oldText: "a", newText: "b" }] }), true, "reading-perl");

// /skill:<name> input counts as a load.
reset();
handlers.input({ text: "/skill:reading-perl" }, ctx);
handlers.input({ text: "/skill:information-security" }, ctx);
handlers.input({ text: "/skill:situational-awareness" }, ctx);
check("edit .pm after /skill: inputs", await call("edit", { path: "/tmp/foo.pm", edits: [{ oldText: "a", newText: "b" }] }), false);

// before_agent_start reminders.
reset();
const reminder = handlers.before_agent_start({ messageType: "user", prompt: "hello" }, ctx);
check("before_agent_start names the prose skills when none are loaded", reminder?.message?.content ?? "", false);
console.log(`${reminder?.message?.content?.includes("information-security") ? "PASS" : "FAIL"} reminder content names information-security`);
if (!reminder?.message?.content?.includes("information-security")) fails++;
const perlProject = mkdtempSync(path.join(tmpdir(), "perl-slop-perlproj-"));
mkdirSync(path.join(perlProject, ".git"));
mkdirSync(path.join(perlProject, "lib"));
const slowReminder = handlers.before_agent_start(
  { messageType: "user", prompt: "why is this so slow?" },
  { ...ctx, cwd: perlProject },
);
console.log(`${slowReminder?.message?.content?.includes("profiling-perl") ? "PASS" : "FAIL"} slow prompt in a Perl project names profiling-perl`);
if (!slowReminder?.message?.content?.includes("profiling-perl")) fails++;
await loadProseAndReading("rem");
const quiet = handlers.before_agent_start({ messageType: "user", prompt: "hello" }, ctx);
console.log(`${quiet === undefined ? "PASS" : "FAIL"} no reminder once the prose skills are loaded`);
if (quiet !== undefined) fails++;

// /perl-slop-status reports the loaded set.
reset();
await skillRead("status-r", "reading-perl");
await commands["perl-slop-status"].handler("", ctx);
console.log(`${notices.at(-1)?.includes("reading-perl") ? "PASS" : "FAIL"} status names the loaded skill`);
if (!notices.at(-1)?.includes("reading-perl")) fails++;
handlers.session_compact({}, ctx);
await commands["perl-slop-status"].handler("", ctx);
console.log(`${notices.at(-1)?.includes("No perl-slop skills loaded yet") ? "PASS" : "FAIL"} status is empty after compaction`);
if (!notices.at(-1)?.includes("No perl-slop skills loaded yet")) fails++;

// Commands that shape history wait for keeping-history-linear (mirrors
// t/skill-gates.t).
reset();
for (const cmd of [
  "git rebase origin/master",
  "git rebase -i origin/master",
  "git merge bogus-branch",
  "git pull",
  "git cherry-pick 1a2b3c4",
  "git revert 1a2b3c4",
  "git push --force-with-lease=bogus:1a2b3c4 origin bogus",
  "git push --force origin bogus",
  "git push -uf origin bogus",
  "git push origin +bogus",
  "git -C /bogus rebase origin/master",
  "git -c core.editor=true rebase --continue",
  "cd /bogus && git pull --rebase",
  "echo hi\ngit merge bogus",
  "gh pr merge 12 --rebase",
]) check(`history gate refuses: ${cmd}`, await call("bash", { command: cmd }), true, "keeping-history-linear");
await skillRead("hist", "keeping-history-linear");
check("history gate allows git rebase once loaded", await call("bash", { command: "git rebase origin/master" }), false);
check("history gate allows gh pr merge once loaded", await call("bash", { command: "gh pr merge 12 --rebase" }), false);
reset();
for (const cmd of [
  "git push origin bogus",
  "git push -u origin bogus",
  "git fetch origin",
  "git log --merges",
  "git merge-base HEAD origin/master",
  "git rebase-bogus",
  "git commit-tree HEAD^{tree}",
  "git log --grep='git rebase'",
  "cat <<EOF\ngit rebase x\nEOF",
  "gh pr view 12",
]) check(`history gate allows: ${cmd}`, await call("bash", { command: cmd }), false);

// MCP publish tools go through the prose gate.
reset();
check("mcp__github__add_issue_comment, no skills loaded", await call("mcp__github__add_issue_comment", { issue: 1, body: "hi" }), true, "information-security");
await skillRead("mcp-i", "information-security");
await skillRead("mcp-s", "situational-awareness");
check("mcp__github__add_issue_comment after prose loads", await call("mcp__github__add_issue_comment", { issue: 1, body: "hi" }), false);

// .perl-slop.json before_edit adds requirements on top of the base gates.
const configRepo = mkdtempSync(path.join(tmpdir(), "perl-slop-config-"));
mkdirSync(path.join(configRepo, ".git"));
writeFileSync(path.join(configRepo, ".perl-slop.json"), JSON.stringify({ before_edit: { "**.pm": ["data-perl"] } }));
const configCtx = { ...ctx, cwd: configRepo };
reset();
await loadProseAndReading("cfg");
check(".perl-slop.json before_edit requires data-perl", await call("edit", { path: `${configRepo}/lib/Foo.pm`, edits: [{ oldText: "a", newText: "b" }] }, configCtx), true, "data-perl");
await skillRead("cfg-d", "data-perl", configCtx);
check(".perl-slop.json before_edit satisfied by data-perl", await call("edit", { path: `${configRepo}/lib/Foo.pm`, edits: [{ oldText: "a", newText: "b" }] }, configCtx), false);

// The read nudge fires after ten reads with no edit.  Give it a fresh prompt
// id: the skill reads above already fired the nudge once for the default key.
state.entries = [{ id: "nudge-prompt", message: { role: "user" } }];
reset(state.entries);
handlers.tool_result({ type: "tool_result", toolCallId: "nudge-edit", toolName: "edit", input: {}, content: [{ type: "text", text: "x" }], isError: false }, ctx);
let ninth;
for (let i = 0; i < 9; i++) {
  ninth = handlers.tool_result({ type: "tool_result", toolCallId: `nudge-${i}`, toolName: "read", input: { path: "/tmp/x.pm" }, content: [{ type: "text", text: "x" }], isError: false }, ctx);
}
console.log(`${ninth === undefined ? "PASS" : "FAIL"} ninth read draws no nudge`);
if (ninth !== undefined) fails++;
const tenth = handlers.tool_result({ type: "tool_result", toolCallId: "nudge-9", toolName: "read", input: { path: "/tmp/x.pm" }, content: [{ type: "text", text: "x" }], isError: false }, ctx);
console.log(`${tenth?.content?.[0]?.text?.includes("[perl-slop]") ? "PASS" : "FAIL"} tenth read draws the nudge`);
if (!tenth?.content?.[0]?.text?.includes("[perl-slop]")) fails++;

if (process.env.EXTRA_ONLY) {
  // Lexer-specific gates (the segment-splitting approximation got these wrong)
  const extra = [
    ["echo 'git commit -m x' (quoted)", "echo 'git commit -m x'", false],
    ["cat <<EOF with git commit in body", "cat <<EOF\ngit commit -m x\nEOF", false],
    ["echo \"$HOME\"", "echo \"$HOME\"", true],
    ["echo '$HOME' (single-quoted)", "echo '$HOME'", false],
    ["bash -c 'echo $HOME'", "bash -c 'echo $HOME'", true],
    ["eval \"echo $HOME\"", "eval \"echo $HOME\"", true],
    ["cp --recursive a b", "cp --recursive a b", true],
    ["tar -xf a.tar", "tar -xf a.tar", true],
    ["perl -pi -e 's/a/b/' x.pm", "perl -pi -e 's/a/b/' x.pm", true],
    ["sed -n '1p' x.pm (read only)", "sed -n '1p' x.pm", false],
    ["cat <<EOF with $HOME in body", "cat <<EOF\nhello $HOME\nEOF", true],
    ["cat <<'EOF' with $HOME in body", "cat <<'EOF'\nhello $HOME\nEOF", false],
    ["echo $(git status)", "echo $(git status)", true],
    ["echo `git status`", "echo `git status`", true],
    ["for f in a b; do echo x; done", "for f in a b; do echo x; done", true],
    ["gh pr create --title '--assignee x'", "gh pr create --title '--assignee x'", true],
  ];
  const fresh = makeApi();
  ext.default(fresh.api);
  const call2 = (name, input) => fresh.handlers.tool_call({ type: "tool_call", toolCallId: "t2", toolName: name, input }, fresh.ctx);
  for (const [label, cmd, want] of extra) check(label, await call2("bash", { command: cmd }), want);
}
console.log(fails ? `\n${fails} FAILURES` : "\nall checks passed");
process.exit(fails ? 1 : 0);
