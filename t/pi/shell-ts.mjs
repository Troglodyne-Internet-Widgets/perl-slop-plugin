// Run extensions/shell.ts over t/pi/shell-corpus.json and print the
// result as JSON.  t/pi-gates.t compares it with the Perl oracle,
// t/pi/shell-oracle.pl, which runs hooks/skill-gates.pl's shell_commands().
import { readFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { piPaths, repoRoot } from "./lib.mjs";

const { createJiti } = await import(piPaths().jiti);
const jiti = createJiti(import.meta.url);
const { shellCommands } = await jiti.import(`${repoRoot()}/extensions/shell.ts`);
const corpus = JSON.parse(readFileSync(path.join(path.dirname(fileURLToPath(import.meta.url)), "shell-corpus.json"), "utf8"));
const out = corpus.map((cmd) => ({
  cmd,
  commands: shellCommands(cmd).map((c) => ({
    words: c.words.map((w) => ({ text: w.text, bare: w.bare })),
    writes: c.writes,
    input: c.input,
    expansions: c.expansions,
  })),
}));
console.log(JSON.stringify(out));
