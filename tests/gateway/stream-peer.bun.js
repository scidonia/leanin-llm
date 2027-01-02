// Loopback raw HTTP/1.1 streaming peer for the gateway streaming scenarios.
//
// Usage: bun stream-peer.bun.js <mode> <port> <fixturesDir> <syncDir> [targetPath]
//
// The optional target path defaults to `/deepseek/v1/chat/completions` so existing modes keep
// their bytes unchanged; an OpenAI mode can pass `/openai/v1/chat/completions` or
// `/openai/v1/responses`.
//
// Modes:
//   openai-sibling
//     Opens connection B with the OpenAI streaming chat request and waits until its first decoded
//     SSE chunk arrives, then opens connection A with the OpenAI sibling request, resets A with
//     RST once the stub records it, releases A's upstream head, and releases B's remaining body.
//     B's complete raw response wire bytes are written to <syncDir>/osib-b-capture.
//   openai-responses-sibling
//     Opens connection B with the OpenAI Responses streaming request and waits until its first
//     decoded SSE chunk arrives, then opens connection A with the OpenAI Responses sibling
//     request, resets A with RST once the stub records it, releases A's upstream head, and
//     releases B's remaining body. B's complete raw response wire bytes are written to
//     <syncDir>/orsib-b-capture.
//   sibling
//     Opens connection B with the streaming chat request and waits until its first decoded SSE
//     chunk arrives, then opens connection A with the streaming reasoner request, resets A with
//     RST once the stub records it, releases A's upstream head, and releases B's remaining body.
//     B's complete raw response wire bytes are written to <syncDir>/peer-b-capture.
//   cross-lane-capacity
//     Opens connection A (reasoner), reads only through its streaming response head, then pauses
//     socket reads so downstream capacity stays exhausted. Waits for <syncDir>/cl-b-start, then
//     opens connection B (chat) and waits for its first decoded chunk, signalling
//     <syncDir>/cl-peer-b-first-chunk. Waits for <syncDir>/cl-a-close, resets A, and signals
//     <syncDir>/cl-peer-a-closed; then waits for <syncDir>/cl-b-release and writes B's raw wire
//     bytes to <syncDir>/cl-peer-b-capture. A's pre-close wire bytes go to cl-peer-a-capture.
//   cancel-queued-data
//     Opens connection A (reasoner), reads until its first decoded SSE chunk arrives, pauses
//     socket reads so queued body data stays unconsumed, writes its wire prefix to
//     <syncDir>/cq-peer-a-capture, and signals <syncDir>/cq-peer-a-first-chunk. Waits for
//     <syncDir>/cq-b-start, opens connection B (chat), waits for B's first decoded chunk and
//     signals <syncDir>/cq-peer-b-first-chunk. Waits for <syncDir>/cq-a-close, resets A, signals
//     <syncDir>/cq-peer-a-closed, then waits for <syncDir>/cq-b-release and writes B's raw wire
//     bytes to <syncDir>/cq-peer-b-capture.
//   shutdown-pending
//     Opens one streaming chat connection, signals <syncDir>/shutdown-pending-sent, waits for
//     <syncDir>/shutdown-pending-reset, resets the connection with RST and signals
//     <syncDir>/shutdown-pending-reset-done.
//   shutdown-data-capacity
//     Opens connection A (reasoner), waits for its first decoded chunk, pauses socket reads,
//     writes A's wire prefix to <syncDir>/cl-peer-a-capture and signals
//     <syncDir>/cl-peer-a-paused. Waits for <syncDir>/cl-b-start, opens B (chat), waits for
//     B's first decoded chunk, signals <syncDir>/cl-peer-b-first-chunk, waits for
//     <syncDir>/cl-b-release and writes B's raw wire bytes to <syncDir>/cl-peer-b-capture.
//     Signals <syncDir>/sd-peer-b-done, waits for <syncDir>/sd-peer-release-a, resets A and
//     signals <syncDir>/sd-peer-a-closed.
//   stall-after-chunk
//     Opens A (reasoner), waits for A's first decoded chunk, writes that wire prefix to
//     <syncDir>/sac-peer-a-prefix and signals <syncDir>/sac-peer-a-first-chunk. Waits for
//     <syncDir>/sac-b-start, opens B (chat), waits for B's completed response, writes B's raw wire bytes to
//     <syncDir>/sac-peer-b-capture and signals <syncDir>/sac-peer-b-complete. Waits for A's
//     completed response, writes <syncDir>/sac-peer-a-capture and signals
//     <syncDir>/sac-peer-a-complete.
//   stall-waiting-headers
//     Opens A (reasoner), waits for stub signal <syncDir>/swh-a-request, writes A's current
//     (empty) wire prefix to <syncDir>/swh-peer-a-prefix and signals
//     <syncDir>/swh-peer-a-held. Waits for <syncDir>/swh-b-start, opens B (chat), waits for B completion, writes
//     <syncDir>/swh-peer-b-capture and signals <syncDir>/swh-peer-b-complete. Waits for A
//     completion, writes <syncDir>/swh-peer-a-capture and signals <syncDir>/swh-peer-a-complete.
//   stall-downstream-writes
//     Opens A (reasoner), waits for its streaming response head, pauses socket reads, writes
//     A's wire prefix to <syncDir>/sdw-peer-a-prefix and signals <syncDir>/sdw-peer-a-paused.
//     Waits for <syncDir>/sdw-b-start, opens B (chat), waits for B completion, writes
//     <syncDir>/sdw-peer-b-capture and signals <syncDir>/sdw-peer-b-complete. Waits for
//     <syncDir>/sdw-a-close, resets A and signals <syncDir>/sdw-peer-a-closed.
//   stall-cancelled
//     Opens A (reasoner), waits for A's first decoded chunk, writes that wire prefix to
//     <syncDir>/sca-peer-a-prefix and signals <syncDir>/sca-peer-a-first-chunk. Waits for
//     <syncDir>/sca-b-start, opens B (chat), waits for B completion, writes
//     <syncDir>/sca-peer-b-capture and signals <syncDir>/sca-peer-b-complete. Waits for
//     <syncDir>/sca-a-close, resets A and signals <syncDir>/sca-peer-a-closed.
const fs = require("node:fs");
const net = require("node:net");
const path = require("node:path");

