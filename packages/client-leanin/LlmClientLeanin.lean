import Llm
import Http.Value
import Http.Session
import TransportLeanin.Client.Standalone
import LeanIn.Task.Basic
import LeanIn.Runtime.Basic
import LeanIn.Runtime.Clock
import LlmClientLeanin.Error
import LlmClientLeanin.Config

/-!
# `LlmClientLeanin`

A direct LeanIn client for DeepSeek finite and streaming exchanges, carried over the pinned
`TransportLeanin.Client.Standalone` with no HTTP server, gateway or telemetry dependency.

The public vocabulary is re-exported here: `CredentialError`, `ExchangeError`, `ResponseHead`,
`ExchangeOptions`, `FiniteResult` and `ClientConfig`. The exchange and client entry points arrive
with their modules.
-/
