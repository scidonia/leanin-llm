// Scripted loopback TLS HTTP/1.1 upstream stub for the gateway behavior suite.
//
// Usage: bun upstream-stub.bun.js <cert> <key> <portFile> <syncDir>
//
// The scenario for each request is read from <syncDir>/upstream-scenario (default "success").
// Every request is recorded in <syncDir>/stub.out (name=value lines), its body bytes are written
// to <syncDir>/request-<n>.body, and the full JSON record is written to <syncDir>/stub.json.
// No request reaches any non-loopback address; certificates are generated at runtime outside the
// repository by tests/gateway/run.sh.
const fs = require("node:fs");
const path = require("node:path");
const tls = require("node:tls");

const [certPath, keyPath, portFile, syncDir] = process.argv.slice(2);
if (!certPath || !keyPath || !portFile || !syncDir) {
  console.error("usage: bun upstream-stub.bun.js <cert> <key> <portFile> <syncDir>");
  process.exit(2);
}

const fixturesDir = path.join(import.meta.dir, "fixtures");
const successResponse = fs.readFileSync(path.join(fixturesDir, "responses", "success.json"));
const providerErrorResponse = fs.readFileSync(
  path.join(fixturesDir, "responses", "provider_error.json"),
);
const typeOnlyErrorResponse = fs.readFileSync(
  path.join(fixturesDir, "responses", "provider_error_type_only.json"),
);
const badCodeErrorResponse = fs.readFileSync(
  path.join(fixturesDir, "responses", "provider_error_bad_code.json"),
);
const longCodeErrorResponse = fs.readFileSync(
  path.join(fixturesDir, "responses", "provider_error_long_code.json"),
);
const malformedResponse = fs.readFileSync(path.join(fixturesDir, "responses", "malformed.json"));
const openaiSuccessResponse = fs.readFileSync(
  path.join(fixturesDir, "responses", "openai_success.json"),
);
const openaiProviderErrorResponse = fs.readFileSync(
  path.join(fixturesDir, "responses", "openai_provider_error.json"),
);
const openaiTypeOnlyErrorResponse = fs.readFileSync(
  path.join(fixturesDir, "responses", "openai_provider_error_type_only.json"),
);
const openaiBadCodeErrorResponse = fs.readFileSync(
  path.join(fixturesDir, "responses", "openai_provider_error_bad_code.json"),
);
const openaiLongCodeErrorResponse = fs.readFileSync(
  path.join(fixturesDir, "responses", "openai_provider_error_long_code.json"),
);
const streamSuccessSse = fs.readFileSync(
  path.join(fixturesDir, "responses", "stream_success.sse"),
);
const streamToolFragmentsSse = fs.readFileSync(
  path.join(fixturesDir, "responses", "stream_tool_fragments.sse"),
);
const streamLimitPendingSse = fs.readFileSync(
  path.join(fixturesDir, "responses", "stream_limit_pending.sse"),
);
const streamLimitSiblingSse = fs.readFileSync(
  path.join(fixturesDir, "responses", "stream_limit_sibling.sse"),
);
const streamHoldSse = fs.readFileSync(path.join(fixturesDir, "responses", "stream_hold.sse"));
const streamUsageSse = fs.readFileSync(path.join(fixturesDir, "responses", "stream_usage.sse"));
const streamLimitObservationSse = fs.readFileSync(
  path.join(fixturesDir, "responses", "stream_limit_observation.sse"),
);
const streamNoCompletionSse = fs.readFileSync(
  path.join(fixturesDir, "responses", "stream_no_completion.sse"),
);
const streamObservationSiblingSse = fs.readFileSync(
  path.join(fixturesDir, "responses", "stream_observation_sibling.sse"),
);
const openaiStreamSuccessSse = fs.readFileSync(
  path.join(fixturesDir, "responses", "openai_stream_success.sse"),
);
const openaiStreamToolUsageSse = fs.readFileSync(
  path.join(fixturesDir, "responses", "openai_stream_tool_usage.sse"),
);
const openaiStreamNoCompletionSse = fs.readFileSync(
  path.join(fixturesDir, "responses", "openai_stream_no_completion.sse"),
);
const openaiStreamLimitPendingSse = fs.readFileSync(
  path.join(fixturesDir, "responses", "openai_stream_limit_pending.sse"),
);
const openaiStreamHoldSse = fs.readFileSync(
  path.join(fixturesDir, "responses", "openai_stream_hold.sse"),
);
const openaiResponsesFinite = fs.readFileSync(
  path.join(fixturesDir, "responses", "openai_responses_finite.json"),
);
const openaiResponsesFiniteNoUsage = fs.readFileSync(
  path.join(fixturesDir, "responses", "openai_responses_finite_no_usage.json"),
);
const openaiResponsesFiniteToolCall = fs.readFileSync(
  path.join(fixturesDir, "responses", "openai_responses_finite_tool_call.json"),
);
const openaiResponsesProviderError = fs.readFileSync(
  path.join(fixturesDir, "responses", "openai_responses_provider_error.json"),
);
const openaiResponsesTypeOnlyError = fs.readFileSync(
  path.join(fixturesDir, "responses", "openai_responses_provider_error_type_only.json"),
);
const openaiResponsesBadCodeError = fs.readFileSync(
  path.join(fixturesDir, "responses", "openai_responses_provider_error_bad_code.json"),
);
const openaiResponsesLongCodeError = fs.readFileSync(
  path.join(fixturesDir, "responses", "openai_responses_provider_error_long_code.json"),
);
const openaiResponsesMalformed = fs.readFileSync(
  path.join(fixturesDir, "responses", "openai_responses_malformed.json"),
);
const openaiResponsesStreamSuccessSse = fs.readFileSync(
  path.join(fixturesDir, "responses", "openai_responses_stream_success.sse"),
);
const openaiResponsesStreamToolUsageSse = fs.readFileSync(
  path.join(fixturesDir, "responses", "openai_responses_stream_tool_usage.sse"),
);
const openaiResponsesStreamErrorSse = fs.readFileSync(
  path.join(fixturesDir, "responses", "openai_responses_stream_error.sse"),
);
const openaiResponsesStreamFailedSse = fs.readFileSync(
  path.join(fixturesDir, "responses", "openai_responses_stream_failed.sse"),
);
const openaiResponsesStreamIncompleteSse = fs.readFileSync(
  path.join(fixturesDir, "responses", "openai_responses_stream_incomplete.sse"),
);
const openaiResponsesStreamNoTerminalSse = fs.readFileSync(
  path.join(fixturesDir, "responses", "openai_responses_stream_no_terminal.sse"),
);
const openaiResponsesStreamLimitPendingSse = fs.readFileSync(
  path.join(fixturesDir, "responses", "openai_responses_stream_limit_pending.sse"),
);
const openaiResponsesStreamObservationLimitSse = fs.readFileSync(
  path.join(fixturesDir, "responses", "openai_responses_stream_observation_limit.sse"),
);
const openaiResponsesStreamHoldSse = fs.readFileSync(
  path.join(fixturesDir, "responses", "openai_responses_stream_hold.sse"),
);

const state = {
  scenario: "success",
  port: null,
  connection_count: 0,
  request_count: 0,
  tls_handshake_failures: 0,
  peer_closed_count: 0,
  requests: [],
};

function currentScenario() {
  try {
    return fs.readFileSync(path.join(syncDir, "upstream-scenario"), "utf8").trim() || "success";
  } catch (_) {
    return "success";
  }
}

