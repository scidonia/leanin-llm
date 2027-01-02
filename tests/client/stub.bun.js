// Scripted loopback TLS HTTP/1.1 stub for the client behavior suite.
//
// Usage: bun stub.bun.js <cert> <key> <portFile> <syncDir>
//
// The scenario name is read from <syncDir>/scenario. Every request is recorded in
// <syncDir>/stub.json and <syncDir>/stub.out (name=value lines), and its body bytes are written
// to <syncDir>/request-<n>.body. See tests/client/run.sh for the scenario expectations.
const fs = require("node:fs");
const path = require("node:path");
const tls = require("node:tls");

const [certPath, keyPath, portFile, syncDir] = process.argv.slice(2);
if (!certPath || !keyPath || !portFile || !syncDir) {
  console.error("usage: bun stub.bun.js <cert> <key> <portFile> <syncDir>");
  process.exit(2);
}

const scenario = fs.readFileSync(path.join(syncDir, "scenario"), "utf8").trim();
const fixturesDir = path.join(import.meta.dir, "fixtures");
const finiteResponse = fs.readFileSync(path.join(fixturesDir, "responses", "finite.json"));
const streamResponse = fs.readFileSync(path.join(fixturesDir, "responses", "stream_usage.sse"));
const errorResponse = fs.readFileSync(path.join(fixturesDir, "responses", "error.json"));
const finiteNoUsageResponse =
  fs.readFileSync(path.join(fixturesDir, "responses", "finite_no_usage.json"));
const finiteToolCallResponse =
  fs.readFileSync(path.join(fixturesDir, "responses", "finite_tool_call.json"));
const finiteErrorObjectResponse =
  fs.readFileSync(path.join(fixturesDir, "responses", "finite_error_object.json"));
const finiteEmptyObjectResponse =
  fs.readFileSync(path.join(fixturesDir, "responses", "finite_empty_object.json"));
const finiteInvalidResponse =
  fs.readFileSync(path.join(fixturesDir, "responses", "finite_invalid.json"));
const openaiFiniteResponse =
  fs.readFileSync(path.join(fixturesDir, "openai", "responses", "finite.json"));
const openaiStreamResponse =
  fs.readFileSync(path.join(fixturesDir, "openai", "responses", "stream_usage.sse"));
const openaiFiniteNoUsageResponse =
  fs.readFileSync(path.join(fixturesDir, "openai", "responses", "finite_no_usage.json"));
const openaiFiniteToolCallResponse =
  fs.readFileSync(path.join(fixturesDir, "openai", "responses", "finite_tool_call.json"));
const openaiFiniteErrorObjectResponse =
  fs.readFileSync(path.join(fixturesDir, "openai", "responses", "finite_error_object.json"));
const openaiFiniteEmptyObjectResponse =
  fs.readFileSync(path.join(fixturesDir, "openai", "responses", "finite_empty_object.json"));
const openaiFiniteInvalidResponse =
  fs.readFileSync(path.join(fixturesDir, "openai", "responses", "finite_invalid.json"));
const openaiErrorResponse =
  fs.readFileSync(path.join(fixturesDir, "openai", "responses", "error.json"));
const openaiStreamToolUsageResponse =
  fs.readFileSync(path.join(fixturesDir, "openai", "responses", "stream_tool_usage.sse"));
const openaiStreamErrorResponse =
  fs.readFileSync(path.join(fixturesDir, "openai", "responses", "stream_error.sse"));
const responsesFiniteResponse =
  fs.readFileSync(path.join(fixturesDir, "openai_responses", "responses", "finite.json"));
const responsesFiniteNoUsageResponse =
  fs.readFileSync(path.join(fixturesDir, "openai_responses", "responses", "finite_no_usage.json"));
const responsesFiniteToolCallResponse =
  fs.readFileSync(path.join(fixturesDir, "openai_responses", "responses", "finite_tool_call.json"));
const responsesFiniteErrorObjectResponse =
  fs.readFileSync(path.join(fixturesDir, "openai_responses", "responses", "finite_error_object.json"));
