import LlmOtel.Config
import LlmOtel.Queue
import LlmOtel.Attributes
import LlmOtel.Adapter

/-!
# `LlmOtel`

The optional OpenTelemetry adapter package for the `leanin-llm` lifecycle hook surface over
`leanin-otel-api` `v0.4.0`. The root module re-exports the package's public modules; the root
`Llm`, client and gateway packages carry no dependency on this package.
-/