const [mode, portText, fixturesDir, syncDir, targetArg] = process.argv.slice(2);
const targetPath = targetArg || "/deepseek/v1/chat/completions";
const modes = [
  "sibling",
  "openai-sibling",
  "openai-responses-sibling",
  "cross-lane-capacity",
  "cancel-queued-data",
  "shutdown-pending",
  "shutdown-data-capacity",
  "stall-after-chunk",
  "stall-waiting-headers",
  "stall-downstream-writes",
  "stall-cancelled",
];
if (!modes.includes(mode) || !portText || !fixturesDir || !syncDir) {
  console.error(
    "usage: bun stream-peer.bun.js <sibling|openai-sibling|openai-responses-sibling|cross-lane-capacity|cancel-queued-data|shutdown-pending|shutdown-data-capacity|stall-after-chunk|stall-waiting-headers|stall-downstream-writes|stall-cancelled> <port> <fixturesDir> <syncDir> [targetPath]",
  );
  process.exit(2);
}
const port = Number(portText);
if (!Number.isInteger(port) || port <= 0) {
  console.error(`invalid port: ${portText}`);
  process.exit(2);
}

async function waitFile(file, timeoutMs = 10000) {
  const start = Date.now();
  while (!fs.existsSync(file)) {
    if (Date.now() - start > timeoutMs) {
      throw new Error(`timed out waiting for ${file}`);
    }
    await Bun.sleep(5);
  }
}

function connect() {
  return new Promise((resolve, reject) => {
    const sock = net.createConnection({ host: "127.0.0.1", port });
    let connected = false;
    sock.on("connect", () => {
      connected = true;
      resolve(sock);
    });
    sock.on("error", (error) => {
      if (!connected) reject(error);
    });
    sock.setTimeout(10000, () => sock.destroy(new Error("socket timeout")));
  });
}

function requestBytes(body, target = targetPath) {
  const head = [
    `POST ${target} HTTP/1.1`,
    `Host: 127.0.0.1:${port}`,
    "Content-Type: application/json",
    "Authorization: Bearer synthetic-gateway-caller-bearer",
    `Content-Length: ${body.length}`,
    "Connection: close",
  ].join("\r\n");
  return Buffer.concat([Buffer.from(`${head}\r\n\r\n`, "utf8"), body]);
}

