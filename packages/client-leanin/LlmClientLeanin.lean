import Llm
import Http.Value
import Http.Session
import TransportLeanin.Client.Standalone
import LeanIn.Task.Basic
import LeanIn.Runtime.Basic
import LeanIn.Runtime.Clock
import LlmClientLeanin.Error
import LlmClientLeanin.Config
import LlmClientLeanin.Wire
import LlmClientLeanin.Exchange
import LlmClientLeanin.Client

/-!
# `LlmClientLeanin`

A direct LeanIn client for DeepSeek Chat Completions, OpenAI Chat Completions and OpenAI
Responses finite and streaming exchanges, carried over the pinned
`TransportLeanin.Client.Standalone` with no HTTP server, gateway or telemetry dependency.
Exchanges dispatch on the admitted request's provider and operation through the core's
`Llm.DeepSeek` or `Llm.OpenAI` admission, deployment planning, provider-prepared upstream request
(`/v1/responses` for Responses), finite classification and streaming observer, and look up the
provider-selected credential once at dispatch (the OpenAI store for both OpenAI Chat and OpenAI
Responses); unknown providers are refused at admission before any credential lookup.

The public vocabulary is re-exported here: `CredentialError`, `ExchangeError`, `ResponseHead`,
`ExchangeOptions`, `FiniteResult`, `ClientConfig`, `Client`, `ExchangeHandle`, `Wire`,
and the `Client.openExchange`/`runFinite`/`withExchange` and
`ExchangeHandle.head`/`next`/`cancel`/`result`/`cleanupCount` entry points.
-/
