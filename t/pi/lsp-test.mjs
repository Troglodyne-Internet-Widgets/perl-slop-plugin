// Drive the tools of extensions/perlnavigator.ts through a mock Pi API
// against the real perlnavigator server.  t/pi-gates.t runs this when
// perlnavigator is on PATH.
import { mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { piPaths, repoRoot } from "./lib.mjs";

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

await handlers.session_shutdown({}, ctx);
console.log(fails ? `\n${fails} FAILURES` : "\nall checks passed");
process.exit(fails ? 1 : 0);
