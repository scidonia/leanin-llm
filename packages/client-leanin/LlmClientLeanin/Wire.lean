import Http.Value
import Http.Client.Config
import Llm.DeepSeek.Plan
import Llm.Request
import LlmClientLeanin.Error

/-!
# `LlmClientLeanin.Wire`

Pure conversion of the core's assembled `Llm.DeepSeek.UpstreamRequest` to an `Http.Request`. The
origin is checked against the planned deployment's canonical origin, the URL is parsed from
`origin ++ path ++ ("?" ++ query)`, the allowlisted header list becomes `Http.Header` values in
the emitted order, and the admitted body bytes are carried unchanged. No header, path, query or
body byte is added, removed, reordered or rewritten.
-/

namespace LlmClientLeanin.Wire

open Llm

/-- The request target text assembled from the core's upstream request: origin, path and optional
query. -/
def urlText (upstream : Llm.DeepSeek.UpstreamRequest) : String :=
  Llm.Request.origin upstream ++ Llm.Request.path upstream ++
    (match Llm.Request.query upstream with
     | some query => "?" ++ query
     | none => "")

/-- Convert an assembled upstream request to an `Http.Request`, requiring its origin to equal the
deployment origin and its method to be `POST`. Returns the closed `.protocolFailure` refusal when
the URL, origin, method or a header cannot be represented. -/
def requestFromUpstream (deploymentOrigin : String)
    (upstream : Llm.DeepSeek.UpstreamRequest) :
    Except ExchangeError Http.Request := do
  if Llm.Request.origin upstream != deploymentOrigin then
    throw .protocolFailure
  if Llm.Request.method upstream != "POST" then
    throw .protocolFailure
  let urlTextValue := urlText upstream
  let url ← match Http.Url.parse? urlTextValue with
    | some url => pure url
    | none => throw .protocolFailure
  let urlOrigin ← match Http.Client.Origin.ofUrl? url with
    | some origin => pure origin
    | none => throw .protocolFailure
  let expectedUrl ← match Http.Url.parse? (deploymentOrigin ++ "/") with
    | some url => pure url
    | none => throw .protocolFailure
  let expectedOrigin ← match Http.Client.Origin.ofUrl? expectedUrl with
    | some origin => pure origin
    | none => throw .protocolFailure
  if urlOrigin != expectedOrigin then
    throw .protocolFailure
  let headers ← Llm.Request.headers upstream |>.mapM fun (name, value) =>
    match Http.Header.ofText? name value with
    | .ok header => pure header
    | .error _ => throw .protocolFailure
  pure {
    method := .post
    url := url
    headers := headers.toArray
    body := Llm.Request.bodyBytes upstream
    bodySource := none
  }

end LlmClientLeanin.Wire
