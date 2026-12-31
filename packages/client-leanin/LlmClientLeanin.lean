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
import LlmClientLeanin.FiniteObserve
import LlmClientLeanin.Exchange
import LlmClientLeanin.Client

/-!
# `LlmClientLeanin`

A direct LeanIn client for DeepSeek finite and streaming exchanges, carried over the pinned
`TransportLeanin.Client.Standalone` with no HTTP server, gateway or telemetry dependency.

The public vocabulary is re-exported here: `CredentialError`, `ExchangeError`, `ResponseHead`,
`ExchangeOptions`, `FiniteResult`, `ClientConfig`, `Client`, `ExchangeHandle`, `Wire`,
`FiniteObserve`, and the `Client.openExchange`/`runFinite`/`withExchange` and
`ExchangeHandle.head`/`next`/`cancel`/`result`/`cleanupCount` entry points.
-/