function headEnd(buffer) {
  return buffer.indexOf("\r\n\r\n");
}

function firstChunkComplete(buffer) {
  const end = headEnd(buffer);
  if (end < 0) return false;
  let position = end + 4;
  const lineEnd = buffer.indexOf("\r\n", position);
  if (lineEnd < 0) return false;
  const sizeText = buffer.subarray(position, lineEnd).toString("latin1").trim();
  if (!/^[0-9a-fA-F]+$/.test(sizeText)) return false;
  const size = Number.parseInt(sizeText, 16);
  if (size === 0) return true;
  return buffer.length >= lineEnd + 2 + size + 2;
}

function resetAndWaitClose(sock) {
  return new Promise((resolve, reject) => {
    if (sock.destroyed || sock.readyState === "closed") {
      resolve();
      return;
    }
    const timer = setTimeout(
      () => reject(new Error("timed out waiting for close after reset")),
      10000,
    );
    sock.once("close", () => {
      clearTimeout(timer);
      resolve();
    });
    sock.once("error", () => {});
    sock.resetAndDestroy();
  });
}

function openTracked(body, target = targetPath) {
  const state = { chunks: [], error: null, ended: false };
  const sock = connect().then((connected) => {
    connected.on("error", (error) => {
      state.error = error;
    });
    connected.on("data", (chunk) => state.chunks.push(chunk));
    connected.on("end", () => {
      state.ended = true;
    });
    connected.write(requestBytes(body, target));
    return connected;
  });
  return { sock, state };
}

async function runOpenAISibling() {
  const chatBody = fs.readFileSync(
    path.join(fixturesDir, "requests", "openai_stream_chat.json"),
  );
  const siblingBody = fs.readFileSync(
    path.join(fixturesDir, "requests", "openai_stream_chat_sibling.json"),
  );
  const sockB = await connect();
  let bError = null;
  const bChunks = [];
  let bEnded = false;
  sockB.on("error", (error) => {
    bError = error;
  });
  sockB.on("data", (chunk) => bChunks.push(chunk));
  sockB.on("end", () => {
    bEnded = true;
  });
  sockB.write(requestBytes(chatBody, targetPath));
  const firstDeadline = Date.now() + 5000;
  while (!firstChunkComplete(Buffer.concat(bChunks))) {
    if (bError) throw bError;
    if (Date.now() > firstDeadline) throw new Error("timed out waiting for B first chunk");
    await Bun.sleep(5);
  }
  fs.writeFileSync(path.join(syncDir, "osib-b-first-chunk"), "ready\n");

  const sockA = await connect();
  sockA.on("error", () => {});
  sockA.write(requestBytes(siblingBody, targetPath));
  await waitFile(path.join(syncDir, "osib-a-request"), 5000);
  await resetAndWaitClose(sockA);
  fs.writeFileSync(path.join(syncDir, "osib-a-reset"), "reset\n");
  await Bun.sleep(100);
  fs.writeFileSync(path.join(syncDir, "osib-a-head-release"), "release\n");

  await waitFile(path.join(syncDir, "osib-b-release"), 10000);
  const endDeadline = Date.now() + 5000;
  while (!bEnded && !bError) {
    if (Date.now() > endDeadline) throw new Error("timed out waiting for B completion");
    await Bun.sleep(5);
  }
  if (bError) throw bError;
  fs.writeFileSync(path.join(syncDir, "osib-b-capture"), Buffer.concat(bChunks));
  sockB.destroy();
}