const responsesFiniteEmptyObjectResponse =
  fs.readFileSync(path.join(fixturesDir, "openai_responses", "responses", "finite_empty_object.json"));
const responsesFiniteInvalidResponse =
  fs.readFileSync(path.join(fixturesDir, "openai_responses", "responses", "finite_invalid.json"));
const responsesErrorResponse =
  fs.readFileSync(path.join(fixturesDir, "openai_responses", "responses", "error.json"));
const responsesStreamUsageResponse =
  fs.readFileSync(path.join(fixturesDir, "openai_responses", "responses", "stream_usage.sse"));
const responsesStreamToolUsageResponse =
  fs.readFileSync(path.join(fixturesDir, "openai_responses", "responses", "stream_tool_usage.sse"));
const responsesStreamErrorResponse =
  fs.readFileSync(path.join(fixturesDir, "openai_responses", "responses", "stream_error.sse"));
const responsesStreamNoTerminalResponse =
  fs.readFileSync(path.join(fixturesDir, "openai_responses", "responses", "stream_no_terminal.sse"));
const responsesStreamObservationCapResponse =
  fs.readFileSync(path.join(fixturesDir, "openai_responses", "responses", "stream_observation_cap.sse"));
const responsesStreamPendingLimitResponse =
  fs.readFileSync(path.join(fixturesDir, "openai_responses", "responses", "stream_pending_limit.sse"));

const pendingLimit = 160;
const streamUsageEvent =
  'data: {"model":"deepseek-chat","choices":[],"usage":{"prompt_tokens":11,"completion_tokens":7,"total_tokens":18}}\n\n';
const streamExactPending = "data: " + "x".repeat(pendingLimit - 6);
const streamCrossingChunk = streamExactPending + "ZZ";

const state = {
  scenario,
  port: null,
  connection_count: 0,
  request_count: 0,
  tls_handshake_failures: 0,
  peer_closed: false,
  closed_requests: [],
  socket_end_calls: 0,
  head_sent: false,
  bytes_after_close: 0,
  requests: [],
};

function writeReports() {
  const out = [
    `scenario=${state.scenario}`,
    `port=${state.port ?? 0}`,
    `connection_count=${state.connection_count}`,
    `request_count=${state.request_count}`,
    `tls_handshake_failures=${state.tls_handshake_failures}`,
    `peer_closed=${state.peer_closed}`,
    `socket_end_calls=${state.socket_end_calls}`,
    `head_sent=${state.head_sent}`,
    `bytes_after_close=${state.bytes_after_close}`,
  ];
  for (const request of state.requests) {
    const headerNames = request.headers.map(([name]) => name).join(",");
    const headerValues = {};
    for (const [name, value] of request.headers) {
      const key = name.toLowerCase();
      if (!(key in headerValues)) headerValues[key] = value;
    }
    const authorizationCount = request.headers.filter(
      ([name]) => name.toLowerCase() === "authorization",
    ).length;
    out.push(`request_${request.number}_method=${request.method}`);
    out.push(`request_${request.number}_path=${request.path}`);
    out.push(`request_${request.number}_header_names=${headerNames}`);
    out.push(`request_${request.number}_header_count=${request.headers.length}`);
    out.push(`request_${request.number}_authorization_count=${authorizationCount}`);
    out.push(`request_${request.number}_authorization=${headerValues.authorization ?? "none"}`);
    out.push(`request_${request.number}_accept=${headerValues.accept ?? "none"}`);
    out.push(`request_${request.number}_host=${headerValues.host ?? "none"}`);
    out.push(`request_${request.number}_content_length=${headerValues["content-length"] ?? "none"}`);
    out.push(`request_${request.number}_body_size=${request.bodySize}`);
    out.push(`request_${request.number}_body_file=request-${request.number}.body`);
    out.push(
      `request_${request.number}_peer_closed=${state.closed_requests.includes(request.number)}`,
    );
  }
  fs.writeFileSync(path.join(syncDir, "stub.out"), out.join("\n") + "\n");
  fs.writeFileSync(
    path.join(syncDir, "stub.json"),
    JSON.stringify(state, null, 2) + "\n",
  );
}

