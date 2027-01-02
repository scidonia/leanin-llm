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
import LlmGatewayLeanin.Delivery
import LlmGatewayLeanin.Handoff
import LlmGatewayLeanin.Headers
import LlmGatewayLeanin.Body
import LlmGatewayLeanin.Policy
import LlmGatewayLeanin.Exchange

/-!
# `LlmGatewayLeanin.Route`

The pinned loopback HTTP/1.1 routes `POST /deepseek/v1/chat/completions`,
`POST /openai/v1/chat/completions` and `POST /openai/v1/responses`, each selecting its provider
and operation from the exact ingress target. The handler checks the HTTP version, method, exact
target, ingress headers and static bearer before pulling any body byte; it then accumulates the
body within the configured bound, admits and plans the native request through operation-aware
provider-dispatched core admission and planning, and serves the planned mode. Non-200 provider
status errors extract a bounded safe code-or-type through the operation-aware DeepSeek or OpenAI
classification selected by the planned or observed provider and operation (Responses bodies parse
through `Llm.OpenAI.Responses.parseFiniteSnapshot`).

A finite plan performs one bounded finite exchange through the direct client and returns a finite
response plan. A streaming plan starts its absolute exchange budget before permit queueing,
reserves a permit and a bounded pending-handoff slot before credential lookup or provider
dispatch, awaits the upstream head through the direct client within that budget, and returns the
pinned server's `.streaming` plan with the positive response header allowlist and server-owned
chunked framing. A pre-commit failure returns the same closed sanitised provider-shaped finite
error as the finite route with no streaming commitment. On a `200` streaming head the opened
exchange is deposited in the per-exchange `Handoff` owner; the producer claims it once, forwards
each native upstream chunk unchanged to the response sink, and writes the clean downstream
terminator (`sink.end`) only when the terminal observation outcome is `.success`, meaning the
client verified provider completion on a clean upstream end. A hard pending-event breach writes
only the accepted framed prefix and then fails with no terminal chunk, and a clean upstream HTTP
end without verified provider completion (including one after the observation-only response
budget ran out) also fails without a terminal chunk so the pinned contained failure path closes
the response incomplete. The pinned `onBodyFailure` stays a no-op
because it carries no exchange identity; each pending handoff expires independently.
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

private def contentTypeValues (headers : List (String × String)) : List String :=
  headers.filterMap fun (name, value) =>
    if name.toLower == "content-type" then some value else none

/-- Whether a `200` upstream head is safe to commit as a streaming response: no `Content-Type`
defaults to `text/event-stream`; a present value must be exactly one safe `text/event-stream`
media type with valid parameters. -/
private def isValidStreamHead (headers : List (String × String)) : Bool :=
  match contentTypeValues headers with
  | [] => true
  | [value] => Headers.isEventStreamMediaType value
  | _ => false

private def providerErrorForStatus (provider : Llm.Deployment.ProviderId)
    (operation : Llm.Deployment.Operation) (status : Nat)
    (body : ByteArray) : GatewayError :=
  if status == 401 || status == 403 then
    .upstreamCredentialFailed
  else if Exchange.isSafeProviderStatus status then
    let code := Exchange.providerErrorCodeOrType provider operation body
    .upstreamProviderError status (GatewayError.safeProviderCode code)
  else
    .upstreamFailed

private def mapHeadStatusError (provider : Llm.Deployment.ProviderId)
    (operation : Llm.Deployment.Operation) (status : Nat)
    (body : ByteArray) (observation? : Option Llm.Lifecycle.Observation) : GatewayError :=
  let effectiveProvider :=
    match observation? with
    | some observation => observation.provider
    | none => provider
  let effectiveOperation :=
    match observation? with
    | some observation => observation.operation
    | none => operation
  match observation? with
  | some observation =>
      match observation.outcome with
      | .deadline => .upstreamDeadlineExceeded
      | .providerError (some observedStatus) _ =>
          providerErrorForStatus effectiveProvider effectiveOperation observedStatus body
      | .providerError none _ =>
          providerErrorForStatus effectiveProvider effectiveOperation status body
      | _ => .upstreamFailed
  | none => providerErrorForStatus effectiveProvider effectiveOperation status body