async function runOpenAIResponsesSibling() {
  const streamBody = fs.readFileSync(
    path.join(fixturesDir, "requests", "openai_responses_stream.json"),
  );
  const siblingBody = fs.readFileSync(
    path.join(fixturesDir, "requests", "openai_responses_stream_sibling.json"),
  );
  const sockB = await connect();
  let bError = null;
  const bChunks = [];
  let bEnded = false;
  sockB.on("error", (error) => {
    bError = error;
  });
  sockB.on("data", (chunk) => bChunks.push(chunk));
  sockB.on("end", () => {
    bEnded = true;
  });
  sockB.write(requestBytes(streamBody, targetPath));
  const firstDeadline = Date.now() + 5000;
  while (!firstChunkComplete(Buffer.concat(bChunks))) {
    if (bError) throw bError;
    if (Date.now() > firstDeadline) throw new Error("timed out waiting for B first chunk");
    await Bun.sleep(5);
  }
  fs.writeFileSync(path.join(syncDir, "orsib-b-first-chunk"), "ready\n");

  const sockA = await connect();
  sockA.on("error", () => {});
  sockA.write(requestBytes(siblingBody, targetPath));
  await waitFile(path.join(syncDir, "orsib-a-request"), 5000);
  await resetAndWaitClose(sockA);
  fs.writeFileSync(path.join(syncDir, "orsib-a-reset"), "reset\n");
  await Bun.sleep(100);
  fs.writeFileSync(path.join(syncDir, "orsib-a-head-release"), "release\n");

  await waitFile(path.join(syncDir, "orsib-b-release"), 10000);
  const endDeadline = Date.now() + 5000;
  while (!bEnded && !bError) {
    if (Date.now() > endDeadline) throw new Error("timed out waiting for B completion");
    await Bun.sleep(5);
  }
  if (bError) throw bError;
  fs.writeFileSync(path.join(syncDir, "orsib-b-capture"), Buffer.concat(bChunks));
  sockB.destroy();
}

async function waitBuffer(sockPromise, state, predicate, label, timeoutMs = 5000) {
  const deadline = Date.now() + timeoutMs;
  while (true) {
    if (state.error) throw state.error;
    if (state.ended) throw new Error(`connection ended before ${label}`);
    if (predicate(Buffer.concat(state.chunks))) return;
    if (Date.now() > deadline) throw new Error(`timed out waiting for ${label}`);
    await Bun.sleep(5);
    await new Promise((resolve) => setImmediate(resolve));
  }
}

async function runSibling() {
  const chatBody = fs.readFileSync(path.join(fixturesDir, "requests", "stream_true.json"));
  const reasonerBody = fs.readFileSync(
    path.join(fixturesDir, "requests", "stream_true_reasoner.json"),
  );
  const sockB = await connect();
  let bError = null;
  const bChunks = [];
  let bEnded = false;
  sockB.on("error", (error) => {
    bError = error;
  });
  sockB.on("data", (chunk) => bChunks.push(chunk));
  sockB.on("end", () => {
    bEnded = true;
  });
  sockB.write(requestBytes(chatBody));
  const firstDeadline = Date.now() + 5000;
  while (!firstChunkComplete(Buffer.concat(bChunks))) {
    if (bError) throw bError;
    if (Date.now() > firstDeadline) throw new Error("timed out waiting for B first chunk");
    await Bun.sleep(5);
  }
  fs.writeFileSync(path.join(syncDir, "peer-b-first-chunk"), "ready\n");

  const sockA = await connect();
  sockA.on("error", () => {});
  sockA.write(requestBytes(reasonerBody));
  await waitFile(path.join(syncDir, "sibling-a-request"), 5000);
  await resetAndWaitClose(sockA);
  fs.writeFileSync(path.join(syncDir, "peer-a-reset"), "reset\n");
  await Bun.sleep(100);
  fs.writeFileSync(path.join(syncDir, "sibling-a-head-release"), "release\n");

  await waitFile(path.join(syncDir, "sibling-b-release"), 10000);
  const endDeadline = Date.now() + 5000;
  while (!bEnded && !bError) {
    if (Date.now() > endDeadline) throw new Error("timed out waiting for B completion");
    await Bun.sleep(5);
  }
  if (bError) throw bError;
  fs.writeFileSync(path.join(syncDir, "peer-b-capture"), Buffer.concat(bChunks));
  sockB.destroy();
}

