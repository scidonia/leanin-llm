const fs = require("node:fs");
const net = require("node:net");

const [portText, readyPath, releasePath] = process.argv.slice(2);
if (!portText || !readyPath || !releasePath) {
  console.error("usage: bun peer-reset.bun.js <port> <ready-file> <release-file>");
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

try {
  const sock = await connect();
  sock.write("GET /stream HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n");
  await waitFile(readyPath);
  sock.resetAndDestroy();
  // Fault-injection coordination: let the kernel deliver the RST before the handler is
  // released to write the response head.
  await Bun.sleep(100);
  fs.writeFileSync(releasePath, "release");
  process.exit(0);
} catch (error) {
  console.error(`peer-reset failed: ${error && error.stack ? error.stack : error}`);
  process.exit(1);
}
