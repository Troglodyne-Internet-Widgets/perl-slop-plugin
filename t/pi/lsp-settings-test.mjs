// Check what extensions/perlnavigator.ts answers when the server asks for
// configuration, using the fake server in fake-perlnavigator.mjs.  The real
// server would accept the answers silently, so this is the only place the
// perlbrew wiring (perlPath, profiles, includePaths) is asserted.
import { spawnSync } from "node:child_process";
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { piPaths, repoRoot } from "./lib.mjs";

const scratch = mkdtempSync(path.join(tmpdir(), "perl-slop-lsp-settings-"));
const binDir = path.join(scratch, "bin");
mkdirSync(binDir);
const fake = path.join(binDir, "perlnavigator");
writeFileSync(fake, readFileSync(`${repoRoot()}/t/pi/fake-perlnavigator.mjs`, "utf8"));
chmodSync(fake, 0o755);
const logFile = path.join(scratch, "messages.jsonl");
process.env.FAKE_LOG = logFile;
process.env.PATH = `${binDir}:${process.env.PATH}`;

const { createJiti } = await import(piPaths().jiti);
const handlers = {};
const tools = {};
const pi = {
  on: (name, fn) => { handlers[name] = fn; },
  registerCommand: () => {},
  registerTool: (def) => { tools[def.name] = def; },
};
const jiti = createJiti(import.meta.url, {
  alias: {
    typebox: piPaths().typebox,
    "@earendil-works/pi-coding-agent": piPaths().piDist,
  },
});
const ext = await jiti.import(`${repoRoot()}/extensions/perlnavigator.ts`);
ext.default(pi);

let fails = 0;
const check = (label, ok, detail = "") => {
  console.log(`${ok ? "PASS" : "FAIL"} ${label}${detail ? ` :: ${detail}` : ""}`);
  if (!ok) fails++;
};

const makeWorkspace = (name, withProfiles) => {
  const dir = path.join(scratch, name);
  mkdirSync(path.join(dir, "lib"), { recursive: true });
  if (withProfiles) {
    writeFileSync(path.join(dir, ".perlcriticrc"), "severity = brutal\n");
    writeFileSync(path.join(dir, ".perltidyrc"), "-l=100\n");
  }
  spawnSync("git", ["init", "-q"], { cwd: dir });
  const file = path.join(dir, "lib", "Foo.pm");
  writeFileSync(file, "package Foo;\n1;\n");
  return { dir, file };
};

const settingsAnswer = async (offset) => {
  for (let i = 0; i < 40; i++) {
    try {
      const lines = readFileSync(logFile, "utf8").trim().split("\n").slice(offset);
      for (const line of lines) {
        const msg = JSON.parse(line);
        if (Array.isArray(msg.result) && msg.result[0] && typeof msg.result[0].perlPath === "string") return msg.result[0];
      }
    } catch { /* log not written yet */ }
    await new Promise((r) => setTimeout(r, 50));
  }
  return undefined;
};

const runWorkspace = async (name, withProfiles, wantProfiles) => {
  const offset = existsSync(logFile) && readFileSync(logFile, "utf8").trim() ? readFileSync(logFile, "utf8").trim().split("\n").length : 0;
  const { dir, file } = makeWorkspace(name, withProfiles);
  const ctx = { cwd: dir, ui: { notify: () => {} } };
  await handlers.session_start({}, ctx);
  const out = await tools.perl_diagnostics.execute("t1", { path: file }, undefined, undefined, ctx);
  check(`${name}: diagnostics against the fake server`, out.content[0].text.includes("No diagnostics"), out.content[0].text.slice(0, 80));
  const settings = await settingsAnswer(offset);
  check(`${name}: client answers workspace/configuration`, Boolean(settings), JSON.stringify(settings));
  if (settings) {
    check(`${name}: perlPath is absolute`, settings.perlPath.startsWith("/"), settings.perlPath);
    check(`${name}: perlcriticProfile ${wantProfiles ? "set from the workspace root" : "absent"}`, wantProfiles ? settings.perlcriticProfile === path.join(dir, ".perlcriticrc") : settings.perlcriticProfile === undefined);
    check(`${name}: perltidyProfile ${wantProfiles ? "set from the workspace root" : "absent"}`, wantProfiles ? settings.perltidyProfile === path.join(dir, ".perltidyrc") : settings.perltidyProfile === undefined);
    check(`${name}: includePaths names the workspace lib`, JSON.stringify(settings.includePaths) === JSON.stringify([path.join(dir, "lib")]), JSON.stringify(settings.includePaths));
  }
  await handlers.session_shutdown({}, ctx);
};

await runWorkspace("with-profiles", true, true);
await runWorkspace("bare", false, false);

// The client must declare the configuration capability, or the server never asks.
const log = readFileSync(logFile, "utf8").trim().split("\n").map((l) => JSON.parse(l));
const init = log.find((m) => m.method === "initialize");
check("initialize declares workspace.configuration", init?.params?.capabilities?.workspace?.configuration === true);

console.log(fails ? `\n${fails} FAILURES` : "\nall checks passed");
process.exit(fails ? 1 : 0);