async function runCrossLaneCapacity() {
  const chatBody = fs.readFileSync(path.join(fixturesDir, "requests", "stream_true.json"));
  const reasonerBody = fs.readFileSync(
    path.join(fixturesDir, "requests", "stream_true_reasoner.json"),
  );
  const a = openTracked(reasonerBody);
  const sockA = await a.sock;
  await waitBuffer(a.sock, a.state, (buffer) => headEnd(buffer) >= 0, "A streaming head");
  sockA.pause();
  fs.writeFileSync(path.join(syncDir, "cl-peer-a-capture"), Buffer.concat(a.state.chunks));
  fs.writeFileSync(path.join(syncDir, "cl-peer-a-paused"), "paused\n");

  await waitFile(path.join(syncDir, "cl-b-start"), 10000);
  const b = openTracked(chatBody);
  const sockB = await b.sock;
  await waitBuffer(
    b.sock,
    b.state,
    firstChunkComplete,
    "B first chunk",
  );
  fs.writeFileSync(path.join(syncDir, "cl-peer-b-first-chunk"), "ready\n");

  await waitFile(path.join(syncDir, "cl-a-close"), 10000);
  await resetAndWaitClose(sockA);
  fs.writeFileSync(path.join(syncDir, "cl-peer-a-closed"), "closed\n");

  await waitFile(path.join(syncDir, "cl-b-release"), 10000);
  const endDeadline = Date.now() + 5000;
  while (!b.state.ended && !b.state.error) {
    if (Date.now() > endDeadline) throw new Error("timed out waiting for B completion");
    await Bun.sleep(5);
  }
  if (b.state.error) throw b.state.error;
  fs.writeFileSync(path.join(syncDir, "cl-peer-b-capture"), Buffer.concat(b.state.chunks));
  sockB.destroy();
}

async function runShutdownPending() {
  const chatBody = fs.readFileSync(path.join(fixturesDir, "requests", "stream_true.json"));
  const sock = await connect();
  sock.on("error", () => {});
  sock.write(requestBytes(chatBody));
  fs.writeFileSync(path.join(syncDir, "shutdown-pending-sent"), "sent\n");
  await waitFile(path.join(syncDir, "shutdown-pending-reset"), 10000);
  await resetAndWaitClose(sock);
  fs.writeFileSync(path.join(syncDir, "shutdown-pending-reset-done"), "done\n");
}

async function runShutdownDataCapacity() {
  const chatBody = fs.readFileSync(path.join(fixturesDir, "requests", "stream_true.json"));
  const reasonerBody = fs.readFileSync(
    path.join(fixturesDir, "requests", "stream_true_reasoner.json"),
  );
  const a = openTracked(reasonerBody);
  const sockA = await a.sock;
  await waitBuffer(a.sock, a.state, firstChunkComplete, "A first chunk");
  sockA.pause();
  fs.writeFileSync(path.join(syncDir, "cl-peer-a-capture"), Buffer.concat(a.state.chunks));
  fs.writeFileSync(path.join(syncDir, "cl-peer-a-paused"), "paused\n");

  await waitFile(path.join(syncDir, "cl-b-start"), 10000);
  const b = openTracked(chatBody);
  const sockB = await b.sock;
  await waitBuffer(b.sock, b.state, firstChunkComplete, "B first chunk");
  fs.writeFileSync(path.join(syncDir, "cl-peer-b-first-chunk"), "ready\n");

  await waitFile(path.join(syncDir, "cl-b-release"), 10000);
  const endDeadline = Date.now() + 10000;
  while (!b.state.ended && !b.state.error) {
    if (Date.now() > endDeadline) throw new Error("timed out waiting for B completion");
    await Bun.sleep(5);
  }
  if (b.state.error) throw b.state.error;
  fs.writeFileSync(path.join(syncDir, "cl-peer-b-capture"), Buffer.concat(b.state.chunks));
  sockB.destroy();
  fs.writeFileSync(path.join(syncDir, "sd-peer-b-done"), "done\n");

  await waitFile(path.join(syncDir, "sd-peer-release-a"), 15000);
  sockA.on("error", () => {});
  await resetAndWaitClose(sockA);
  fs.writeFileSync(path.join(syncDir, "sd-peer-a-closed"), "closed\n");
}

async function waitEnded(state, label, timeoutMs = 10000) {
  const deadline = Date.now() + timeoutMs;
  while (!state.ended && !state.error) {
    if (Date.now() > deadline) throw new Error(`timed out waiting for ${label}`);
    await Bun.sleep(5);
  }
  if (state.error) throw state.error;
}