function parseHead(headText) {
  const lines = headText.split("\r\n");
  const [method, requestPath] = lines[0].split(" ");
  const headers = [];
  for (let i = 1; i < lines.length; i += 1) {
    const line = lines[i];
    if (!line) continue;
    const colon = line.indexOf(":");
    if (colon < 0) continue;
    const name = line.slice(0, colon);
    const value = line.slice(colon + 1).replace(/^[ \t]+/, "");
    headers.push([name, value]);
  }
  return { method, path: requestPath, headers };
}

function writeSocket(socket, data) {
  if (socket.destroyed || !socket.writable) {
    const length = Buffer.isBuffer(data) ? data.length : Buffer.byteLength(data);
    state.bytes_after_close += length;
    return false;
  }
  return socket.write(data);
}

function statusText(status) {
  if (status === 200) return "OK";
  if (status === 302) return "Found";
  if (status === 503) return "Service Unavailable";
  return "Status";
}

function endSocket(socket) {
  state.socket_end_calls += 1;
  socket.end();
}

function sendResponse(socket, status, extraHeaders, contentType, body) {
  let head = `HTTP/1.1 ${status} ${statusText(status)}\r\n`;
  if (contentType) head += `Content-Type: ${contentType}\r\n`;
  head += `Content-Length: ${body.length}\r\n`;
  for (const [name, value] of extraHeaders) {
    head += `${name}: ${value}\r\n`;
  }
  head += "Connection: close\r\n\r\n";
  writeSocket(socket, head);
  writeSocket(socket, body);
  endSocket(socket);
}

function sendSimple(socket, status, contentType, body) {
  sendResponse(socket, status, [], contentType, body);
}

function chunkFrame(bytes) {
  if (bytes.length === 0) return Buffer.alloc(0);
  return Buffer.concat([
    Buffer.from(`${bytes.length.toString(16)}\r\n`, "ascii"),
    bytes,
    Buffer.from("\r\n", "ascii"),
  ]);
}

function sendChunkedHead(socket) {
  const head =
    "HTTP/1.1 200 OK\r\n" +
    "Content-Type: text/event-stream\r\n" +
    "Transfer-Encoding: chunked\r\n" +
    "Connection: close\r\n\r\n";
  writeSocket(socket, head);
  state.head_sent = true;
  writeReports();
}

function writeBodyChunk(socket, text) {
  writeSocket(socket, chunkFrame(Buffer.from(text, "utf8")));
}

async function waitForSync(syncDir, name, attempts = 1000) {
  const file = path.join(syncDir, name);
  for (let i = 0; i < attempts; i += 1) {
    if (fs.existsSync(file)) return true;
    await Bun.sleep(5);
  }
  return false;
}

function sendHeadAndChunk(socket, response = streamResponse) {
  const head =
    "HTTP/1.1 200 OK\r\n" +
    "Content-Type: text/event-stream\r\n" +
    "Transfer-Encoding: chunked\r\n" +
    "Connection: close\r\n\r\n";
  writeSocket(socket, head);
  const lineEnd = response.indexOf("\n\n");
  const firstEnd = lineEnd >= 0 ? lineEnd + 2 : response.length;
  writeSocket(socket, chunkFrame(response.subarray(0, firstEnd)));
  state.head_sent = true;
  writeReports();
}

async function sendStream(socket, response = streamResponse) {
  const head =
    "HTTP/1.1 200 OK\r\n" +
    "Content-Type: text/event-stream\r\n" +
    "Transfer-Encoding: chunked\r\n" +
    "Connection: close\r\n\r\n";
  writeSocket(socket, head);
  state.head_sent = true;
  writeReports();
  const length = response.length;
  const utf8Needle = Buffer.from("✓", "utf8");
  let firstSplit = response.indexOf(utf8Needle);
  firstSplit = firstSplit >= 0 ? firstSplit + 1 : Math.floor(length / 2);
  let secondSplit = response.indexOf("\n\n");
  secondSplit = secondSplit >= 0 ? secondSplit + 1 : Math.floor((firstSplit + length) / 2);
  if (!(firstSplit > 0 && firstSplit < length)) firstSplit = Math.min(1, length);
  if (!(secondSplit > firstSplit && secondSplit <= length)) {
    secondSplit = Math.min(length, firstSplit + 1);
  }
  const cuts = [0, firstSplit, secondSplit, length];
  for (let i = 0; i + 1 < cuts.length; i += 1) {
    const start = cuts[i];
    const end = cuts[i + 1];
    if (end > start) {
      writeSocket(socket, chunkFrame(response.subarray(start, end)));
      await Bun.sleep(5);
    }
  }
  writeSocket(socket, "0\r\n\r\n");
  endSocket(socket);
}

