// Drive extensions/perl-slop-gates.ts through a mock Pi API and check the
// gates block what hooks/skill-gates.pl blocks.  Run with no environment
// for the main checks, and EXTRA_ONLY=1 for the lexer-specific ones (the
// extension keeps loaded-skill state at module level, so the two sets run
// in separate processes).  t/pi-gates.t runs both.
import { piPaths, repoRoot } from "./lib.mjs";

const { createJiti } = await import(piPaths().jiti);

function makeApi() {
  const handlers = {};
  const pi = {
    on: (name, fn) => { handlers[name] = fn; },
    registerCommand: () => {},
    registerFlag: () => {},
    registerTool: () => {},
    registerProvider: () => {},
  };
  const ctx = {
    cwd: "/tmp",
    ui: { notify: (m, k) => console.log(`  notify[${k}]: ${m}`) },
    sessionManager: { buildContextEntries: () => [] },
  };
  return { pi, handlers, ctx };
}
const first = makeApi();
const jiti = createJiti(import.meta.url, {
  alias: { "@earendil-works/pi-coding-agent": piPaths().piDist },
});
const ext = await jiti.import(`${repoRoot()}/extensions/perl-slop-gates.ts`);
ext.default(first.pi);

const call = (name, input) =>
  first.handlers.tool_call({ type: "tool_call", toolCallId: "t1", toolName: name, input }, first.ctx);

let fails = 0;
const check = (label, got, wantBlock) => {
  const blocked = Boolean(got?.block);
  console.log(`${blocked === wantBlock ? "PASS" : "FAIL"} ${label} -> ${blocked ? "blocked" : "allowed"}${got?.reason ? ` :: ${got.reason.slice(0, 110)}...` : ""}`);
  if (blocked !== wantBlock) fails++;
};

const skillRead = (toolCallId, name) =>
  first.handlers.tool_result(
    {
      type: "tool_result",
      toolCallId,
      toolName: "read",
      input: { path: `${repoRoot()}/skills/${name}/SKILL.md` },
      content: [{ type: "text", text: "x" }],
      isError: false,
    },
    first.ctx,
  );

if (!process.env.EXTRA_ONLY) {
  check("edit .pm, no skills loaded", await call("edit", { path: "/tmp/foo.pm", edits: [{ oldText: "a", newText: "b" }] }), true);
  check("write .md, no skills loaded", await call("write", { path: "/tmp/x.md", content: "hi" }), true);
  check("bash git commit in /tmp (not a repo)", await call("bash", { command: "git commit -m x" }), false);
  check("bash expansion $HOME", await call("bash", { command: "ls $HOME" }), true);
  check("bash plain ls", await call("bash", { command: "ls -la" }), false);
  check("bash single-quoted $2", await call("bash", { command: "awk '{print $2}' file" }), false);
  check("bash pkill", await call("bash", { command: "pkill -f foo" }), true);
  check("bash cp -r", await call("bash", { command: "cp -r a b" }), true);
  check("bash gh pr create, no assignee", await call("bash", { command: "gh pr create --title x" }), true);
  check("bash perl -d", await call("bash", { command: "perl -d foo.pl" }), true);
  check("bash redirect to .pm", await call("bash", { command: "cat > /tmp/y.pm" }), true);

  // Load a skill via a successful read result, then edit a .pm still needs prose skills
  await skillRead("r1", "reading-perl");
  check("edit .pm after reading-perl only", await call("edit", { path: "/tmp/foo.pm", edits: [{ oldText: "a", newText: "b" }] }), true);
  await skillRead("r2", "information-security");
  await skillRead("r3", "situational-awareness");
  check("edit .pm after all 3 skills", await call("edit", { path: "/tmp/foo.pm", edits: [{ oldText: "a", newText: "b" }] }), false);
}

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
  ext.default(fresh.pi);
  const call2 = (name, input) => fresh.handlers.tool_call({ type: "tool_call", toolCallId: "t2", toolName: name, input }, fresh.ctx);
  for (const [label, cmd, want] of extra) check(label, await call2("bash", { command: cmd }), want);
}
console.log(fails ? `\n${fails} FAILURES` : "\nall checks passed");
process.exit(fails ? 1 : 0);