function writeReports() {
  const out = [
    `port=${state.port ?? 0}`,
    `connection_count=${state.connection_count}`,
    `request_count=${state.request_count}`,
    `tls_handshake_failures=${state.tls_handshake_failures}`,
    `peer_closed_count=${state.peer_closed_count}`,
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
    out.push(`request_${request.number}_scenario=${request.scenario}`);
    out.push(`request_${request.number}_method=${request.method}`);
    out.push(`request_${request.number}_path=${request.path}`);
    out.push(`request_${request.number}_header_names=${headerNames}`);
    out.push(`request_${request.number}_header_count=${request.headers.length}`);
    out.push(`request_${request.number}_authorization_count=${authorizationCount}`);
    out.push(`request_${request.number}_authorization=${headerValues.authorization ?? "none"}`);
    out.push(`request_${request.number}_accept=${headerValues.accept ?? "none"}`);
    out.push(`request_${request.number}_host=${headerValues.host ?? "none"}`);
    out.push(`request_${request.number}_content_type=${headerValues["content-type"] ?? "none"}`);
    out.push(
      `request_${request.number}_content_length=${headerValues["content-length"] ?? "none"}`,
    );
    out.push(`request_${request.number}_body_size=${request.bodySize}`);
    out.push(`request_${request.number}_body_file=request-${request.number}.body`);
    out.push(`request_${request.number}_peer_closed=${request.peerClosed}`);
    out.push(`request_${request.number}_stub_ended=${request.stubEnded}`);
  }
  fs.writeFileSync(path.join(syncDir, "stub.out"), out.join("\n") + "\n");
  fs.writeFileSync(path.join(syncDir, "stub.json"), JSON.stringify(state, null, 2) + "\n");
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

function statusText(status) {
  if (status === 200) return "OK";
  if (status === 400) return "Bad Request";
  if (status === 401) return "Unauthorized";
  if (status === 403) return "Forbidden";
  if (status === 422) return "Unprocessable Entity";
  if (status === 429) return "Too Many Requests";
  if (status === 500) return "Internal Server Error";
  if (status === 503) return "Service Unavailable";
  return "Status";
}

function markStubEnded(socket) {
  if (socket.requestRecord) socket.requestRecord.stubEnded = true;
}

function endSocket(socket) {
  markStubEnded(socket);
  socket.end();
}

function markPeerClosedIfStubOpen(socket) {
  const record = socket.requestRecord;
  if (record && !record.stubEnded && !record.peerClosed) {
    record.peerClosed = true;
    state.peer_closed_count += 1;
  }
}

function sendResponse(socket, status, extraHeaders, contentType, body) {
  let head = `HTTP/1.1 ${status} ${statusText(status)}\r\n`;
  if (contentType) head += `Content-Type: ${contentType}\r\n`;
  head += `Content-Length: ${body.length}\r\n`;
  for (const [name, value] of extraHeaders) {
    head += `${name}: ${value}\r\n`;
  }
  head += "Connection: close\r\n\r\n";
  if (!socket.destroyed && socket.writable) {
    socket.write(head);
    socket.write(body);
  }
  endSocket(socket);
}

function sendStreamHead(socket, extraHeaders = [], contentType = "text/event-stream") {
  if (socket.destroyed || !socket.writable) return false;
  let head = "HTTP/1.1 200 OK\r\n";
  head += `Content-Type: ${contentType}\r\n`;
  head += "Transfer-Encoding: chunked\r\n";
  for (const [name, value] of extraHeaders) {
    head += `${name}: ${value}\r\n`;
  }
  head += "Connection: close\r\n\r\n";
  socket.write(head);
  return true;
}

function writeStreamChunk(socket, bytes) {
  if (socket.destroyed || !socket.writable) return false;
  if (!bytes || bytes.length === 0) return true;
  socket.write(`${bytes.length.toString(16)}\r\n`);
  socket.write(bytes);
  socket.write("\r\n");
  return true;
}

function endStreamChunks(socket) {
  if (socket.destroyed || !socket.writable) return;
  socket.write("0\r\n\r\n");
  endSocket(socket);
}

function* chunkSlices(bytes, sizes) {
  let offset = 0;
  let index = 0;
  while (offset < bytes.length) {
    const size = sizes[index % sizes.length];
    const end = Math.min(bytes.length, offset + size);
    yield bytes.subarray(offset, end);
    offset = end;
    index += 1;
  }
}

function sendStreamFixture(socket, fixture, extraHeaders, sizes, completion) {
  if (!sendStreamHead(socket, extraHeaders)) {
    if (completion) completion();
    return;
  }
  for (const slice of chunkSlices(fixture, sizes)) {
    writeStreamChunk(socket, slice);
  }
  endStreamChunks(socket);
  if (completion) completion();
}

const firstStreamEvent = (() => {
  const end = streamSuccessSse.indexOf("\n\n");
  return end >= 0 ? streamSuccessSse.subarray(0, end + 2) : streamSuccessSse;
})();
const burstEvent = Buffer.from(
  'data: {"id":"chatcmpl-syn-queued","object":"chat.completion.chunk","created":1700000199,"model":"deepseek-chat","choices":[{"index":0,"delta":{"content":"queued synthetic body data"},"finish_reason":null}]}\n\n',
  "utf8",
);

function makeBurstChunk(targetSize = 32768) {
  const count = Math.max(1, Math.floor(targetSize / burstEvent.length));
  const parts = [];
  for (let i = 0; i < count; i += 1) parts.push(burstEvent);
  return Buffer.concat(parts);
}

// Write synthetic SSE chunks through the response socket until Node reports a configured backlog
// above the kernel's send buffer, or the total cap is reached, then leave the socket open. The
// signal file records whether backpressure was reached, the observed backlog, and bytes written.
async function sendBackpressureBurst(socket, signalName, options = {}) {
  const targetBacklog = options.targetBacklog ?? 4 * 1024 * 1024;
  const maxTotal = options.maxTotal ?? 64 * 1024 * 1024;
  const chunk = makeBurstChunk(options.chunkSize ?? 32768);
  let written = 0;
  try {
    while (written < maxTotal && !socket.destroyed) {
      if (!writeStreamChunk(socket, chunk)) break;
      written += chunk.length;
      if (socket.writableLength >= targetBacklog) break;
      if (written % (chunk.length * 8) === 0) await Bun.sleep(0);
    }
  } catch (_) {
    socket.destroy();
  }
  const backlog = socket.writableLength;
  const reached = backlog >= targetBacklog;
  fs.writeFileSync(
    path.join(syncDir, signalName),
    `reached=${reached}\nbacklog=${backlog}\nwritten=${written}\n`,
  );
}

function forbiddenHeaders() {
  return [
    ["Set-Cookie", "session=synthetic-cookie-value"],
    ["Location", "https://evil.example.test/redirected"],
    ["WWW-Authenticate", 'Bearer realm="synthetic"'],
    ["X-Powered-By", "synthetic-upstream"],
    ["X-Upstream-Route", "synthetic-route-marker"],
  ];
}

async function waitForFile(name, attempts = 1000) {
  const file = path.join(syncDir, name);
  for (let i = 0; i < attempts; i += 1) {
    if (fs.existsSync(file)) return true;
    await Bun.sleep(5);
  }
  return false;
}

function waitSocketClose(socket, timeoutMs = 8000) {
  return new Promise((resolve) => {
    if (socket.destroyed) {
      resolve();
      return;
    }
    let settled = false;
    const finish = () => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      socket.off("close", finish);
      socket.off("error", finish);
      resolve();
    };
    const timer = setTimeout(finish, timeoutMs);
    socket.on("close", finish);
    socket.on("error", finish);
  });
}