private def mapNonSse200Error (observation? : Option Llm.Lifecycle.Observation) : GatewayError :=
  match observation? with
  | some observation =>
      match observation.outcome with
      | .deadline => .upstreamDeadlineExceeded
      | _ => .upstreamFailed
  | none => .upstreamFailed

private partial def drainStreamPinned (runner : Exchange.Runner)
    (handle : LlmClientLeanin.ExchangeHandle) (limit : Nat) (acc : ByteArray) :
    LeanIn.Runtime.Pinned ByteArray := do
  match ← Exchange.Runner.next runner handle with
  | .ok (some bytes) =>
      let acc' := acc ++ bytes
      if acc'.size > limit then
        Exchange.Runner.cancel runner handle
        pure acc'
      else
        drainStreamPinned runner handle limit acc'
  | _ => pure acc

private def deliveryOfTerminalOutcome : Llm.Lifecycle.AttemptOutcome → Delivery.DeliveryOutcome
  | .limitBreach breach => .limitBreach breach
  | .deadline => .deadline
  | .cancelled => .closedEarly
  | _ => .failed

private def deliveryOnDownstreamStop (observation : Llm.Lifecycle.Observation) :
    Delivery.DeliveryOutcome :=
  match observation.outcome with
  | .success => .closedEarly
  | .limitBreach breach => .limitBreach breach
  | .deadline => .deadline
  | .cancelled => .closedEarly
  | _ => .failed

private partial def deliverClaimed (runner : Exchange.Runner) (entry : Handoff.Entry)
    (sink : HttpServerLeanin.ResponseSink) : LeanIn.Runtime.Pinned Unit := do
  let finalized ← LeanIn.Runtime.Pinned.liftIO (IO.mkRef false)
  let finishAndThrow (observation : Llm.Lifecycle.Observation)
      (delivery : Delivery.DeliveryOutcome) (message : String) :
      LeanIn.Runtime.Pinned Unit := do
    LeanIn.Runtime.Pinned.liftIO
      (Exchange.Runner.finalizeClaimed runner entry.id entry.exchangeId observation delivery)
    LeanIn.Runtime.Pinned.liftIO (finalized.set true)
    throw (.userError message)
  let rec loop : LeanIn.Runtime.Pinned Unit := do
    match ← sink.status with
    | .closed =>
        Exchange.Runner.cancel runner entry.handle
        let observation ← Exchange.Runner.result runner entry.handle
        finishAndThrow observation (deliveryOnDownstreamStop observation)
          "the downstream response closed before delivery completed"
    | .ok =>
        match ← Exchange.Runner.next runner entry.handle with
        | .error _ =>
            let observation ← Exchange.Runner.result runner entry.handle
            finishAndThrow observation (deliveryOfTerminalOutcome observation.outcome)
              "the upstream stream failed before a clean end"
        | .ok none =>
            let observation ← Exchange.Runner.result runner entry.handle
            match observation.outcome with
            | .success =>
                match ← sink.status with
                | .closed =>
                    LeanIn.Runtime.Pinned.liftIO
                      (Exchange.Runner.finalizeClaimed runner entry.id entry.exchangeId
                        observation .closedEarly)
                    LeanIn.Runtime.Pinned.liftIO (finalized.set true)
                    throw (.userError
                      "the downstream response closed before the terminal framing")
                | .ok =>
                    match ← sink.end with
                    | .ok =>
                        LeanIn.Runtime.Pinned.liftIO
                          (Exchange.Runner.finalizeClaimed runner entry.id entry.exchangeId
                            observation .delivered)
                        LeanIn.Runtime.Pinned.liftIO (finalized.set true)
                    | .closed =>
                        LeanIn.Runtime.Pinned.liftIO
                          (Exchange.Runner.finalizeClaimed runner entry.id entry.exchangeId
                            observation .closedEarly)
                        LeanIn.Runtime.Pinned.liftIO (finalized.set true)
                        throw (.userError
                          "the downstream response closed before the terminal framing")
            | _ =>
                finishAndThrow observation (deliveryOfTerminalOutcome observation.outcome)
                  "the upstream stream ended without a clean protocol completion"
        | .ok (some bytes) =>
            match ← sink.write bytes with
            | .ok => loop
            | .closed =>
                Exchange.Runner.cancel runner entry.handle
                let observation ← Exchange.Runner.result runner entry.handle
                finishAndThrow observation (deliveryOnDownstreamStop observation)
                  "the downstream response closed before delivery completed"
  let cleanup : LeanIn.Runtime.Pinned Unit := do
    let already ← LeanIn.Runtime.Pinned.handle
      (LeanIn.Runtime.Pinned.liftIO finalized.get) (fun _ => pure false)
    if !already then
      Exchange.Runner.recoverClaimed runner entry deliveryOnDownstreamStop
      LeanIn.Runtime.Pinned.handle
        (LeanIn.Runtime.Pinned.liftIO (finalized.set true)) (fun _ => pure ())
  LeanIn.Runtime.Pinned.finally loop cleanup

