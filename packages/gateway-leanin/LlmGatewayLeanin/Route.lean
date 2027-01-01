import Http
import Http.Server
import HttpServerLeanin
import LeanIn.Runtime.Basic
import LeanIn.Runtime.Net
import LeanIn.Task.Basic
import Llm.Lifecycle
import Llm.Request
import Llm.Deployment
import LlmGatewayLeanin.Config
import LlmGatewayLeanin.Error
import LlmGatewayLeanin.Headers
import LlmGatewayLeanin.Body
import LlmGatewayLeanin.Policy
import LlmGatewayLeanin.Exchange

/-!
# `LlmGatewayLeanin.Route`

The pinned loopback HTTP/1.1 route `POST /deepseek/v1/chat/completions`. The handler checks the
HTTP version, method, exact target, ingress headers and static bearer before pulling any body
byte; it then accumulates the body within the configured bound, admits and plans the native
request through the pure core, performs one bounded finite exchange through the direct client,
and returns a finite response plan. Success relays the native response bytes unchanged with only
the positive response header allowlist (`Content-Type`, optional bounded `x-request-id`, optional
eligible-status `Retry-After`) and server-owned framing; every refusal and upstream failure is a
closed sanitised provider-shaped error with no provider call before dispatch. The route never
returns a streaming plan.
-/

namespace LlmGatewayLeanin

namespace Route

private structure RouteContext where
  config : GatewayConfig
  runner : Exchange.Runner

private def errorPlanWithHeaders (error : GatewayError)
    (upstreamHeaders? : Option (List (String × String))) : HttpServerLeanin.ResponsePlan :=
  let response := Error.toResponse error
  let bodyBytes := response.body.toUTF8
  let headers :=
    match upstreamHeaders? with
    | some upstreamHeaders =>
        Headers.errorResponseHeadersWithStatus response.status upstreamHeaders
    | none => Headers.errorResponseHeaders
  .finite {
    version := Http.Version.http11
    status := { code := response.status }
    headers := headers
    body := some (Http.BodySource.ofBytes bodyBytes)
  }

private def errorPlan (error : GatewayError) : HttpServerLeanin.ResponsePlan :=
  errorPlanWithHeaders error none

private def successPlan (result : LlmClientLeanin.FiniteResult) : HttpServerLeanin.ResponsePlan :=
  .finite {
    version := Http.Version.http11
    status := { code := 200 }
    headers := Headers.responseHeaders result.head.headers
    body := some (Http.BodySource.ofBytes result.body)
  }

private def resultPlan
    (result : Except GatewayError LlmClientLeanin.FiniteResult) :
    HttpServerLeanin.ResponsePlan :=
  match result with
  | .error error => errorPlan error
  | .ok finite =>
      match Exchange.mapFiniteResult finite with
      | .ok accepted => successPlan accepted
      | .error error => errorPlanWithHeaders error (some finite.head.headers)

private def handleRequest (ctx : RouteContext)
    (request : HttpServerLeanin.PinnedStreamingRequest) :
    LeanIn.Runtime.Pinned HttpServerLeanin.ResponsePlan := do
  match Policy.checkHead ctx.config request.head with
  | .error error => pure (errorPlan error)
  | .ok () =>
      match ← Body.readBounded request.body ctx.config.requestLimits.maxBodyBytes with
      | .error bodyError => pure (errorPlan (Body.toGatewayError bodyError))
      | .ok bodyBytes =>
          match Policy.admitAndPlan ctx.config bodyBytes with
          | .error error => pure (errorPlan error)
          | .ok _plan =>
              let input : Llm.Request.RequestInput := {
                provider := Llm.Deployment.ProviderId.deepSeek
                operation := .chatCompletions
                body := bodyBytes
                nativeHeaders := []
              }
              let result ← Exchange.Runner.exchange ctx.runner input
              pure (resultPlan result)

private def handler (_ctx : RouteContext) :
    HttpServerLeanin.PinnedResponsePlanHandler RouteContext :=
  fun context request => handleRequest context request

private structure Announce where
  state : Std.Mutex (Option (Except IO.Error Std.Net.SocketAddress))
  cv : Std.Condvar

private def announceNew : IO Announce := do
  let state ← Std.Mutex.new (none : Option (Except IO.Error Std.Net.SocketAddress))
  let cv ← Std.Condvar.new
  pure { state := state, cv := cv }

private def announcePublish (announce : Announce) (address : Std.Net.SocketAddress) : IO Unit := do
  announce.state.atomically do
    if (← get).isNone then
      set (some (Except.ok address) : Option (Except IO.Error Std.Net.SocketAddress))
  announce.cv.notifyAll