async function runStallAfterChunk() {
  const chatBody = fs.readFileSync(path.join(fixturesDir, "requests", "stream_true.json"));
  const reasonerBody = fs.readFileSync(
    path.join(fixturesDir, "requests", "stream_true_reasoner.json"),
  );
  const a = openTracked(reasonerBody);
  const sockA = await a.sock;
  await waitBuffer(a.sock, a.state, firstChunkComplete, "A first chunk");
  fs.writeFileSync(path.join(syncDir, "sac-peer-a-prefix"), Buffer.concat(a.state.chunks));
  fs.writeFileSync(path.join(syncDir, "sac-peer-a-first-chunk"), "ready\n");

  await waitFile(path.join(syncDir, "sac-b-start"), 10000);
  const b = openTracked(chatBody);
  const sockB = await b.sock;
  await waitEnded(b.state, "B completion");
  fs.writeFileSync(path.join(syncDir, "sac-peer-b-capture"), Buffer.concat(b.state.chunks));
  fs.writeFileSync(path.join(syncDir, "sac-peer-b-complete"), "done\n");

  await waitEnded(a.state, "A completion");
  fs.writeFileSync(path.join(syncDir, "sac-peer-a-capture"), Buffer.concat(a.state.chunks));
  fs.writeFileSync(path.join(syncDir, "sac-peer-a-complete"), "done\n");
  sockA.destroy();
  sockB.destroy();
}

async function runStallWaitingHeaders() {
  const chatBody = fs.readFileSync(path.join(fixturesDir, "requests", "stream_true.json"));
  const reasonerBody = fs.readFileSync(
    path.join(fixturesDir, "requests", "stream_true_reasoner.json"),
  );
  const a = openTracked(reasonerBody);
  const sockA = await a.sock;
  await waitFile(path.join(syncDir, "swh-a-request"), 10000);
  fs.writeFileSync(path.join(syncDir, "swh-peer-a-prefix"), Buffer.concat(a.state.chunks));
  fs.writeFileSync(path.join(syncDir, "swh-peer-a-held"), "held\n");

  await waitFile(path.join(syncDir, "swh-b-start"), 10000);
  const b = openTracked(chatBody);
  const sockB = await b.sock;
  await waitEnded(b.state, "B completion");
  fs.writeFileSync(path.join(syncDir, "swh-peer-b-capture"), Buffer.concat(b.state.chunks));
  fs.writeFileSync(path.join(syncDir, "swh-peer-b-complete"), "done\n");

  await waitEnded(a.state, "A completion");
  fs.writeFileSync(path.join(syncDir, "swh-peer-a-capture"), Buffer.concat(a.state.chunks));
  fs.writeFileSync(path.join(syncDir, "swh-peer-a-complete"), "done\n");
  sockA.destroy();
  sockB.destroy();
}

async function runStallDownstreamWrites() {
  const chatBody = fs.readFileSync(path.join(fixturesDir, "requests", "stream_true.json"));
  const reasonerBody = fs.readFileSync(
    path.join(fixturesDir, "requests", "stream_true_reasoner.json"),
  );
  const a = openTracked(reasonerBody);
  const sockA = await a.sock;
  await waitBuffer(a.sock, a.state, (buffer) => headEnd(buffer) >= 0, "A streaming head");
  sockA.pause();
  fs.writeFileSync(path.join(syncDir, "sdw-peer-a-prefix"), Buffer.concat(a.state.chunks));
  fs.writeFileSync(path.join(syncDir, "sdw-peer-a-paused"), "paused\n");

  await waitFile(path.join(syncDir, "sdw-b-start"), 10000);
  const b = openTracked(chatBody);
  const sockB = await b.sock;
  await waitEnded(b.state, "B completion");
  fs.writeFileSync(path.join(syncDir, "sdw-peer-b-capture"), Buffer.concat(b.state.chunks));
  fs.writeFileSync(path.join(syncDir, "sdw-peer-b-complete"), "done\n");

  await waitFile(path.join(syncDir, "sdw-a-close"), 10000);
  sockA.on("error", () => {});
  await resetAndWaitClose(sockA);
  fs.writeFileSync(path.join(syncDir, "sdw-peer-a-closed"), "closed\n");
  sockB.destroy();
}