async function waitFileOrClose(name, socket, attempts = 2000) {
  const file = path.join(syncDir, name);
  for (let i = 0; i < attempts; i += 1) {
    if (fs.existsSync(file)) return true;
    if (socket.destroyed) return false;
    await Bun.sleep(5);
  }
  return false;
}

function oversizedBody() {
  return Buffer.from(`{"id":"oversized-synthetic","payload":"${"x".repeat(6000)}"}`, "utf8");
}

function handleRequest(socket, request) {
  state.request_count += 1;
  const number = state.request_count;
  const scenario = currentScenario();
  const bodyFile = `request-${number}.body`;
  fs.writeFileSync(path.join(syncDir, bodyFile), request.body);
  state.scenario = scenario;
  const record = {
    number,
    scenario,
    method: request.method,
    path: request.path,
    headers: request.headers,
    bodySize: request.body.length,
    bodyFile,
    peerClosed: false,
    stubEnded: false,
  };
  state.requests.push(record);
  socket.requestRecord = record;
  writeReports();

  if (scenario === "openai-success") {
    sendResponse(socket, 200, [], "application/json", openaiSuccessResponse);
    return;
  }
  if (scenario === "openai-provider-error") {
    sendResponse(socket, 200, [], "application/json", openaiProviderErrorResponse);
    return;
  }
  if (scenario === "openai-status-400") {
    sendResponse(socket, 400, [], "application/json", openaiProviderErrorResponse);
    return;
  }
  if (scenario === "openai-status-422") {
    sendResponse(socket, 422, [], "application/json", openaiProviderErrorResponse);
    return;
  }
  if (scenario === "openai-status-422-type-only") {
    sendResponse(socket, 422, [], "application/json", openaiTypeOnlyErrorResponse);
    return;
  }
  if (scenario === "openai-status-400-unsafe-code") {
    sendResponse(socket, 400, [], "application/json", openaiBadCodeErrorResponse);
    return;
  }
  if (scenario === "openai-status-429") {
    sendResponse(socket, 429, [], "application/json", openaiProviderErrorResponse);
    return;
  }
  if (scenario === "openai-status-429-retry") {
    sendResponse(
      socket,
      429,
      [["X-Request-Id", "synthetic-openai-request-id-429"], ["Retry-After", "120"]],
      "application/json",
      openaiProviderErrorResponse,
    );
    return;
  }
  if (scenario === "openai-status-429-retry-invalid") {
    sendResponse(
      socket,
      429,
      [["Retry-After", "soon"]],
      "application/json",
      openaiProviderErrorResponse,
    );
    return;
  }
  if (scenario === "openai-status-429-retry-oversized") {
    sendResponse(
      socket,
      429,
      [["Retry-After", "9".repeat(100)]],
      "application/json",
      openaiProviderErrorResponse,
    );
    return;
  }
  if (scenario === "openai-status-500") {
    sendResponse(socket, 500, [], "application/json", openaiProviderErrorResponse);
    return;
  }
  if (scenario === "openai-status-500-long-code") {
    sendResponse(socket, 500, [], "application/json", openaiLongCodeErrorResponse);
    return;
  }
  if (scenario === "openai-status-500-retry") {
    sendResponse(
      socket,
      500,
      [["Retry-After", "120"]],
      "application/json",
      openaiProviderErrorResponse,
    );
    return;
  }
  if (scenario === "openai-status-503") {
    sendResponse(socket, 503, [], "application/json", openaiProviderErrorResponse);
    return;
  }
  if (scenario === "openai-status-503-retry-date") {
    sendResponse(
      socket,
      503,
      [
        ["X-Request-Id", "synthetic-openai-request-id-503"],
        ["Retry-After", "Wed, 21 Oct 2026 07:28:00 GMT"],
      ],
      "application/json",
      openaiProviderErrorResponse,
    );
    return;
  }
  if (scenario === "openai-status-401") {
    sendResponse(socket, 401, [], "application/json", openaiProviderErrorResponse);
    return;
  }
  if (scenario === "openai-status-403") {
    sendResponse(socket, 403, [], "application/json", openaiProviderErrorResponse);
    return;
  }
  if (scenario === "openai-stream-success") {
    sendStreamFixture(
      socket,
      openaiStreamSuccessSse,
      [
        ...forbiddenHeaders(),
        ["X-Request-Id", "synthetic-openai-request-id-stream"],
        ["Retry-After", "120"],
      ],
      [openaiStreamSuccessSse.length],
    );
    return;
  }
  if (scenario === "openai-stream-tool-fragments") {
    sendStreamFixture(
      socket,
      openaiStreamToolUsageSse,
      [...forbiddenHeaders()],
      [1, 3, 5, 11, 17, 31, 47, 13, 29, 7, 97],
    );
    return;
  }
  if (scenario === "openai-stream-no-completion") {
    sendStreamFixture(
      socket,
      openaiStreamNoCompletionSse,
      [],
      [openaiStreamNoCompletionSse.length],
    );
    return;
  }
  if (scenario === "openai-stream-limit-single") {
    if (!sendStreamHead(socket, [], "text/event-stream")) return;
    writeStreamChunk(socket, openaiStreamLimitPendingSse);
    (async () => {
      await waitSocketClose(socket, 8000);
    })();
    return;
  }
  if (scenario === "openai-stream-limit-crossing") {
    if (!sendStreamHead(socket, [], "text/event-stream")) return;
    const prefix = openaiStreamLimitPendingSse.subarray(
      0,
      openaiStreamLimitPendingSse.length - 1,
    );
    const offending = openaiStreamLimitPendingSse.subarray(
      openaiStreamLimitPendingSse.length - 1,
    );
    writeStreamChunk(socket, prefix);
    (async () => {
      try {
        const released = await waitFileOrClose(
          "openai-limit-crossing-release",
          socket,
          2000,
        );
        if (!released || socket.destroyed) return;
        writeStreamChunk(socket, offending);
        await waitSocketClose(socket, 8000);
      } catch (_) {
        socket.destroy();
      }
    })();
    return;
  }
  if (scenario === "openai-stream-non-sse-error") {
    sendResponse(socket, 200, [], "application/json", openaiSuccessResponse);
    return;
  }
  if (scenario === "openai-stream-malformed-head") {
    if (!socket.destroyed && socket.writable) {
      socket.write("not-an-http-response\r\n\r\n");
    }
    endSocket(socket);
    return;
  }
  if (scenario === "openai-stream-slow-head") {
    setTimeout(() => {
      try {
        sendStreamFixture(socket, openaiStreamSuccessSse, [], [openaiStreamSuccessSse.length]);
      } catch (_) {
        socket.destroy();
      }
    }, 5000);
    return;
  }
  if (scenario === "openai-deadline") {
    setTimeout(() => {
      try {
        sendResponse(socket, 200, [], "application/json", openaiSuccessResponse);
      } catch (_) {
        socket.destroy();
      }
    }, 5000);
    return;
  }
  if (scenario === "openai-stream-hold") {
    if (!sendStreamHead(socket, [], "text/event-stream")) return;
    writeStreamChunk(socket, openaiStreamHoldSse);
    (async () => {
      await waitSocketClose(socket, 8000);
    })();
    return;
  }
  if (scenario === "openai-stream-late-claim") {
    if (!sendStreamHead(socket, [], "text/event-stream")) return;
    (async () => {
      await waitSocketClose(socket, 8000);
    })();
    return;
  }
  if (scenario === "openai-stream-sibling") {
    const bodyText = request.body.toString("utf8");
    if (bodyText.includes("sibling request")) {
      fs.writeFileSync(path.join(syncDir, "osib-a-request"), "a\n");
      (async () => {
        try {
          const released = await waitForFile("osib-a-head-release", 4000);
          if (!released) {
            socket.destroy();
            return;
          }
          sendStreamHead(socket, [], "text/event-stream");
        } catch (_) {
          socket.destroy();
        }
      })();
      return;
    }
    (async () => {
      try {
        if (!sendStreamHead(
          socket,
          [
            ...forbiddenHeaders(),
            ["X-Request-Id", "synthetic-openai-request-id-sibling"],
          ],
          "text/event-stream",
        )) return;
        const split = Math.max(1, Math.floor(openaiStreamSuccessSse.length / 2));
        writeStreamChunk(socket, openaiStreamSuccessSse.subarray(0, split));
        fs.writeFileSync(path.join(syncDir, "osib-b-first-chunk-sent"), "b\n");
        const released = await waitForFile("osib-b-release", 8000);
        if (!released || socket.destroyed) {
          socket.destroy();
          return;
        }
        writeStreamChunk(socket, openaiStreamSuccessSse.subarray(split));
        endStreamChunks(socket);
      } catch (_) {
        socket.destroy();
      }
    })();
    return;
  }
  if (scenario === "openai-shutdown-phases") {
    const role = (() => {
      try {
        return fs.readFileSync(path.join(syncDir, "openai-shutdown-role"), "utf8").trim();
      } catch (_) {
        return "";
      }
    })();
    if (role === "finite") {
      fs.writeFileSync(path.join(syncDir, "openai-shutdown-finite-request"), "finite\n");
      (async () => {
        try {
          const released = await waitFileOrClose("openai-release-finite", socket, 6000);
          if (!released || socket.destroyed) return;
          sendResponse(socket, 200, [], "application/json", openaiSuccessResponse);
        } catch (_) {
          socket.destroy();
        }
      })();
      return;
    }
    if (role === "claimed") {
      fs.writeFileSync(path.join(syncDir, "openai-shutdown-claimed-request"), "claimed\n");
      if (!sendStreamHead(socket, [], "text/event-stream")) return;
      writeStreamChunk(socket, openaiStreamHoldSse);
      fs.writeFileSync(
        path.join(syncDir, "openai-shutdown-claimed-first-chunk-sent"),
        "sent\n",
      );
      (async () => {
        try {
          await waitSocketClose(socket, 8000);
        } catch (_) {
          socket.destroy();
        }
      })();
      return;
    }
    sendResponse(socket, 200, [], "application/json", openaiSuccessResponse);
    return;
  }
  if (scenario === "openai-slow-success") {
    (async () => {
      try {
        const released = await waitForFile("openai-capacity-release", 4000);
        if (released) sendResponse(socket, 200, [], "application/json", openaiSuccessResponse);
        else sendResponse(socket, 503, [], "application/json", openaiProviderErrorResponse);
      } catch (_) {
        socket.destroy();
      }
    })();
    return;
  }
  if (scenario === "openai-malformed") {
    sendResponse(socket, 200, [], "application/json", malformedResponse);
    return;
  }
  if (scenario === "openai-responses-success") {
    sendResponse(socket, 200, [], "application/json", openaiResponsesFinite);
    return;
  }
  if (scenario === "openai-responses-no-usage") {
    sendResponse(socket, 200, [], "application/json", openaiResponsesFiniteNoUsage);
    return;
  }
  if (scenario === "openai-responses-tool-call") {
    sendResponse(socket, 200, [], "application/json", openaiResponsesFiniteToolCall);
    return;
  }
  if (scenario === "openai-responses-provider-error") {
    sendResponse(socket, 200, [], "application/json", openaiResponsesProviderError);
    return;
  }
  if (scenario === "openai-responses-status-400") {
    sendResponse(socket, 400, [], "application/json", openaiResponsesProviderError);
    return;
  }
  if (scenario === "openai-responses-status-422") {
    sendResponse(socket, 422, [], "application/json", openaiResponsesProviderError);
    return;
  }
  if (scenario === "openai-responses-status-422-type-only") {
    sendResponse(socket, 422, [], "application/json", openaiResponsesTypeOnlyError);
    return;
  }
  if (scenario === "openai-responses-status-400-unsafe-code") {
    sendResponse(socket, 400, [], "application/json", openaiResponsesBadCodeError);
    return;
  }
  if (scenario === "openai-responses-status-429") {
    sendResponse(socket, 429, [], "application/json", openaiResponsesProviderError);
    return;
  }
  if (scenario === "openai-responses-status-429-retry") {
    sendResponse(
      socket,
      429,
      [["X-Request-Id", "synthetic-responses-request-id-429"], ["Retry-After", "120"]],
      "application/json",
      openaiResponsesProviderError,
    );
    return;
  }
  if (scenario === "openai-responses-status-429-retry-invalid") {
    sendResponse(
      socket,
      429,
      [["Retry-After", "soon"]],
      "application/json",
      openaiResponsesProviderError,
    );
    return;
  }
  if (scenario === "openai-responses-status-429-retry-oversized") {
    sendResponse(
      socket,
      429,
      [["Retry-After", "9".repeat(100)]],
      "application/json",
      openaiResponsesProviderError,
    );
    return;
  }
  if (scenario === "openai-responses-status-500") {
    sendResponse(socket, 500, [], "application/json", openaiResponsesProviderError);
    return;
  }
  if (scenario === "openai-responses-status-500-long-code") {
    sendResponse(socket, 500, [], "application/json", openaiResponsesLongCodeError);
    return;
  }
  if (scenario === "openai-responses-status-500-retry") {
    sendResponse(
      socket,
      500,
      [["Retry-After", "120"]],
      "application/json",
      openaiResponsesProviderError,
    );
    return;
  }
  if (scenario === "openai-responses-status-503") {
    sendResponse(socket, 503, [], "application/json", openaiResponsesProviderError);
    return;
  }
  if (scenario === "openai-responses-status-503-retry-date") {
    sendResponse(
      socket,
      503,
      [
        ["X-Request-Id", "synthetic-responses-request-id-503"],
        ["Retry-After", "Wed, 21 Oct 2026 07:28:00 GMT"],
      ],
      "application/json",
      openaiResponsesProviderError,
    );
    return;
  }
  if (scenario === "openai-responses-status-401") {
    sendResponse(socket, 401, [], "application/json", openaiResponsesProviderError);
    return;
  }
  if (scenario === "openai-responses-status-403") {
    sendResponse(socket, 403, [], "application/json", openaiResponsesProviderError);
    return;
  }
  if (scenario === "openai-responses-malformed") {
    sendResponse(socket, 200, [], "application/json", openaiResponsesMalformed);
    return;
  }
  if (scenario === "openai-responses-stream-success") {
    sendStreamFixture(
      socket,
      openaiResponsesStreamSuccessSse,
      [
        ...forbiddenHeaders(),
        ["X-Request-Id", "synthetic-responses-request-id-stream"],
        ["Retry-After", "120"],
      ],
      [openaiResponsesStreamSuccessSse.length],
    );
    return;
  }
  if (scenario === "openai-responses-stream-observation-limit") {
    sendStreamFixture(
      socket,
      openaiResponsesStreamObservationLimitSse,
      [
        ...forbiddenHeaders(),
        ["X-Request-Id", "synthetic-responses-request-id-stream"],
        ["Retry-After", "120"],
      ],
      [openaiResponsesStreamObservationLimitSse.length],
    );
    return;
  }
  if (scenario === "openai-responses-stream-tool-fragments") {
    sendStreamFixture(
      socket,
      openaiResponsesStreamToolUsageSse,
      [...forbiddenHeaders()],
      [1, 3, 5, 11, 17, 31, 47, 13, 29, 7, 97],
    );
    return;
  }
  if (scenario === "openai-responses-stream-error") {
    sendStreamFixture(
      socket,
      openaiResponsesStreamErrorSse,
      [...forbiddenHeaders()],
      [openaiResponsesStreamErrorSse.length],
    );
    return;
  }
  if (scenario === "openai-responses-stream-failed") {
    sendStreamFixture(
      socket,
      openaiResponsesStreamFailedSse,
      [...forbiddenHeaders()],
      [openaiResponsesStreamFailedSse.length],
    );
    return;
  }
  if (scenario === "openai-responses-stream-incomplete") {
    sendStreamFixture(
      socket,
      openaiResponsesStreamIncompleteSse,
      [...forbiddenHeaders()],
      [openaiResponsesStreamIncompleteSse.length],
    );
    return;
  }
  if (scenario === "openai-responses-stream-no-completion") {
    sendStreamFixture(
      socket,
      openaiResponsesStreamNoTerminalSse,
      [],
      [openaiResponsesStreamNoTerminalSse.length],
    );
    return;
  }
  if (scenario === "openai-responses-stream-limit-single") {
    if (!sendStreamHead(socket, [], "text/event-stream")) return;
    writeStreamChunk(socket, openaiResponsesStreamLimitPendingSse);
    (async () => {
      await waitSocketClose(socket, 8000);
    })();
    return;
  }
  if (scenario === "openai-responses-stream-limit-crossing") {
    if (!sendStreamHead(socket, [], "text/event-stream")) return;
    const prefix = openaiResponsesStreamLimitPendingSse.subarray(
      0,
      openaiResponsesStreamLimitPendingSse.length - 1,
    );
    const offending = openaiResponsesStreamLimitPendingSse.subarray(
      openaiResponsesStreamLimitPendingSse.length - 1,
    );
    writeStreamChunk(socket, prefix);
    (async () => {
      try {
        const released = await waitFileOrClose(
          "openai-responses-limit-crossing-release",
          socket,
          2000,
        );
        if (!released || socket.destroyed) return;
        writeStreamChunk(socket, offending);
        await waitSocketClose(socket, 8000);
      } catch (_) {
        socket.destroy();
      }
    })();
    return;
  }
  if (scenario === "openai-responses-stream-non-sse-error") {
    sendResponse(socket, 200, [], "application/json", openaiResponsesFinite);
    return;
  }
  if (scenario === "openai-responses-stream-malformed-head") {
    if (!socket.destroyed && socket.writable) {
      socket.write("not-an-http-response\r\n\r\n");
    }
    endSocket(socket);
    return;
  }
  if (scenario === "openai-responses-stream-slow-head") {
    setTimeout(() => {
      try {
        sendStreamFixture(
          socket,
          openaiResponsesStreamSuccessSse,
          [],
          [openaiResponsesStreamSuccessSse.length],
        );
      } catch (_) {
        socket.destroy();
      }
    }, 5000);
    return;
  }
  if (scenario === "openai-responses-deadline") {
    setTimeout(() => {
      try {
        sendResponse(socket, 200, [], "application/json", openaiResponsesFinite);
      } catch (_) {
        socket.destroy();
      }
    }, 5000);
    return;
  }
  if (scenario === "openai-responses-stream-hold") {
    if (!sendStreamHead(socket, [], "text/event-stream")) return;
    writeStreamChunk(socket, openaiResponsesStreamHoldSse);
    (async () => {
      await waitSocketClose(socket, 8000);
    })();
    return;
  }
  if (scenario === "openai-responses-stream-late-claim") {
    if (!sendStreamHead(socket, [], "text/event-stream")) return;
    (async () => {
      await waitSocketClose(socket, 8000);
    })();
    return;
  }
  if (scenario === "openai-responses-stream-sibling") {
    const bodyText = request.body.toString("utf8");
    if (bodyText.includes("sibling request")) {
      fs.writeFileSync(path.join(syncDir, "orsib-a-request"), "a\n");
      (async () => {
        try {
          const released = await waitForFile("orsib-a-head-release", 4000);
          if (!released) {
            socket.destroy();
            return;
          }
          sendStreamHead(socket, [], "text/event-stream");
        } catch (_) {
          socket.destroy();
        }
      })();
      return;
    }
    (async () => {
      try {
        if (!sendStreamHead(
          socket,
          [
            ...forbiddenHeaders(),
            ["X-Request-Id", "synthetic-responses-request-id-sibling"],
          ],
          "text/event-stream",
        )) return;
        const split = Math.max(1, Math.floor(openaiResponsesStreamSuccessSse.length / 2));
        writeStreamChunk(socket, openaiResponsesStreamSuccessSse.subarray(0, split));
        fs.writeFileSync(path.join(syncDir, "orsib-b-first-chunk-sent"), "b\n");
        const released = await waitForFile("orsib-b-release", 8000);
        if (!released || socket.destroyed) {
          socket.destroy();
          return;
        }
        writeStreamChunk(socket, openaiResponsesStreamSuccessSse.subarray(split));
        endStreamChunks(socket);
      } catch (_) {
        socket.destroy();
      }
    })();
    return;
  }
  if (scenario === "openai-responses-shutdown-phases") {
    const role = (() => {
      try {
        return fs.readFileSync(path.join(syncDir, "openai-responses-shutdown-role"), "utf8")
          .trim();
      } catch (_) {
        return "";
      }
    })();
    if (role === "finite") {
      fs.writeFileSync(syncDir + "/openai-responses-shutdown-finite-request", "finite\n");
      (async () => {
        try {
          const released = await waitFileOrClose(
            "openai-responses-release-finite",
            socket,
            6000,
          );
          if (!released || socket.destroyed) return;
          sendResponse(socket, 200, [], "application/json", openaiResponsesFinite);
        } catch (_) {
          socket.destroy();
        }
      })();
      return;
    }
    if (role === "claimed") {
      fs.writeFileSync(syncDir + "/openai-responses-shutdown-claimed-request", "claimed\n");
      if (!sendStreamHead(socket, [], "text/event-stream")) return;
      writeStreamChunk(socket, openaiResponsesStreamHoldSse);
      fs.writeFileSync(
        path.join(syncDir, "openai-responses-shutdown-claimed-first-chunk-sent"),
        "sent\n",
      );
      (async () => {
        try {
          await waitSocketClose(socket, 8000);
        } catch (_) {
          socket.destroy();
        }
      })();
      return;
    }
    sendResponse(socket, 200, [], "application/json", openaiResponsesFinite);
    return;
  }
  if (scenario === "openai-responses-slow-success") {
    (async () => {
      try {
        const released = await waitForFile("openai-responses-capacity-release", 4000);
        if (released) sendResponse(socket, 200, [], "application/json", openaiResponsesFinite);
        else sendResponse(socket, 503, [], "application/json", openaiResponsesProviderError);
      } catch (_) {
        socket.destroy();
      }
    })();
    return;
  }
  if (scenario === "provider-error") {
    sendResponse(socket, 200, [], "application/json", providerErrorResponse);
    return;
  }
  if (scenario === "status-400") {
    sendResponse(socket, 400, [], "application/json", providerErrorResponse);
    return;
  }
  if (scenario === "status-422") {
    sendResponse(socket, 422, [], "application/json", providerErrorResponse);
    return;
  }
  if (scenario === "status-422-type-only") {
    sendResponse(socket, 422, [], "application/json", typeOnlyErrorResponse);
    return;
  }
  if (scenario === "status-400-unsafe-code") {
    sendResponse(socket, 400, [], "application/json", badCodeErrorResponse);
    return;
  }
  if (scenario === "status-429") {
    sendResponse(socket, 429, [], "application/json", providerErrorResponse);
    return;
  }
  if (scenario === "status-429-retry") {
    sendResponse(
      socket,
      429,
      [["X-Request-Id", "synthetic-request-id-429"], ["Retry-After", "120"]],
      "application/json",
      providerErrorResponse,
    );
    return;
  }
  if (scenario === "status-429-retry-invalid") {
    sendResponse(
      socket,
      429,
      [["Retry-After", "soon"]],
      "application/json",
      providerErrorResponse,
    );
    return;
  }
  if (scenario === "status-429-retry-oversized") {
    sendResponse(
      socket,
      429,
      [["Retry-After", "9".repeat(100)]],
      "application/json",
      providerErrorResponse,
    );
    return;
  }
  if (scenario === "status-500") {
    sendResponse(socket, 500, [], "application/json", providerErrorResponse);
    return;
  }
  if (scenario === "status-500-long-code") {
    sendResponse(socket, 500, [], "application/json", longCodeErrorResponse);
    return;
  }
  if (scenario === "status-500-retry") {
    sendResponse(
      socket,
      500,
      [["Retry-After", "120"]],
      "application/json",
      providerErrorResponse,
    );
    return;
  }
  if (scenario === "status-503") {
    sendResponse(socket, 503, [], "application/json", providerErrorResponse);
    return;
  }
  if (scenario === "status-503-retry-date") {
    sendResponse(
      socket,
      503,
      [
        ["X-Request-Id", "synthetic-request-id-503"],
        ["Retry-After", "Wed, 21 Oct 2026 07:28:00 GMT"],
      ],
      "application/json",
      providerErrorResponse,
    );
    return;
  }
  if (scenario === "status-401") {
    sendResponse(socket, 401, [], "application/json", providerErrorResponse);
    return;
  }
  if (scenario === "status-403") {
    sendResponse(socket, 403, [], "application/json", providerErrorResponse);
    return;
  }
  if (scenario === "headers-x-request-id-valid") {
    sendResponse(
      socket,
      200,
      [
        ...forbiddenHeaders(),
        ["X-Request-Id", "synthetic-request-id-200"],
        ["Retry-After", "120"],
      ],
      "application/json",
      successResponse,
    );
    return;
  }
  if (scenario === "headers-x-request-id-invalid") {
    sendResponse(
      socket,
      200,
      [["X-Request-Id", "synthetic request id"]],
      "application/json",
      successResponse,
    );
    return;
  }
  if (scenario === "headers-x-request-id-oversized") {
    sendResponse(
      socket,
      200,
      [["X-Request-Id", "x".repeat(200)]],
      "application/json",
      successResponse,
    );
    return;
  }
  if (scenario === "malformed") {
    sendResponse(socket, 200, [], "application/json", malformedResponse);
    return;
  }
  if (scenario === "oversized") {
    sendResponse(socket, 200, [], "application/json", oversizedBody());
    return;
  }
  if (scenario === "no-content-type") {
    sendResponse(socket, 200, [], null, successResponse);
    return;
  }
  if (scenario === "deadline") {
    setTimeout(() => {
      try {
        sendResponse(socket, 200, [], "application/json", successResponse);
      } catch (_) {
        socket.destroy();
      }
    }, 5000);
    return;
  }
  if (scenario === "stream-success") {
    sendStreamFixture(
      socket,
      streamSuccessSse,
      [
        ...forbiddenHeaders(),
        ["X-Request-Id", "synthetic-request-id-stream"],
        ["Retry-After", "120"],
      ],
      [streamSuccessSse.length],
    );
    return;
  }
  if (scenario === "stream-tool-fragments") {
    sendStreamFixture(
      socket,
      streamToolFragmentsSse,
      [...forbiddenHeaders()],
      [1, 3, 5, 11, 17, 31, 47, 13, 29, 7, 97],
    );
    return;
  }
  if (scenario === "stream-non-sse-error") {
    sendResponse(socket, 200, [], "application/json", providerErrorResponse);
    return;
  }
  if (scenario === "stream-malformed-head") {
    if (!socket.destroyed && socket.writable) {
      socket.write("not-an-http-response\r\n\r\n");
    }
    endSocket(socket);
    return;
  }
  if (scenario === "stream-slow-head") {
    setTimeout(() => {
      try {
        sendStreamFixture(socket, streamSuccessSse, [], [streamSuccessSse.length]);
      } catch (_) {
        socket.destroy();
      }
    }, 5000);
    return;
  }
  if (scenario === "stream-late-claim") {
    sendStreamHead(socket, [], "text/event-stream");
    return;
  }
  if (scenario === "stream-limit-single") {
    if (!sendStreamHead(socket, [], "text/event-stream")) return;
    writeStreamChunk(socket, streamLimitPendingSse);
    (async () => {
      await waitSocketClose(socket, 8000);
    })();
    return;
  }
  if (scenario === "stream-limit-crossing") {
    if (!sendStreamHead(socket, [], "text/event-stream")) return;
    const prefix = streamLimitPendingSse.subarray(0, streamLimitPendingSse.length - 1);
    const offending = streamLimitPendingSse.subarray(streamLimitPendingSse.length - 1);
    writeStreamChunk(socket, prefix);
    (async () => {
      try {
        const released = await waitFileOrClose("limit-crossing-release", socket, 2000);
        if (!released || socket.destroyed) return;
        writeStreamChunk(socket, offending);
        await waitSocketClose(socket, 8000);
      } catch (_) {
        socket.destroy();
      }
    })();
    return;
  }
  if (scenario === "stream-limit-sibling") {
    sendStreamFixture(
      socket,
      streamLimitSiblingSse,
      [
        ...forbiddenHeaders(),
        ["X-Request-Id", "synthetic-request-id-limit-sibling"],
      ],
      [streamLimitSiblingSse.length],
    );
    return;
  }
  if (scenario === "stream-observation-pending-single" ||
      scenario === "stream-observation-pending-tie") {
    if (!sendStreamHead(socket, [], "text/event-stream")) return;
    writeStreamChunk(socket, streamLimitObservationSse);
    (async () => {
      await waitSocketClose(socket, 8000);
    })();
    return;
  }
  if (scenario === "stream-observation-pending-split") {
    if (!sendStreamHead(socket, [], "text/event-stream")) return;
    writeStreamChunk(socket, streamLimitObservationSse.subarray(0, 8));
    (async () => {
      try {
        const released = await waitForFile("observe-pending-split-release", 4000);
        if (!released || socket.destroyed) return;
        writeStreamChunk(socket, streamLimitObservationSse.subarray(8));
        await waitSocketClose(socket, 8000);
      } catch (_) {
        socket.destroy();
      }
    })();
    return;
  }
  if (scenario === "stream-observation-eof-unverified") {
    sendStreamFixture(
      socket,
      streamNoCompletionSse,
      [],
      [streamNoCompletionSse.length],
    );
    return;
  }
  if (scenario === "stream-observation-pending-sibling") {
    sendStreamFixture(
      socket,
      streamObservationSiblingSse,
      [["X-Request-Id", "synthetic-request-id-observation-sibling"]],
      [streamObservationSiblingSse.length],
    );
    return;
  }
  if (scenario === "stream-hold") {
    if (!sendStreamHead(socket, [], "text/event-stream")) return;
    writeStreamChunk(socket, streamHoldSse);
    (async () => {
      await waitSocketClose(socket, 8000);
    })();
    return;
  }
  if (scenario === "stream-stall-body") {
    if (!sendStreamHead(socket, [], "text/event-stream")) return;
    writeStreamChunk(socket, streamHoldSse);
    (async () => {
      await waitSocketClose(socket, 8000);
    })();
    return;
  }
  if (scenario === "stream-delivery-distinction") {
    if (!sendStreamHead(socket, [], "text/event-stream")) return;
    writeStreamChunk(socket, streamUsageSse);
    fs.writeFileSync(path.join(syncDir, "delivery-chunks-sent"), "sent\n");
    (async () => {
      try {
        const released = await waitForFile("delivery-upstream-end-release", 4000);
        if (!released || socket.destroyed) return;
        endStreamChunks(socket);
      } catch (_) {
        socket.destroy();
      }
    })();
    return;
  }
  if (scenario === "stream-delayed-complete") {
    if (!sendStreamHead(socket, [], "text/event-stream")) return;
    (async () => {
      try {
        await Bun.sleep(140);
        if (socket.destroyed || !socket.writable) return;
        writeStreamChunk(socket, streamSuccessSse);
        endStreamChunks(socket);
      } catch (_) {
        socket.destroy();
      }
    })();
    return;
  }
  if (scenario === "stream-cross-lane-capacity") {
    const bodyText = request.body.toString("utf8");
    if (bodyText.includes("deepseek-reasoner")) {
      fs.writeFileSync(path.join(syncDir, "cl-a-request"), "a\n");
      (async () => {
        try {
          if (!sendStreamHead(socket, [], "text/event-stream")) return;
          writeStreamChunk(socket, firstStreamEvent);
          fs.writeFileSync(path.join(syncDir, "cl-a-first-chunk-sent"), "a\n");
          await sendBackpressureBurst(socket, "cl-upstream-backpressured");
        } catch (_) {
          socket.destroy();
        }
      })();
      return;
    }
    fs.writeFileSync(path.join(syncDir, "cl-b-request"), "b\n");
    (async () => {
      try {
        if (!sendStreamHead(
          socket,
          [
            ...forbiddenHeaders(),
            ["X-Request-Id", "synthetic-request-id-cl-b"],
          ],
          "text/event-stream",
        )) return;
        const split = Math.max(1, Math.floor(streamSuccessSse.length / 2));
        writeStreamChunk(socket, streamSuccessSse.subarray(0, split));
        fs.writeFileSync(path.join(syncDir, "cl-b-first-chunk-sent"), "b\n");
        const released = await waitForFile("cl-b-release", 15000);
        if (!released || socket.destroyed) {
          socket.destroy();
          return;
        }
        writeStreamChunk(socket, streamSuccessSse.subarray(split));
        endStreamChunks(socket);
      } catch (_) {
        socket.destroy();
      }
    })();
    return;
  }
  if (scenario === "stream-cancel-queued") {
    const bodyText = request.body.toString("utf8");
    if (bodyText.includes("deepseek-reasoner")) {
      fs.writeFileSync(path.join(syncDir, "cq-a-request"), "a\n");
      (async () => {
        try {
          if (!sendStreamHead(socket, [], "text/event-stream")) return;
          writeStreamChunk(socket, firstStreamEvent);
          fs.writeFileSync(path.join(syncDir, "cq-a-first-chunk-sent"), "a\n");
          await sendBackpressureBurst(socket, "cq-a-body-queued");
        } catch (_) {
          socket.destroy();
        }
      })();
      return;
    }
    fs.writeFileSync(path.join(syncDir, "cq-b-request"), "b\n");
    (async () => {
      try {
        if (!sendStreamHead(
          socket,
          [
            ...forbiddenHeaders(),
            ["X-Request-Id", "synthetic-request-id-cq-b"],
          ],
          "text/event-stream",
        )) return;
        const split = Math.max(1, Math.floor(streamSuccessSse.length / 2));
        writeStreamChunk(socket, streamSuccessSse.subarray(0, split));
        fs.writeFileSync(path.join(syncDir, "cq-b-first-chunk-sent"), "b\n");
        const released = await waitForFile("cq-b-release", 15000);
        if (!released || socket.destroyed) {
          socket.destroy();
          return;
        }
        writeStreamChunk(socket, streamSuccessSse.subarray(split));
        endStreamChunks(socket);
      } catch (_) {
        socket.destroy();
      }
    })();
    return;
  }
  if (scenario === "stream-stall-after-chunk") {
    const bodyText = request.body.toString("utf8");
    if (bodyText.includes("deepseek-reasoner")) {
      fs.writeFileSync(path.join(syncDir, "sac-a-request"), "a\n");
      (async () => {
        try {
          if (!sendStreamHead(
            socket,
            [
              ...forbiddenHeaders(),
              ["X-Request-Id", "synthetic-request-id-sac-a"],
            ],
            "text/event-stream",
          )) return;
          writeStreamChunk(socket, firstStreamEvent);
          fs.writeFileSync(path.join(syncDir, "sac-a-first-chunk-sent"), "a\n");
          const released = await waitForFile("sac-a-release", 15000);
          if (!released || socket.destroyed) {
            socket.destroy();
            return;
          }
          writeStreamChunk(socket, streamSuccessSse.subarray(firstStreamEvent.length));
          endStreamChunks(socket);
        } catch (_) {
          socket.destroy();
        }
      })();
      return;
    }
    fs.writeFileSync(path.join(syncDir, "sac-b-request"), "b\n");
    sendStreamFixture(
      socket,
      streamSuccessSse,
      [
        ...forbiddenHeaders(),
        ["X-Request-Id", "synthetic-request-id-sac-b"],
      ],
      [streamSuccessSse.length],
    );
    return;
  }
  if (scenario === "stream-stall-waiting-headers") {
    const bodyText = request.body.toString("utf8");
    if (bodyText.includes("deepseek-reasoner")) {
      fs.writeFileSync(path.join(syncDir, "swh-a-request"), "a\n");
      (async () => {
        try {
          const released = await waitForFile("swh-a-release", 15000);
          if (!released || socket.destroyed) {
            socket.destroy();
            return;
          }
          sendStreamFixture(
            socket,
            streamSuccessSse,
            [
              ...forbiddenHeaders(),
              ["X-Request-Id", "synthetic-request-id-swh-a"],
            ],
            [streamSuccessSse.length],
          );
        } catch (_) {
          socket.destroy();
        }
      })();
      return;
    }
    fs.writeFileSync(path.join(syncDir, "swh-b-request"), "b\n");
    sendStreamFixture(
      socket,
      streamSuccessSse,
      [
        ...forbiddenHeaders(),
        ["X-Request-Id", "synthetic-request-id-swh-b"],
      ],
      [streamSuccessSse.length],
    );
    return;
  }
  if (scenario === "stream-stall-downstream-writes") {
    const bodyText = request.body.toString("utf8");
    if (bodyText.includes("deepseek-reasoner")) {
      fs.writeFileSync(path.join(syncDir, "sdw-a-request"), "a\n");
      (async () => {
        try {
          if (!sendStreamHead(
            socket,
            [
              ...forbiddenHeaders(),
              ["X-Request-Id", "synthetic-request-id-sdw-a"],
            ],
            "text/event-stream",
          )) return;
          writeStreamChunk(socket, firstStreamEvent);
          fs.writeFileSync(path.join(syncDir, "sdw-a-first-chunk-sent"), "a\n");
          await sendBackpressureBurst(socket, "sdw-a-upstream-backpressured");
          await waitSocketClose(socket, 15000);
        } catch (_) {
          socket.destroy();
        }
      })();
      return;
    }
    fs.writeFileSync(path.join(syncDir, "sdw-b-request"), "b\n");
    sendStreamFixture(
      socket,
      streamSuccessSse,
      [
        ...forbiddenHeaders(),
        ["X-Request-Id", "synthetic-request-id-sdw-b"],
      ],
      [streamSuccessSse.length],
    );
    return;
  }
  if (scenario === "stream-stall-cancelled") {
    const bodyText = request.body.toString("utf8");
    if (bodyText.includes("deepseek-reasoner")) {
      fs.writeFileSync(path.join(syncDir, "sca-a-request"), "a\n");
      (async () => {
        try {
          if (!sendStreamHead(
            socket,
            [
              ...forbiddenHeaders(),
              ["X-Request-Id", "synthetic-request-id-sca-a"],
            ],
            "text/event-stream",
          )) return;
          writeStreamChunk(socket, firstStreamEvent);
          fs.writeFileSync(path.join(syncDir, "sca-a-first-chunk-sent"), "a\n");
          await waitSocketClose(socket, 15000);
        } catch (_) {
          socket.destroy();
        }
      })();
      return;
    }
    fs.writeFileSync(path.join(syncDir, "sca-b-request"), "b\n");
    sendStreamFixture(
      socket,
      streamSuccessSse,
      [
        ...forbiddenHeaders(),
        ["X-Request-Id", "synthetic-request-id-sca-b"],
      ],
      [streamSuccessSse.length],
    );
    return;
  }
  if (scenario === "stream-lane-capacity") {
    const bodyText = request.body.toString("utf8");
    if (bodyText.includes("deepseek-reasoner")) {
      fs.writeFileSync(path.join(syncDir, "lane-a-request"), "a\n");
      (async () => {
        try {
          const released = await waitForFile("lane-a-release", 8000);
          if (!released || socket.destroyed) {
            socket.destroy();
            return;
          }
          sendStreamFixture(
            socket,
            streamSuccessSse,
            [...forbiddenHeaders(), ["X-Request-Id", "synthetic-request-id-lane-a"]],
            [streamSuccessSse.length],
          );
        } catch (_) {
          socket.destroy();
        }
      })();
      return;
    }
    fs.writeFileSync(path.join(syncDir, "lane-b-request"), "b\n");
    (async () => {
      try {
        if (!sendStreamHead(
          socket,
          [
            ...forbiddenHeaders(),
            ["X-Request-Id", "synthetic-request-id-lane-b"],
          ],
          "text/event-stream",
        )) return;
        const split = Math.max(1, Math.floor(streamSuccessSse.length / 2));
        writeStreamChunk(socket, streamSuccessSse.subarray(0, split));
        fs.writeFileSync(path.join(syncDir, "lane-b-first-chunk-sent"), "b\n");
        const released = await waitForFile("lane-b-release", 8000);
        if (!released || socket.destroyed) {
          socket.destroy();
          return;
        }
        writeStreamChunk(socket, streamSuccessSse.subarray(split));
        endStreamChunks(socket);
      } catch (_) {
        socket.destroy();
      }
    })();
    return;
  }
  if (scenario === "stream-sibling") {
    const bodyText = request.body.toString("utf8");
    if (bodyText.includes("deepseek-reasoner")) {
      fs.writeFileSync(path.join(syncDir, "sibling-a-request"), "a\n");
      (async () => {
        try {
          const released = await waitForFile("sibling-a-head-release", 4000);
          if (!released) {
            socket.destroy();
            return;
          }
          sendStreamHead(socket, [], "text/event-stream");
        } catch (_) {
          socket.destroy();
        }
      })();
      return;
    }
    (async () => {
      try {
        if (!sendStreamHead(
          socket,
          [
            ...forbiddenHeaders(),
            ["X-Request-Id", "synthetic-request-id-sibling"],
          ],
          "text/event-stream",
        )) return;
        const split = Math.max(1, Math.floor(streamSuccessSse.length / 2));
        writeStreamChunk(socket, streamSuccessSse.subarray(0, split));
        fs.writeFileSync(path.join(syncDir, "sibling-b-first-chunk-sent"), "b\n");
        const released = await waitForFile("sibling-b-release", 8000);
        if (!released) {
          socket.destroy();
          return;
        }
        writeStreamChunk(socket, streamSuccessSse.subarray(split));
        endStreamChunks(socket);
      } catch (_) {
        socket.destroy();
      }
    })();
    return;
  }
  if (scenario === "stream-shutdown-phases") {
    const role = (() => {
      try {
        return fs.readFileSync(path.join(syncDir, "shutdown-role"), "utf8").trim();
      } catch (_) {
        return "";
      }
    })();
    if (role === "finite") {
      fs.writeFileSync(path.join(syncDir, "shutdown-finite-request"), "finite\n");
      (async () => {
        try {
          const released = await waitFileOrClose("shutdown-release-finite", socket, 6000);
          if (!released || socket.destroyed) return;
          sendResponse(socket, 200, [], "application/json", successResponse);
        } catch (_) {
          socket.destroy();
        }
      })();
      return;
    }
    if (role === "await-head") {
      fs.writeFileSync(path.join(syncDir, "shutdown-await-request"), "await\n");
      (async () => {
        try {
          const released = await waitFileOrClose("shutdown-release-await", socket, 6000);
          if (!released || socket.destroyed) return;
          sendStreamFixture(socket, streamSuccessSse, [], [streamSuccessSse.length]);
        } catch (_) {
          socket.destroy();
        }
      })();
      return;
    }
    if (role === "pending") {
      fs.writeFileSync(path.join(syncDir, "shutdown-pending-request"), "pending\n");
      (async () => {
        try {
          const released = await waitForFile("shutdown-pending-head-release", 6000);
          if (!released || socket.destroyed) return;
          if (!sendStreamHead(socket, [], "text/event-stream")) return;
          fs.writeFileSync(path.join(syncDir, "shutdown-pending-head-sent"), "sent\n");
          await waitSocketClose(socket, 8000);
        } catch (_) {
          socket.destroy();
        }
      })();
      return;
    }
    if (role === "claimed") {
      fs.writeFileSync(path.join(syncDir, "shutdown-claimed-request"), "claimed\n");
      if (!sendStreamHead(socket, [], "text/event-stream")) return;
      writeStreamChunk(socket, firstStreamEvent);
      fs.writeFileSync(path.join(syncDir, "shutdown-claimed-first-chunk-sent"), "sent\n");
      (async () => {
        try {
          await waitSocketClose(socket, 8000);
        } catch (_) {
          socket.destroy();
        }
      })();
      return;
    }
    sendResponse(socket, 200, [], "application/json", successResponse);
    return;
  }
  if (scenario === "slow-success") {
    (async () => {
      try {
        const released = await waitForFile("capacity-release", 2000);
        if (released) sendResponse(socket, 200, [], "application/json", successResponse);
        else sendResponse(socket, 503, [], "application/json", providerErrorResponse);
      } catch (_) {
        socket.destroy();
      }
    })();
    return;
  }
  sendResponse(socket, 200, forbiddenHeaders(), "application/json", successResponse);
}

function onConnection(socket) {
  state.connection_count += 1;
  writeReports();
  socket.setNoDelay(true);
  socket.requestRecord = null;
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

  socket.on("close", () => {
    markPeerClosedIfStubOpen(socket);
    writeReports();
  });
  socket.on("error", () => {
    markPeerClosedIfStubOpen(socket);
    writeReports();
  });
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
  fs.writeFileSync(
    path.join(syncDir, "stub.error"),
    String(error && error.stack ? error.stack : error),
  );
  process.exit(1);
});

server.listen(0, "127.0.0.1", () => {
  state.port = server.address().port;
  writeReports();
  const temporary = portFile + ".tmp";
  fs.writeFileSync(temporary, `${state.port}\n`);
  fs.renameSync(temporary, portFile);
});
