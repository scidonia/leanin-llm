# Test fixtures

All files in this directory are hand-written synthetic test inputs for the pure `Llm` core.
They are not captured exchanges or records from a live provider.

## Policy

- Every request body, response stream, deployment value and credential is invented for the
  tests. Use synthetic model names (`deepseek-chat`, `deepseek-reasoner`), synthetic response
  identifiers (`chatcmpl-syn-*`), synthetic tool names and synthetic payloads.
- Never commit a credential, token, connection string, full provider URL, customer payload or
  captured exchange. Where a test needs an origin or credential, use the reserved
  `https://upstream.invalid` origin and a clearly synthetic placeholder value.
- Fixtures are plain data consumed by the checks under `tests/core/`; they carry no
  production code and no real destination.

## Layout

- `requests/` — native Chat Completions request bodies: streaming and finite (explicit `false`
  and omitted `stream`), inert unknown extension fields, escaped and nested duplicate keys, a
  non-object root, routing/authority override and privileged-mode refusals, legal trailing
  whitespace, and an unknown extension carrying a UTF-8 payload.
- `responses/` — synthetic DeepSeek SSE byte streams: complete text with `[DONE]`, tool-call
  deltas, reasoning (`deepseek-reasoner`), trailing usage, cache hit/miss plus reasoning usage
  details, a clean stream without usage, explicit zero usage, repeated cumulative usage, a
  truncated stream without `[DONE]`, an in-band provider error event, malformed event lines,
  and split-invariance vectors for multi-byte UTF-8, CR, LF, CRLF, comments, multiple `data:`
  lines and empty records.
- `providers/` — hand-written synthetic provider wire counterexamples grouped by provider
  convention: `openai_chat/`, `openai_responses/`, `anthropic_messages/` and `azure/`. Each
  group holds `options.txt` (provider, operation, path, query and header descriptor),
  `request.json` and a small synthetic `.sse` stream (`stream_final_usage.sse` for
  `openai_chat`, `stream_named_events.sse` for the other three). The `openai_chat` group also
  holds the streaming observation fixtures `stream_text_tool_deltas.sse`,
  `stream_missing_usage.sse` and `stream_usage_zeros.sse`, covering text and tool-call delta
  accumulation, missing usage and explicit zero usage; the `openai_responses` group also holds
  the six streaming observation fixtures `stream_text_tool_deltas.sse`,
  `stream_missing_usage.sse`, `stream_usage_zeros.sse`, `stream_failed_error.sse`,
  `stream_incomplete.sse` and `stream_no_terminal.sse`, covering text and tool-call delta
  accumulation, missing usage, explicit zero usage, failed/error, incomplete and
  no-terminal streams; the `anthropic_messages` group also holds the four finite response
  fixtures `response_text.json`, `response_tool_use.json`, `response_missing_usage.json` and
  `response_error.json`, covering text and tool-use success, missing usage and a top-level
  error object. They cover the accepted
  provider order DeepSeek Chat Completions → OpenAI Chat Completions → OpenAI Responses →
  Anthropic Messages → Azure hosting variants; the pure core implements DeepSeek and OpenAI Chat
  Completions, OpenAI Responses request admission, deployment planning, finite-response
  classification (`Llm.OpenAI.Responses.Inspect` and `Llm.OpenAI.Responses.Finite`) and
  streaming observation with usage extraction (`Llm.OpenAI.Responses.Observe`), and
  Anthropic Messages request admission, deployment planning, provider-prepared upstream
  requests (`/v1/messages`) and finite-response classification (`Llm.Anthropic.Inspect`,
  `Llm.Anthropic.Plan` and `Llm.Anthropic.Finite`). The synthetic `openai_responses/` group
  (`request.json`, `options.txt`, `stream_named_events.sse` plus the six streaming observation
  fixtures) is used for that pure-core Responses admission, planning and streaming observation
  surface, while its named-event stream remains a shared-scanner counterexample for named
  events versus DeepSeek and OpenAI Chat `[DONE]` assumptions. The synthetic
  `anthropic_messages/` group (`request.json`, `options.txt`, `stream_named_events.sse` plus
  the four finite response fixtures) is used for pure-core Anthropic admission, planning,
  prepared upstream and finite-response classification, exercised by
  `tests/core/scenarios/anthropic_messages_check.lean` and pinned by contracts `C20a`,
  `C20b` and `C20c` (`tests/core/contracts/c20.contract.md`), while its named-event stream
  remains a shared-scanner counterexample.
  Anthropic Messages streaming observation and Azure remain counterexample-only. The direct
  client supports OpenAI Responses finite and streaming exchanges, and the gateway serves OpenAI
  Responses over `POST /openai/v1/responses`; no Anthropic Messages or Azure route is
  implemented. The counterexample conventions are
  named SSE events with no unnamed data event, streams without `[DONE]`, completion in named
  terminal events, usage in first/last/intermediate frames, and provider-specific options or
  deployment/query selection outside the JSON body (`options.txt` carries provider, path,
  query and headers separately from `request.json`). The `openai_chat` `stream_final_usage.sse`
  stream is the unnamed-data `[DONE]` final-usage comparison; the three `openai_chat` streaming
  observation fixtures are exercised by `tests/core/scenarios/openai_stream_check.lean` and
  pinned by contracts `C17a` and `C17b`; the six `openai_responses` streaming observation
  fixtures are exercised by `tests/core/scenarios/openai_responses_stream_check.lean` and
  pinned by contracts `C19a` and `C19b`. The counterexample fixtures are exercised by the pure
  core check `tests/core/scenarios/provider_wire_check.lean`, and the whole provider corpus is
  pinned for inventory, encoding and privacy by contract `C15a`. All are hand-written synthetic
  fixtures with no customer data, credential, token, connection string, full provider URL or
  origin, and implement no provider route.

## Provenance

DeepSeek SSE response shapes in `tests/fixtures/responses/` are adapted from the synthetic
`protocol/fixtures/responses/*.sse` fixtures of `scidonia/sc-omp-proxy` at main commit
`773b3b1e43286821c738c3d7aa39d7a8e8ea8ec5`, rewritten with synthetic identifiers, models and
payloads and containing no proprietary material.