private def streamProducer (runner : Exchange.Runner) (handoffId : Handoff.HandoffId)
    (sink : HttpServerLeanin.ResponseSink) : LeanIn.Runtime.Pinned Unit := do
  match ← LeanIn.Runtime.Pinned.liftIO (Handoff.claim runner.handoff handoffId) with
  | .refused =>
      throw (.userError "the streaming handoff claim was refused")
  | .expired entry =>
      Exchange.Runner.reapExpiredClaim runner entry .notRun
      throw (.userError "the streaming handoff claim expired before the producer entered")
  | .claimed entry =>
      LeanIn.Runtime.Pinned.liftIO
        (Exchange.Runner.markAdmittedHandoffClaimed runner entry.exchangeId)
      deliverClaimed runner entry sink

private def handleStreaming (ctx : RouteContext) (provider : Llm.Deployment.ProviderId)
    (operation : Llm.Deployment.Operation) (input : Llm.Request.RequestInput) :
    LeanIn.Runtime.Pinned HttpServerLeanin.ResponsePlan := do
  let config := ctx.config
  let runner := ctx.runner
  let startNs ← LeanIn.Runtime.Pinned.liftIO config.clock.now
  let deadlineNs := startNs + config.exchangeDeadlineMs * 1000000
  match ← LeanIn.Runtime.Pinned.liftIO (Exchange.Runner.admitStreaming runner) with
  | none =>
      pure (errorPlan .upstreamFailed)
  | some exchangeId =>
    let depositedRef ← LeanIn.Runtime.Pinned.liftIO (IO.mkRef false)
    let handleRef ← LeanIn.Runtime.Pinned.liftIO
      (IO.mkRef (none : Option LlmClientLeanin.ExchangeHandle))
    let body : LeanIn.Runtime.Pinned HttpServerLeanin.ResponsePlan := do
      match ← LeanIn.Runtime.Pinned.liftIO (Handoff.reserve runner.handoff) with
      | none =>
          LeanIn.Runtime.Pinned.liftIO
            (Exchange.Runner.settleAdmittedNoObservation runner exchangeId)
          pure (errorPlan .upstreamFailed)
      | some handoffId =>
          let nowNs ← LeanIn.Runtime.Pinned.liftIO config.clock.now
          let remainingMs := if deadlineNs > nowNs then (deadlineNs - nowNs) / 1000000 else 0
          match ← Exchange.Runner.openStreaming runner input
              { deadlineMs := some remainingMs } with
          | .error error =>
              LeanIn.Runtime.Pinned.liftIO
                (Handoff.cancelReservation runner.handoff handoffId)
              LeanIn.Runtime.Pinned.liftIO
                (Exchange.Runner.settleAdmittedNoObservation runner exchangeId)
              pure (errorPlan error)
          | .ok handle =>
              LeanIn.Runtime.Pinned.liftIO (handleRef.set (some handle))
              LeanIn.Runtime.Pinned.liftIO
                (Exchange.Runner.registerAdmittedHandle runner exchangeId handle)
              match ← Exchange.Runner.awaitHead runner handle with
              | .error error =>
                  let observation? ← Exchange.Runner.observationOf runner handle
                  LeanIn.Runtime.Pinned.liftIO
                    (Handoff.cancelReservation runner.handoff handoffId)
                  match observation? with
                  | some observation =>
                      let delivery : Delivery.DeliveryOutcome :=
                        if error == .deadline then .deadline else .preCommitError
                      LeanIn.Runtime.Pinned.liftIO
                        (Exchange.Runner.settleAdmitted runner exchangeId observation delivery)
                  | none =>
                      LeanIn.Runtime.Pinned.liftIO
                        (Exchange.Runner.settleAdmittedNoObservation runner exchangeId)
                  pure (errorPlan (Exchange.mapClientError error))
              | .ok head =>
                  if head.status != 200 then
                      let body ← drainStreamPinned runner handle config.maxResponseBytes
                        ByteArray.empty
                      let observation? ← Exchange.Runner.observationOf runner handle
                      LeanIn.Runtime.Pinned.liftIO
                        (Handoff.cancelReservation runner.handoff handoffId)
                      match observation? with
                      | some observation =>
                          LeanIn.Runtime.Pinned.liftIO
                            (Exchange.Runner.settleAdmitted runner exchangeId observation
                              .preCommitError)
                      | none =>
                          LeanIn.Runtime.Pinned.liftIO
                            (Exchange.Runner.settleAdmittedNoObservation runner exchangeId)
                      let mapped := mapHeadStatusError provider operation head.status body
                        observation?
                      pure (errorPlanWithHeaders mapped (some head.headers))
                  else if !isValidStreamHead head.headers then
                      let _ ← drainStreamPinned runner handle config.maxResponseBytes
                        ByteArray.empty
                      let observation? ← Exchange.Runner.observationOf runner handle
                      LeanIn.Runtime.Pinned.liftIO
                        (Handoff.cancelReservation runner.handoff handoffId)
                      match observation? with
                      | some observation =>
                          LeanIn.Runtime.Pinned.liftIO
                            (Exchange.Runner.settleAdmitted runner exchangeId observation
                              .preCommitError)
                      | none =>
                          LeanIn.Runtime.Pinned.liftIO
                            (Exchange.Runner.settleAdmittedNoObservation runner exchangeId)
                      pure (errorPlanWithHeaders (mapNonSse200Error observation?)
                        (some head.headers))
                  else do
                      let deposited ← LeanIn.Runtime.Pinned.liftIO
                        (Handoff.deposit runner.handoff handoffId exchangeId handle
                          (runnerAdmitted := true))
                      if !deposited then
                          let observation? ← Exchange.Runner.observationOf runner handle
                          match observation? with
                          | some observation =>
                              LeanIn.Runtime.Pinned.liftIO
                                (Exchange.Runner.settleAdmitted runner exchangeId observation
                                  .preCommitError)
                          | none =>
                              LeanIn.Runtime.Pinned.liftIO
                                (Exchange.Runner.settleAdmittedNoObservation runner exchangeId)
                          pure (errorPlanWithHeaders .upstreamFailed (some head.headers))
                      else do
                          LeanIn.Runtime.Pinned.liftIO (depositedRef.set true)
                          LeanIn.Runtime.Pinned.liftIO
                            (Exchange.Runner.markAdmittedHandoffPending runner exchangeId)
                          LeanIn.Runtime.Pinned.liftIO (Exchange.Runner.reapExpiredAsync runner)
                          let headResponse : Http.Server.StreamingResponseHead := {
                            version := Http.Version.http11
                            status := { code := 200 }
                            headers := Headers.streamingResponseHeaders head.headers
                          }
                          pure (.streaming headResponse {
                            trailers := #[]
                            produce := fun sink => streamProducer runner handoffId sink
                          })
    let cleanup : LeanIn.Runtime.Pinned Unit := do
      let deposited ← LeanIn.Runtime.Pinned.liftIO depositedRef.get
      if deposited then
        pure ()
      else do
        let active ← LeanIn.Runtime.Pinned.liftIO
          (Exchange.Runner.admissionActive runner exchangeId)
        if !active then
          pure ()
        else do
          let handle? ← LeanIn.Runtime.Pinned.liftIO handleRef.get
          match handle? with
          | some handle =>
              let observation? ← Exchange.Runner.observationOf runner handle
              match observation? with
              | some observation =>
                  LeanIn.Runtime.Pinned.liftIO
                    (Exchange.Runner.settleAdmittedPreCommit runner exchangeId observation)
              | none =>
                  LeanIn.Runtime.Pinned.liftIO
                    (Exchange.Runner.settleAdmittedNoObservation runner exchangeId)
          | none =>
              LeanIn.Runtime.Pinned.liftIO
                (Exchange.Runner.settleAdmittedNoObservation runner exchangeId)
    LeanIn.Runtime.Pinned.finally body cleanup

