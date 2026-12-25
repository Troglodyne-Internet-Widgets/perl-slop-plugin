// Shared path resolution for the Pi extension harnesses in t/pi/.
//
// PI_NODE_MODULES names the node_modules directory of a Pi install, and
// PERL_SLOP_ROOT names the checkout.  Without them, both are found from
// the usual places: the newest release under ~/.pi/agent/install/releases,
// and two directories up from this file.
import { existsSync, readdirSync } from "node:fs";
import { homedir } from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

export function repoRoot() {
  return process.env.PERL_SLOP_ROOT ?? path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..", "..");
}

function newestRelease() {
  const base = path.join(homedir(), ".pi", "agent", "install", "releases");
  if (!existsSync(base)) return undefined;
  const versions = readdirSync(base, { withFileTypes: true })
    .filter((entry) => entry.isDirectory())
    .map((entry) => entry.name)
    .filter((name) => /^\d+\.\d+\.\d+/.test(name))
    .sort((a, b) => {
      const parts = (name) => name.split(/[.-]/).map((part) => Number(part) || 0);
      const [pa, pb] = [parts(a), parts(b)];
      for (let i = 0; i < Math.max(pa.length, pb.length); i++) {
        if ((pa[i] ?? 0) !== (pb[i] ?? 0)) return (pa[i] ?? 0) - (pb[i] ?? 0);
      }
      return 0;
    });
  return versions.at(-1);
}

export function piNodeModules() {
  if (process.env.PI_NODE_MODULES) return process.env.PI_NODE_MODULES;
  const release = newestRelease();
  if (!release) throw new Error("no Pi install found under ~/.pi/agent/install/releases (set PI_NODE_MODULES)");
  return path.join(homedir(), ".pi", "agent", "install", "releases", release, "node_modules");
}

export function piPaths() {
  const modules = piNodeModules();
  return {
    jiti: path.join(modules, "jiti", "lib", "jiti.mjs"),
    piDist: path.join(modules, "@earendil-works", "pi-coding-agent", "dist", "index.js"),
    typebox: path.join(modules, "typebox", "build", "index.mjs"),
  };
}