function handleRequest(socket, request) {
  state.request_count += 1;
  const number = state.request_count;
  socket.requestNumber = number;
  const bodyFile = `request-${number}.body`;
  fs.writeFileSync(path.join(syncDir, bodyFile), request.body);
  const record = {
    number,
    method: request.method,
    path: request.path,
    headers: request.headers,
    bodySize: request.body.length,
    bodyFile,
  };
  state.requests.push(record);
  writeReports();

  if (scenario === "openai-responses-finite") {
    sendSimple(socket, 200, "application/json", responsesFiniteResponse);
    return;
  }
  if (scenario === "openai-responses-stream") {
    sendStream(socket, responsesStreamUsageResponse).catch(() => socket.destroy());
    return;
  }
  const responsesFiniteResponses = {
    "openai-responses-finite-no-usage": [200, responsesFiniteNoUsageResponse],
    "openai-responses-finite-tool-call-no-text": [200, responsesFiniteToolCallResponse],
    "openai-responses-finite-error-object": [200, responsesFiniteErrorObjectResponse],
    "openai-responses-finite-malformed-empty": [200, responsesFiniteEmptyObjectResponse],
    "openai-responses-finite-malformed-invalid": [200, responsesFiniteInvalidResponse],
    "openai-responses-finite-non-200-error": [503, responsesFiniteErrorObjectResponse],
  };
  if (scenario in responsesFiniteResponses) {
    const [status, body] = responsesFiniteResponses[scenario];
    sendSimple(socket, status, "application/json", body);
    return;
  }
  if (scenario === "openai-responses-stream-tool-usage") {
    sendStream(socket, responsesStreamToolUsageResponse).catch(() => socket.destroy());
    return;
  }
  if (scenario === "openai-responses-stream-error") {
    sendStream(socket, responsesStreamErrorResponse).catch(() => socket.destroy());
    return;
  }
  if (scenario === "openai-responses-stream-no-terminal") {
    sendStream(socket, responsesStreamNoTerminalResponse).catch(() => socket.destroy());
    return;
  }
  if (scenario === "openai-responses-stream-observation-cap") {
    sendStream(socket, responsesStreamObservationCapResponse).catch(() => socket.destroy());
    return;
  }
  if (scenario === "openai-responses-stream-pending-limit") {
    sendChunkedHead(socket);
    writeSocket(socket, chunkFrame(responsesStreamPendingLimitResponse));
    writeReports();
    return;
  }
  if (scenario === "openai-responses-tls-unknown-ca" ||
    scenario === "openai-responses-tls-wrong-host") {
    return;
  }
  if (scenario === "openai-responses-cancel-opening") {
    return;
  }
  if (scenario === "openai-responses-deadline-race") {
    if (number === 1) return;
    sendSimple(socket, 200, "application/json", responsesFiniteResponse);
    return;
  }
  if (scenario === "openai-responses-one-post") {
    if (number === 1) {
      sendSimple(socket, 503, "application/json", responsesErrorResponse);
    } else {
      const location = `http://127.0.0.1:${state.port}/redirected`;
      sendResponse(socket, 302, [["Location", location]], "application/json",
        responsesErrorResponse);
    }
    return;
  }
  if (
    scenario === "openai-responses-cancel-pending-head" ||
    scenario === "openai-responses-early-scope-exit" ||
    scenario === "openai-responses-cleanup-once"
  ) {
    sendHeadAndChunk(socket, responsesStreamUsageResponse);
    return;
  }
  if (scenario === "openai-finite") {
    sendSimple(socket, 200, "application/json", openaiFiniteResponse);
    return;
  }
  if (scenario === "openai-stream") {
    sendStream(socket, openaiStreamResponse).catch(() => socket.destroy());
    return;
  }
  const openaiFiniteResponses = {
    "openai-finite-no-usage": [200, openaiFiniteNoUsageResponse],
    "openai-finite-tool-call-no-text": [200, openaiFiniteToolCallResponse],
    "openai-finite-error-object": [200, openaiFiniteErrorObjectResponse],
    "openai-finite-malformed-empty": [200, openaiFiniteEmptyObjectResponse],
    "openai-finite-malformed-invalid": [200, openaiFiniteInvalidResponse],
    "openai-finite-non-200-error": [503, openaiFiniteErrorObjectResponse],
  };
  if (scenario in openaiFiniteResponses) {
    const [status, body] = openaiFiniteResponses[scenario];
    sendSimple(socket, status, "application/json", body);
    return;
  }
  if (scenario === "openai-stream-tool-usage") {
    sendStream(socket, openaiStreamToolUsageResponse).catch(() => socket.destroy());
    return;
  }
  if (scenario === "openai-stream-error") {
    sendStream(socket, openaiStreamErrorResponse).catch(() => socket.destroy());
    return;
  }
  if (scenario === "openai-tls-unknown-ca" || scenario === "openai-tls-wrong-host") {
    return;
  }
  if (scenario === "openai-cancel-opening") {
    return;
  }
  if (scenario === "openai-deadline-race") {
    if (number === 1) return;
    sendSimple(socket, 200, "application/json", openaiFiniteResponse);
    return;
  }
  if (scenario === "openai-one-post") {
    if (number === 1) {
      sendSimple(socket, 503, "application/json", openaiErrorResponse);
    } else {
      const location = `http://127.0.0.1:${state.port}/redirected`;
      sendResponse(socket, 302, [["Location", location]], "application/json",
        openaiErrorResponse);
    }
    return;
  }
  if (
    scenario === "openai-cancel-pending-head" ||
    scenario === "openai-early-scope-exit" ||
    scenario === "openai-cleanup-once"
  ) {
    sendHeadAndChunk(socket, openaiStreamResponse);
    return;
  }
  if (scenario === "stream-pair") {
    if (number === 1) {
      sendSimple(socket, 200, "application/json", finiteResponse);
    } else {
      sendStream(socket).catch(() => socket.destroy());
    }
    return;
  }
  if (scenario === "finite-no-usage") {
    sendSimple(socket, 200, "application/json", finiteNoUsageResponse);
    return;
  }
  if (scenario === "finite-tool-call-no-text") {
    sendSimple(socket, 200, "application/json", finiteToolCallResponse);
    return;
  }
  if (scenario === "finite-error-object") {
    sendSimple(socket, 200, "application/json", finiteErrorObjectResponse);
    return;
  }
  if (scenario === "finite-malformed-empty") {
    sendSimple(socket, 200, "application/json", finiteEmptyObjectResponse);
    return;
  }
  if (scenario === "finite-malformed-invalid") {
    sendSimple(socket, 200, "application/json", finiteInvalidResponse);
    return;
  }
  if (scenario === "finite-non-200-error") {
    sendSimple(socket, 503, "application/json", finiteErrorObjectResponse);
    return;
  }
  if (scenario === "stream-pending-limit-exact-plus-one") {
    sendChunkedHead(socket);
    writeBodyChunk(socket, streamUsageEvent);
    writeBodyChunk(socket, streamExactPending);
    (async () => {
      if (!(await waitForSync(syncDir, "breach"))) return;
      writeBodyChunk(socket, "y");
      writeReports();
    })().catch(() => socket.destroy());
    return;
  }
  if (scenario === "stream-pending-limit-crossing-chunk") {
    sendChunkedHead(socket);
    writeBodyChunk(socket, streamUsageEvent);
    if (number === 1) {
      (async () => {
        if (!(await waitForSync(syncDir, "cross1"))) return;
        writeBodyChunk(socket, streamCrossingChunk);
        writeReports();
      })().catch(() => socket.destroy());
    } else {
      (async () => {
        if (!(await waitForSync(syncDir, "cross2a"))) return;
        writeBodyChunk(socket, streamExactPending);
        writeReports();
        if (!(await waitForSync(syncDir, "cross2b"))) return;
        writeBodyChunk(socket, "Z");
        writeReports();
      })().catch(() => socket.destroy());
    }
    return;
  }
  if (scenario === "stream-observation-pending-limit") {
    sendChunkedHead(socket);
    const payload = Buffer.from("data: 1234567", "utf8");
    if (number === 2) {
      writeSocket(socket, chunkFrame(payload.subarray(0, 8)));
      writeReports();
      (async () => {
        if (!(await waitForSync(syncDir, "observe-split"))) return;
        writeSocket(socket, chunkFrame(payload.subarray(8)));
        writeReports();
      })().catch(() => socket.destroy());
    } else {
      writeSocket(socket, chunkFrame(payload));
      writeReports();
    }
    return;
  }
  if (scenario === "stream-observation-cap") {
    sendStream(socket).catch(() => socket.destroy());
    return;
  }
  if (scenario === "one-post") {
    if (number === 1) {
      sendSimple(socket, 503, "application/json", errorResponse);
    } else {
      const location = `http://127.0.0.1:${state.port}/redirected`;
      sendResponse(socket, 302, [["Location", location]], "application/json", errorResponse);
    }
    return;
  }
  if (scenario === "tls-unknown-ca" || scenario === "tls-wrong-host") {
    return;
  }
  if (scenario === "cancel-opening") {
    return;
  }
  if (scenario === "deadline-race") {
    if (number === 1) return;
    sendSimple(socket, 200, "application/json", finiteResponse);
    return;
  }
  if (
    scenario === "cancel-pending-head" ||
    scenario === "early-scope-exit" ||
    scenario === "cleanup-once"
  ) {
    sendHeadAndChunk(socket);
    return;
  }
  sendSimple(socket, 200, "application/json", finiteResponse);
}