private def handleRequest (ctx : RouteContext)
    (request : HttpServerLeanin.PinnedStreamingRequest) :
    LeanIn.Runtime.Pinned HttpServerLeanin.ResponsePlan := do
  match Policy.checkHead ctx.config request.head with
  | .error error => pure (errorPlan error)
  | .ok (provider, operation) =>
      match ← Body.readBounded request.body ctx.config.requestLimits.maxBodyBytes with
      | .error bodyError => pure (errorPlan (Body.toGatewayError bodyError))
      | .ok bodyBytes =>
          match Policy.admitAndPlan ctx.config provider operation bodyBytes with
          | .error error => pure (errorPlan error)
          | .ok plan =>
              let summary := Llm.Request.planSummary plan
              let input : Llm.Request.RequestInput := {
                provider := summary.provider
                operation := summary.operation
                body := bodyBytes
                nativeHeaders := []
              }
              match Llm.Request.planMode plan with
              | .finite =>
                  let result ← Exchange.Runner.exchange ctx.runner input
                  pure (resultPlan result)
              | .stream =>
                  handleStreaming ctx summary.provider summary.operation input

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
exchange runner it owns. The carrier observation accessors below read the fixed server carrier
set without exposing mutable connection state. -/
structure GatewayServer where
  /-- The bound loopback socket address; `port` is the announced port. -/
  address : Std.Net.SocketAddress
  /-- The dedicated server executor; stopping it ends the route. -/
  executor : LeanIn.Runtime.Executor 256
  /-- The bounded exchange runner. -/
  runner : Exchange.Runner
  /-- The server task returning the route's terminal outcome. -/
  serverTask : _root_.Task (Except IO.Error (Except IO.Error Unit))