async function runStallCancelled() {
  const chatBody = fs.readFileSync(path.join(fixturesDir, "requests", "stream_true.json"));
  const reasonerBody = fs.readFileSync(
    path.join(fixturesDir, "requests", "stream_true_reasoner.json"),
  );
  const a = openTracked(reasonerBody);
  const sockA = await a.sock;
  await waitBuffer(a.sock, a.state, firstChunkComplete, "A first chunk");
  fs.writeFileSync(path.join(syncDir, "sca-peer-a-prefix"), Buffer.concat(a.state.chunks));
  fs.writeFileSync(path.join(syncDir, "sca-peer-a-first-chunk"), "ready\n");

  await waitFile(path.join(syncDir, "sca-b-start"), 10000);
  const b = openTracked(chatBody);
  const sockB = await b.sock;
  await waitEnded(b.state, "B completion");
  fs.writeFileSync(path.join(syncDir, "sca-peer-b-capture"), Buffer.concat(b.state.chunks));
  fs.writeFileSync(path.join(syncDir, "sca-peer-b-complete"), "done\n");

  await waitFile(path.join(syncDir, "sca-a-close"), 10000);
  sockA.on("error", () => {});
  await resetAndWaitClose(sockA);
  fs.writeFileSync(path.join(syncDir, "sca-peer-a-closed"), "closed\n");
  sockB.destroy();
}

async function runCancelQueuedData() {
  const chatBody = fs.readFileSync(path.join(fixturesDir, "requests", "stream_true.json"));
  const reasonerBody = fs.readFileSync(
    path.join(fixturesDir, "requests", "stream_true_reasoner.json"),
  );
  const a = openTracked(reasonerBody);
  const sockA = await a.sock;
  await waitBuffer(a.sock, a.state, firstChunkComplete, "A first chunk");
  sockA.pause();
  fs.writeFileSync(path.join(syncDir, "cq-peer-a-capture"), Buffer.concat(a.state.chunks));
  fs.writeFileSync(path.join(syncDir, "cq-peer-a-first-chunk"), "ready\n");

  await waitFile(path.join(syncDir, "cq-b-start"), 10000);
  const b = openTracked(chatBody);
  const sockB = await b.sock;
  await waitBuffer(b.sock, b.state, firstChunkComplete, "B first chunk");
  fs.writeFileSync(path.join(syncDir, "cq-peer-b-first-chunk"), "ready\n");

  await waitFile(path.join(syncDir, "cq-a-close"), 10000);
  await resetAndWaitClose(sockA);
  fs.writeFileSync(path.join(syncDir, "cq-peer-a-closed"), "closed\n");

  await waitFile(path.join(syncDir, "cq-b-release"), 10000);
  const endDeadline = Date.now() + 5000;
  while (!b.state.ended && !b.state.error) {
    if (Date.now() > endDeadline) throw new Error("timed out waiting for B completion");
    await Bun.sleep(5);
  }
  if (b.state.error) throw b.state.error;
  fs.writeFileSync(path.join(syncDir, "cq-peer-b-capture"), Buffer.concat(b.state.chunks));
  sockB.destroy();
}

try {
  if (mode === "sibling") await runSibling();
  else if (mode === "openai-sibling") await runOpenAISibling();
  else if (mode === "openai-responses-sibling") await runOpenAIResponsesSibling();
  else if (mode === "cross-lane-capacity") await runCrossLaneCapacity();
  else if (mode === "shutdown-pending") await runShutdownPending();
  else if (mode === "shutdown-data-capacity") await runShutdownDataCapacity();
  else if (mode === "stall-after-chunk") await runStallAfterChunk();
  else if (mode === "stall-waiting-headers") await runStallWaitingHeaders();
  else if (mode === "stall-downstream-writes") await runStallDownstreamWrites();
  else if (mode === "stall-cancelled") await runStallCancelled();
  else await runCancelQueuedData();
  process.exit(0);
} catch (error) {
  console.error(`stream-peer failed: ${error && error.stack ? error.stack : error}`);
  process.exit(1);
}
