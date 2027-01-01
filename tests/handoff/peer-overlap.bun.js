const fs = require("node:fs");
const net = require("node:net");

const [
  portText,
  readyAPath,
  readyBPath,
  resetPath,
  releaseBPath,
  captureBPath,
] = process.argv.slice(2);
if (!portText || !readyAPath || !readyBPath || !resetPath || !releaseBPath || !captureBPath) {
  console.error(
    "usage: bun peer-overlap.bun.js <port> <ready-a> <ready-b> <reset-a> <release-b> <capture-b>",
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

async function resetAndWaitClose(sock) {
  await new Promise((resolve, reject) => {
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
  const sockA = await connect();
  sockA.write("GET /a HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n");
  await waitFile(readyAPath);

  const sockB = await connect();
  let bError = null;
  sockB.on("error", (error) => {
    bError = error;
  });
  sockB.write("GET /b HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n");
  await waitFile(readyBPath);

  await resetAndWaitClose(sockA);
  fs.writeFileSync(resetPath, "reset");

  // B stays open and parked at its release gate. The check opens that gate only after the shared
  // sweep has reaped both claims, then writes the release marker.
  await waitFile(releaseBPath);
  if (bError) throw bError;

  const capture = await new Promise((resolve, reject) => {
    const chunks = [];
    sockB.on("data", (chunk) => chunks.push(chunk));
    sockB.once("end", () => resolve(Buffer.concat(chunks)));
    sockB.once("error", reject);
    sockB.resume();
  });
  fs.writeFileSync(captureBPath, capture);
  sockB.destroy();
  process.exit(0);
} catch (error) {
  console.error(`peer-overlap failed: ${error && error.stack ? error.stack : error}`);
  process.exit(1);
}