/-- Read-only observation: the fixed number of server carrier threads in the route's group. -/
def GatewayServer.serverCarrierCount (server : GatewayServer) : Nat :=
  server.executor.workerCount

/-- Read-only observation: the thread ids recorded by the fixed server carrier threads, in worker
order. -/
def GatewayServer.serverCarrierTids (server : GatewayServer) : IO (List UInt64) := do
  match ← server.executor.metrics with
  | some counters =>
      pure (counters.filterMap fun counter =>
        if counter.tid == 0 then none else some counter.tid)
  | none => pure []

/-- Read-only observation: admitted exchange ids still unsettled by the route's runner. -/
def GatewayServer.shutdownRemainingIds (server : GatewayServer) : IO (List Nat) :=
  Exchange.Runner.shutdownRemainingIds server.runner

/-- Read-only observation: number of admitted exchanges still unsettled by the route's runner. -/
def GatewayServer.shutdownIncompleteCount (server : GatewayServer) : IO Nat :=
  Exchange.Runner.shutdownIncompleteCount server.runner

/-- Read-only observation: the route runner's last shutdown report, when shutdown has run. -/
def GatewayServer.lastShutdownReport (server : GatewayServer) :
    IO (Option Exchange.ShutdownReport) :=
  Exchange.Runner.lastShutdownReport server.runner

/-- Read-only observation: whether the route runner still has any unsettled admitted exchange. -/
def GatewayServer.shutdownIncomplete (server : GatewayServer) : IO Bool :=
  Exchange.Runner.shutdownIncomplete server.runner

