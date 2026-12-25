#!/usr/bin/env node
// A stand-in perlnavigator: logs every message it receives (one JSON object
// per line) to the file named by FAKE_LOG, answers initialize, asks for
// configuration and workspace folders like the real server, and publishes
// empty diagnostics after didOpen.  t/pi/lsp-settings-test.mjs uses it to
// check what the extension answers, which the real server would not show.
import { appendFileSync } from "node:fs";

const log = (msg) => appendFileSync(process.env.FAKE_LOG, `${JSON.stringify(msg)}\n`);
const send = (msg) => {
  const body = JSON.stringify(msg);
  process.stdout.write(`Content-Length: ${Buffer.byteLength(body)}\r\n\r\n${body}`);
};
let nextId = 1;

let buffer = Buffer.alloc(0);
process.stdin.on("data", (chunk) => {
  buffer = Buffer.concat([buffer, chunk]);
  for (;;) {
    const headEnd = buffer.indexOf("\r\n\r\n");
    if (headEnd === -1) return;
    const length = Number(/Content-Length: (\d+)/.exec(buffer.subarray(0, headEnd).toString())?.[1]);
    if (Number.isNaN(length) || buffer.length < headEnd + 4 + length) return;
    const msg = JSON.parse(buffer.subarray(headEnd + 4, headEnd + 4 + length).toString());
    buffer = buffer.subarray(headEnd + 4 + length);
    log(msg);
    if (msg.method === "initialize") {
      send({ jsonrpc: "2.0", id: msg.id, result: { capabilities: {} } });
    } else if (msg.method === "initialized") {
      send({ jsonrpc: "2.0", id: nextId++, method: "workspace/configuration", params: { items: [{ scopeUri: "file:///x", section: "perlnavigator" }] } });
      send({ jsonrpc: "2.0", id: nextId++, method: "workspace/workspaceFolders", params: null });
    } else if (msg.method === "textDocument/didOpen") {
      const uri = msg.params.textDocument.uri;
      send({ jsonrpc: "2.0", method: "textDocument/publishDiagnostics", params: { uri, diagnostics: [] } });
    } else if (msg.id !== undefined) {
      send({ jsonrpc: "2.0", id: msg.id, result: null });
    }
  }
});
