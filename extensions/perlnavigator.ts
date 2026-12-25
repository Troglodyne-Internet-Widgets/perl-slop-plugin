/**
 * Perlnavigator LSP client for Pi — DEFERRED.
 *
 * Pi has no LSP client, so this will be a hand-rolled JSON-RPC-over-stdio
 * client that spawns `perlnavigator --stdio`, answers the server's
 * `workspace/configuration` requests with perlnavigator settings
 * (perlPath resolved from PATH, .perlcriticrc/.perltidyrc profiles when
 * present in the workspace root), and exposes diagnostics / go-to-definition
 * / hover / completion / document symbols to the model as tools, plus a
 * formatting helper.
 *
 * For now this only probes for the binary at session start and warns once
 * if it is missing, so installing the package without the system
 * prerequisite is visible rather than silent. It registers no tools.
 *
 * TODO: implement the client. Keep the settings logic here — the server
 * supports workspace/configuration, so no per-machine editor config is
 * needed. Upstream: https://github.com/bscan/PerlNavigator (Debian's
 * package is older; --stdio is required).
 */
import { spawnSync } from "node:child_process";
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";

export default function (pi: ExtensionAPI) {
  pi.on("session_start", (_event, ctx) => {
    if (process.env.PERL_SLOP_GATES === "0") return;
    const found = spawnSync("which", ["perlnavigator"], { encoding: "utf8" });
    if (found.status !== 0) {
      ctx.ui.notify("perl-slop: `perlnavigator` not found on PATH — LSP support is disabled (install: apt install perlnavigator).", "warning");
    }
  });
}