/-- Wait a bounded moment for the metered server carrier group to record every carrier's tid so
the read-only carrier observation is complete as soon as the route is announced. -/
private partial def awaitServerCarrierTids (executor : LeanIn.Runtime.Executor 256)
    (expected : Nat) (steps : Nat) : IO Unit := do
  match ← executor.metrics with
  | some counters =>
      let recorded := (counters.filter fun counter => counter.tid != 0).length
      if recorded >= expected || steps == 0 then
        pure ()
      else do
        IO.sleep 1
        awaitServerCarrierTids executor expected (steps - 1)
  | none => pure ()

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
  let executor ← LeanIn.Sched.Executor.newMetered LeanIn.Task.Item 256 carrierCount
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
      awaitServerCarrierTids executor carrierCount 200
      pure {
        address := address
        executor := executor
        runner := runner
        serverTask := serverTask
      }
  | .error error => do
      try executor.stop catch _ => pure ()
      let _ ← IO.wait serverTask
      try
        let _ ← runner.shutdown
        pure ()
      catch _ => pure ()
      throw error

private partial def awaitServerTaskBounded
    (task : _root_.Task (Except IO.Error (Except IO.Error Unit))) (deadlineNs : Nat) :
    IO (Option (Except IO.Error Unit)) := do
  if ← IO.hasFinished task then
    match ← IO.wait task with
    | .ok outcome => pure (some outcome)
    | .error error => pure (some (.error (.userError (toString error))))
  else
    let nowNs ← IO.monoNanosNow
    if nowNs >= deadlineNs then
      pure none
    else do
      IO.sleep 1
      awaitServerTaskBounded task deadlineNs

namespace GatewayServer

/-- Stop admission and settle every admitted exchange through the runner's bounded control path
before stopping the server executor and awaiting the route task within the same configured
shutdown deadline. Returns the explicit incomplete-drain diagnostic if either the runner
settlement or the server task does not finish within the deadline, while preserving the normal
external-stop `.ok ()` mapping for `runCarriersWait: no result` and containing stop errors. -/
def stop (server : GatewayServer) : IO (Except IO.Error Unit) := do
  let startNs ← IO.monoNanosNow
  let deadlineNs := startNs + server.runner.shutdownDeadlineMs * 1000000
  let runnerOutcome ← try
      let report ← server.runner.shutdown
      pure (report, (none : Option String))
    catch error =>
      let remaining ←
        try server.runner.shutdownRemainingIds catch _ => pure []
      pure ({ complete := false, remaining := remaining }, some (toString error))
  try server.executor.stop catch _ => pure ()
  let outcome? ← awaitServerTaskBounded server.serverTask deadlineNs
  let runnerReport := runnerOutcome.1
  let runnerError? := runnerOutcome.2
  let runnerDiagnostic? : Option String :=
    if runnerReport.complete then
      match runnerError? with
      | some message => some s!"incomplete gateway shutdown: {message}"
      | none => none
    else
      some (runnerReport.diagnostic ++
        match runnerError? with
        | some message => s!" ({message})"
        | none => "")
  let serverDiagnostic? : Option String :=
    match outcome? with
    | none =>
        some s!"incomplete gateway server shutdown: server task did not finish within {server.runner.shutdownDeadlineMs} ms"
    | some _ => none
  match runnerDiagnostic?, serverDiagnostic? with
  | some runnerMessage, some serverMessage =>
      pure (.error (.userError s!"{runnerMessage}; {serverMessage}"))
  | some runnerMessage, none =>
      pure (.error (.userError runnerMessage))
  | none, some serverMessage =>
      pure (.error (.userError serverMessage))
  | none, none =>
      match outcome? with
      | some outcome =>
          -- The pinned group route has no stop token of its own; stopping its executor ends the
          -- carrier wait without a program result, which is the normal external-stop outcome.
          pure (match outcome with
            | .error (.userError message) =>
                if message == "runCarriersWait: no result" then .ok () else outcome
            | other => other)
      | none => pure (.error (.userError "incomplete gateway server shutdown"))

end GatewayServer

end Route

end LlmGatewayLeanin
