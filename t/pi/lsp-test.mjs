// Drive the tools of extensions/perlnavigator.ts through a mock Pi API
// against the real perlnavigator server.  t/pi-gates.t runs this when
// perlnavigator is on PATH.
import { mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { piPaths, repoRoot } from "./lib.mjs";

// LSP_NO_SERVER=1 runs only the missing-binary path: PATH is emptied before
// the extension loads, so session_start warns and every tool reports the
// spawn failure instead of hanging.  t/pi-gates.t runs both modes.

const { createJiti } = await import(piPaths().jiti);

const handlers = {};
const tools = {};
const pi = {
  on: (name, fn) => { handlers[name] = fn; },
  registerCommand: () => {},
  registerTool: (def) => { tools[def.name] = def; },
};
const ctx = {
  cwd: "/tmp",
  ui: { notify: (m, k) => console.log(`  notify[${k}]: ${m}`) },
};

if (process.env.LSP_NO_SERVER) process.env.PATH = mkdtempSync(path.join(tmpdir(), "perl-slop-empty-path-"));
const jiti = createJiti(import.meta.url, {
  alias: {
    typebox: piPaths().typebox,
    "@earendil-works/pi-coding-agent": piPaths().piDist,
  },
});
const ext = await jiti.import(`${repoRoot()}/extensions/perlnavigator.ts`);
ext.default(pi);
console.log("tools:", Object.keys(tools).sort().join(", "));
await handlers.session_start({}, ctx);

if (process.env.LSP_NO_SERVER) {
  await handlers.session_start({}, ctx);
  let fails = 0;
  const out = await tools.perl_diagnostics.execute("t1", { path: "/tmp/whatever.pm" }, undefined, undefined, ctx);
  const text = out.content.map((c) => c.text).join("\n");
  const ok = /failed/.test(text);
  console.log(`${ok ? "PASS" : "FAIL"} diagnostics reports the missing server :: ${text.slice(0, 120)}`);
  if (!ok) fails++;
  console.log(fails ? `\n${fails} FAILURES` : "\nall checks passed");
  process.exit(fails ? 1 : 0);
}

const scratch = mkdtempSync(path.join(tmpdir(), "perl-slop-lsp-"));
const sample = path.join(scratch, "sample.pm");
const bad = path.join(scratch, "bad.pm");
const untidy = path.join(scratch, "untidy.pm");
writeFileSync(sample, 'package Sample;\nuse strict;\n\nsub greet {\n    my $name = shift;\n    return "hello $name";\n}\n1;\n');
writeFileSync(bad, 'package Bad;\nuse strict;\n\nsub broken {\n    my $x = ;\n}\n1;\n');
writeFileSync(untidy, 'package Sample;\nuse strict;\nsub greet {\nmy $name = shift;\nreturn "hello $name";\n}\n1;\n');

let fails = 0;
const callTool = async (name, params) => {
  const out = await tools[name].execute("t1", params, undefined, undefined, ctx);
  return out.content.map((c) => c.text).join("\n");
};
const check = (label, text, want) => {
  const ok = text.includes(want);
  console.log(`${ok ? "PASS" : "FAIL"} ${label} :: ${text.slice(0, 120).replace(/\n/g, " | ")}`);
  if (!ok) fails++;
};

check("diagnostics clean", await callTool("perl_diagnostics", { path: sample }), "No diagnostics");
check("diagnostics syntax error", await callTool("perl_diagnostics", { path: bad }), "syntax error");
check("definition", await callTool("perl_definition", { path: sample, line: 3, character: 4 }), `${sample}:4:1`);
check("hover", await callTool("perl_hover", { path: sample, line: 3, character: 4 }), "greet");
check("symbols", await callTool("perl_symbols", { path: sample }), "greet");
check("completion", await callTool("perl_completion", { path: sample, line: 4, character: 12 }), "$name");
const formatted = await callTool("perl_format", { path: untidy });
check("format indents", formatted, "    my $name = shift;");
// The server answers null where there is nothing to show; the tools say so.
check("definition on a blank line", await callTool("perl_definition", { path: sample, line: 2, character: 0 }), "No definition");
check("hover on a blank line", await callTool("perl_hover", { path: sample, line: 2, character: 0 }), "No hover information");
// Editing a file after it was opened must re-sync, not answer from the
// first didOpen: break the sample, then check the new diagnostics appear.
writeFileSync(sample, 'package Sample;\nuse strict;\n\nsub greet {\n    my $x = ;\n}\n1;\n');
check("diagnostics after an edit re-check the new text", await callTool("perl_diagnostics", { path: sample }), "syntax error");
writeFileSync(sample, 'package Sample;\nuse strict;\n\nsub greet {\n    my $name = shift;\n    return "hello $name";\n}\n1;\n');
// The restored file has critic warnings (package case, no use warnings),
// but the syntax error from the broken text must be gone.
const restored = await callTool("perl_diagnostics", { path: sample });
console.log(`${!restored.includes("syntax error") && restored.includes("Critic") ? "PASS" : "FAIL"} diagnostics after restoring the file :: ${restored.slice(0, 120).replace(/\n/g, " | ")}`);
if (restored.includes("syntax error") || !restored.includes("Critic")) fails++;

// A file that does not exist is reported, not thrown past the harness.
check("diagnostics on a missing file", await callTool("perl_diagnostics", { path: path.join(scratch, "no-such.pm") }), "failed");

await handlers.session_shutdown({}, ctx);
console.log(fails ? `\n${fails} FAILURES` : "\nall checks passed");
process.exit(fails ? 1 : 0);