function onConnection(socket) {
  state.connection_count += 1;
  socket.requestNumber = null;
  writeReports();
  socket.setNoDelay(true);
  let buffer = Buffer.alloc(0);
  let handled = false;

  socket.on("data", (chunk) => {
    if (handled) return;
    buffer = Buffer.concat([buffer, chunk]);
    const headerEnd = buffer.indexOf("\r\n\r\n");
    if (headerEnd < 0) return;
    const headText = buffer.subarray(0, headerEnd).toString("latin1");
    const parsed = parseHead(headText);
    let contentLength = 0;
    for (const [name, value] of parsed.headers) {
      if (name.toLowerCase() === "content-length") {
        contentLength = Number.parseInt(value.trim(), 10) || 0;
      }
    }
    const bodyStart = headerEnd + 4;
    if (buffer.length < bodyStart + contentLength) return;
    const body = Buffer.from(buffer.subarray(bodyStart, bodyStart + contentLength));
    handled = true;
    handleRequest(socket, {
      method: parsed.method,
      path: parsed.path,
      headers: parsed.headers,
      body,
    });
  });

  const markClosed = () => {
    state.peer_closed = true;
    const number = socket.requestNumber;
    if (number !== null && !state.closed_requests.includes(number)) {
      state.closed_requests.push(number);
    }
    writeReports();
  };
  socket.on("close", markClosed);
  socket.on("error", markClosed);
}

const server = tls.createServer(
  {
    cert: fs.readFileSync(certPath),
    key: fs.readFileSync(keyPath),
    minVersion: "TLSv1.2",
  },
  onConnection,
);

server.on("tlsClientError", () => {
  state.tls_handshake_failures += 1;
  writeReports();
});

server.on("error", (error) => {
  fs.writeFileSync(path.join(syncDir, "stub.error"), String(error && error.stack ? error.stack : error));
  process.exit(1);
});

server.listen(0, "127.0.0.1", () => {
  state.port = server.address().port;
  writeReports();
  const temporary = portFile + ".tmp";
  fs.writeFileSync(temporary, `${state.port}\n`);
  fs.renameSync(temporary, portFile);
});