private def announceFail (announce : Announce) (error : IO.Error) : IO Unit := do
  announce.state.atomically do
    if (← get).isNone then
      set (some (Except.error error) : Option (Except IO.Error Std.Net.SocketAddress))
  announce.cv.notifyAll

private def announceWait (announce : Announce) :
    IO (Except IO.Error Std.Net.SocketAddress) :=
  announce.state.atomicallyOnce announce.cv
    (pred := do return (← get).isSome)
    (k := do
      match ← get with
      | some outcome => return outcome
      | none => return (Except.error (.userError "route startup wait woke without a state")))

private def earlyCompletionError : IO.Error :=
  .userError "the route terminated before publishing its bound address"

private def announceWatch (announce : Announce)
    (server : _root_.Task (Except IO.Error (Except IO.Error Unit))) : IO Unit := do
  let _ ← IO.asTask (do
      match ← IO.wait server with
      | .ok (.ok ()) => announceFail announce earlyCompletionError
      | .ok (.error routeError) => announceFail announce routeError
      | .error error => announceFail announce error)
    _root_.Task.Priority.dedicated
  pure ()

/-- A running loopback route: its bound address, the server executor and task, and the bounded
exchange runner it owns. -/
structure GatewayServer where
  /-- The bound loopback socket address; `port` is the announced port. -/
  address : Std.Net.SocketAddress
  /-- The dedicated server executor; stopping it ends the route. -/
  executor : LeanIn.Runtime.Executor 256
  /-- The bounded finite exchange runner. -/
  runner : Exchange.Runner
  /-- The server task returning the route's terminal outcome. -/
  serverTask : _root_.Task (Except IO.Error (Except IO.Error Unit))

/-- The TCP port of a bound loopback socket address. -/
def socketPort (address : Std.Net.SocketAddress) : Nat :=
  match address with
  | .v4 bound => bound.port.toNat
  | .v6 bound => bound.port.toNat

/-- Start the pinned loopback HTTP/1.1 route on `127.0.0.1:<port>` (default ephemeral port 0)
with one server carrier. Returns once the listener has bound and announced its address. -/
def start (config : GatewayConfig) (port : UInt16 := 0) (carriers : Nat := 1) :
    IO GatewayServer := do
  let runner ← Exchange.Runner.new config
  let carrierCount := if carriers == 0 then 1 else carriers
  let executor ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 carrierCount
  let announce ← announceNew
  let context : RouteContext := { config := config, runner := runner }
  let requestLimits : HttpServerLeanin.RequestLimits := {
    maxBodyBytes := some config.requestLimits.maxBodyBytes
  }
  let readControls : HttpServerLeanin.ReadControls := {
    readDeadline? := some (Std.Time.Millisecond.Offset.ofNat config.readDeadlineMs)
  }
  let serverTask ← IO.asTask (do
      let (_carriers, outcome) ←
        HttpServerLeanin.serveH1CarrierGroupPinnedStreamingSink
          executor context carrierCount (LeanIn.Runtime.loopback port) (handler context)
          (requestLimits := requestLimits)
          (forceHandoff := false)
          (announce := fun address _ => announcePublish announce address)
          (readControls := readControls)
          (onBodyFailure := fun _ => pure ())
          (autoContinue := false)
      pure outcome)
    _root_.Task.Priority.dedicated
  announceWatch announce serverTask
  match ← announceWait announce with
  | .ok address =>
      pure {
        address := address
        executor := executor
        runner := runner
        serverTask := serverTask
      }
  | .error error => do
      try executor.stop catch _ => pure ()
      let _ ← IO.wait serverTask
      try runner.shutdown catch _ => pure ()
      throw error

namespace GatewayServer

/-- Stop accepting connections by stopping the server executor, await the route task, then drain
the exchange runner. Returns the route's terminal outcome. -/
def stop (server : GatewayServer) : IO (Except IO.Error Unit) := do
  try server.executor.stop catch _ => pure ()
  let outcome ← match ← IO.wait server.serverTask with
    | .ok outcome => pure outcome
    | .error error => pure (.error (.userError (toString error)))
  try server.runner.shutdown catch _ => pure ()
  -- The pinned group route has no stop token of its own; stopping its executor ends the
  -- carrier wait without a program result, which is the normal external-stop outcome.
  pure (match outcome with
    | .error (.userError message) =>
        if message == "runCarriersWait: no result" then .ok () else outcome
    | other => other)

end GatewayServer

end Route

end LlmGatewayLeanin
