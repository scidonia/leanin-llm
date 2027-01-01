// Loopback raw HTTP/1.1 streaming peer for the gateway sibling-isolation scenario.
//
// Usage: bun stream-peer.bun.js sibling <port> <fixturesDir> <syncDir>
//
// Opens connection B with the streaming chat request and waits until its first decoded SSE chunk
// arrives (proving B's producer claimed its handoff and parked on the upstream body gate), then
// opens connection A with the streaming reasoner request, resets A with RST once the stub records
// it, releases A's upstream head so the route attempts to write A's streaming head on the reset
// connection, and releases B's remaining body. B's complete raw response wire bytes are written to
// <syncDir>/peer-b-capture.
const fs = require("node:fs");
const net = require("node:net");
const path = require("node:path");

const [mode, portText, fixturesDir, syncDir] = process.argv.slice(2);
if (mode !== "sibling" || !portText || !fixturesDir || !syncDir) {
  console.error("usage: bun stream-peer.bun.js sibling <port> <fixturesDir> <syncDir>");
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

function requestBytes(body) {
  const head = [
    "POST /deepseek/v1/chat/completions HTTP/1.1",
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

try {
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
  process.exit(0);
} catch (error) {
  console.error(`stream-peer failed: ${error && error.stack ? error.stack : error}`);
  process.exit(1);
}
