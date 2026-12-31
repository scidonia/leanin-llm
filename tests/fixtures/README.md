# Test fixtures

All files in this directory are hand-written synthetic test inputs for the pure `Llm` core.
They are not captured exchanges or records from a live provider.

## Policy

- Every request body, response stream, deployment value and credential is invented for the
  tests. Use synthetic model names (`deepseek-chat`, `deepseek-reasoner`), synthetic response
  identifiers (`chatcmpl-syn-*`), synthetic tool names and synthetic payloads.
- Never commit a credential, token, connection string, full provider URL, customer payload or
  captured exchange. Where a test needs an origin or credential, use the reserved
  `https://upstream.invalid` origin and synthetic values such as `sk-synthetic-...`.
- Fixtures are plain data consumed by the checks under `tests/core/`; they carry no
  production code and no real destination.

## Provenance

DeepSeek SSE response shapes in `tests/fixtures/responses/` are adapted from the synthetic
`protocol/fixtures/responses/*.sse` fixtures of `scidonia/sc-omp-proxy` at main commit
`773b3b1e43286821c738c3d7aa39d7a8e8ea8ec5`, rewritten with synthetic identifiers, models and
payloads and containing no proprietary material.
