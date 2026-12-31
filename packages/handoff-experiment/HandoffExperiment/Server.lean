import Http
import Http.Server
import HttpServerLeanin
import LeanIn.Runtime.Basic
import LeanIn.Runtime.Net
import LeanIn.Task.Basic
import LeanIn.Task.Sync
import Std.Sync.Mutex
import HandoffExperiment.Owner
import HandoffExperiment.Upstream

open Http
open Http.Server
open HttpServerLeanin

namespace HandoffExperiment

/-- Write each deterministic chunk through the response sink in order. -/
def writeChunks (sink : ResponseSink) (chunks : List ByteArray) :
    LeanIn.Runtime.Pinned Unit :=
  match chunks with
  | [] => pure ()
  | chunk :: rest => do
      let _ ← ResponseSink.write sink chunk
      writeChunks sink rest

/-- Wrap a producer body in the owner transitions: only the first producer entry runs the body,
a normal return records `.completed`, and a thrown body records `.failed` and rethrows so the
route closes the committed stream without a terminal chunk. -/
def wrapProducer (owner : Owner) (exchange : Exchange)
    (onStart : IO Unit) (body : ResponseSink → LeanIn.Runtime.Pinned Unit) :
    ResponseSink → LeanIn.Runtime.Pinned Unit :=
  fun sink => do
    let entered ← LeanIn.Runtime.Pinned.liftIO (Owner.enterProducer owner exchange)
    if entered then do
      let result : Except IO.Error Unit ←
        try
          LeanIn.Runtime.Pinned.liftIO onStart
          body sink
          pure (.ok ())
        catch error =>
          pure (.error error)
      match result with
      | .ok () =>
          LeanIn.Runtime.Pinned.liftIO (Owner.finish owner exchange .completed)
      | .error error => do
          LeanIn.Runtime.Pinned.liftIO
            (Owner.finish owner exchange (.failed (describeError error)))
          throw error
    else
      pure ()

/-- Per-server wiring for the head-write failure experiment: the owner, the stub upstream
response, the ready marker path, the async release gate, and the observable refs. -/
structure ExperimentContext where
  /-- The exchange owner shared by the handler and body-failure callback. -/
  owner : Owner
  /-- The in-process upstream response head and deterministic chunks. -/
  upstream : Upstream.Stub
  /-- The async gate the handler waits on after publishing the ready marker. -/
  gate : LeanIn.Task.Sync.Channel Unit
  /-- The file the handler writes once it is parked at the gate. -/
  readyPath : String
  /-- How many times the route invoked the handler. -/
  handlerRuns : IO.Ref Nat
  /-- How many times a producer body ran. -/
  producerRuns : IO.Ref Nat
  /-- Per-request serial used to derive an exchange key. -/
  nextSerial : IO.Ref Nat
  /-- Errors reported to the route's body-failure callback. -/
  failures : Std.Mutex (Array String)

/-- Create a server wiring value for `owner` and the stub `upstream`. The release gate has
capacity one and starts empty, so the handler parks until the gate is closed. -/
def ExperimentContext.new (owner : Owner) (upstream : Upstream.Stub)
    (readyPath : String) : IO ExperimentContext := do
  let gate ← LeanIn.Task.Sync.Channel.new Unit 1
  let handlerRuns ← IO.mkRef (0 : Nat)
  let producerRuns ← IO.mkRef (0 : Nat)
  let nextSerial ← IO.mkRef (0 : Nat)
  let failures ← Std.Mutex.new (#[] : Array String)
  pure { owner := owner, upstream := upstream, gate := gate, readyPath := readyPath
         handlerRuns := handlerRuns, producerRuns := producerRuns, nextSerial := nextSerial
         failures := failures }

/-- The handler: require a bodyless GET, claim one exchange, publish the ready marker, await the
async release gate without blocking a pinned lane, then return the stub's streaming plan with a
producer wrapped in the owner transitions. -/
def ExperimentContext.handler (ctx : ExperimentContext) : PinnedResponsePlanHandler Unit :=
  fun () request => do
    LeanIn.Runtime.Pinned.liftIO (ctx.handlerRuns.modify fun n => n + 1)
    if request.head.method != .get then
      throw (.userError s!"expected a GET request, got {Http.Method.toString request.head.method}")
    match ← request.body.next with
    | .end => pure ()
    | _ => throw (.userError "expected a bodyless request")
    let serial ← LeanIn.Runtime.Pinned.liftIO
      (ctx.nextSerial.modifyGet fun n => (n, n + 1))
    let key := s!"exchange-{serial}"
    match ← LeanIn.Runtime.Pinned.liftIO (Owner.claim ctx.owner key) with
    | none => throw (.userError s!"the exchange owner refused the claim for {key}")
    | some exchange => do
        LeanIn.Runtime.Pinned.liftIO (IO.FS.writeFile ctx.readyPath "ready")
        match ← LeanIn.Runtime.Pinned.awaitTask
            (LeanIn.Task.Sync.Channel.recv ctx.gate) with
        | .value _ => pure ()
        | .closed => pure ()
        | .empty => throw (.userError "the head-failure gate reported empty")
        let producer := wrapProducer ctx.owner exchange
          (ctx.producerRuns.modify fun n => n + 1)
          (fun sink => writeChunks sink ctx.upstream.chunks.toList)
        pure (.streaming ctx.upstream.head { trailers := #[], produce := producer })

/-- Record the route's contained failure and reap any still-claimed exchange. Runs on the
connection owner lane and awaits nothing. -/
def ExperimentContext.onBodyFailure (ctx : ExperimentContext) : IO.Error → IO Unit :=
  fun error => do
    ctx.failures.atomically do
      set ((← get).push (describeError error))
    let _ ← Owner.reapAbandoned ctx.owner
    pure ()

/-- Snapshot the errors reported to the body-failure callback. -/
def ExperimentContext.failureRecords (ctx : ExperimentContext) : IO (Array String) :=
  ctx.failures.atomically do
    pure (← get)

end HandoffExperiment
