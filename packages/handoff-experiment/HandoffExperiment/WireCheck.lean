import Http
import Http.Server
import HttpServerLeanin
import LeanIn.Net.Tcp
import LeanIn.Runtime.Basic
import LeanIn.Runtime.Io
import LeanIn.Runtime.Net
import LeanIn.Sched.Executor
import LeanIn.Task.Basic
import LeanIn.Task.Sync
import Std.Sync.Mutex
import HandoffExperiment.Upstream
import HandoffExperiment.Wire

namespace HandoffExperiment.WireCheck

open Http
open Http.Server
open HttpServerLeanin
open HandoffExperiment

/-- Print one structured observable line. -/
def emit (name value : String) : IO Unit :=
  IO.println s!"{name}={value}"

def errorText : IO.Error → String
  | .userError message => "userError:" ++ message
  | other => toString other

def bytesText (bytes : ByteArray) : String :=
  match String.fromUTF8? bytes with
  | some text => text
  | none => reprStr (bytes.toList.map fun b => b.toNat)

def concatChunksList (chunks : List ByteArray) : ByteArray :=
  chunks.foldl (fun acc chunk => acc ++ chunk) ByteArray.empty

def concatChunksFrom (chunks : Array ByteArray) (start : Nat) : ByteArray :=
  concatChunksList (chunks.toList.drop start)

def markFailure (failed : IO.Ref (Array String)) (name : String) (condition : Bool) :
    IO Unit := do
  if !condition then
    failed.modify fun names => names.push name

def portOfAddress (address : Std.Net.SocketAddress) : Nat :=
  match address with
  | .v4 bound => bound.port.toNat
  | .v6 bound => bound.port.toNat

/-- Poll for the failing producer's parked flag. The loop runs on the check's own IO thread, never
on a pinned owner lane. -/
def waitForFlag (flag : IO.Ref Bool) : Nat → IO Bool
  | 0 => flag.get
  | n + 1 => do
      if ← flag.get then
        pure true
      else do
        IO.sleep 5
        waitForFlag flag n

/-! ## Route startup handshake -/

structure Announce where
  state : Std.Mutex (Option (Except IO.Error Std.Net.SocketAddress))
  cv : Std.Condvar

def Announce.new : IO Announce := do
  let state ← Std.Mutex.new (none : Option (Except IO.Error Std.Net.SocketAddress))
  let cv ← Std.Condvar.new
  pure { state := state, cv := cv }

def Announce.publish (announce : Announce) (address : Std.Net.SocketAddress) : IO Unit := do
  announce.state.atomically do
    if (← get).isNone then
      set (some (Except.ok address) : Option (Except IO.Error Std.Net.SocketAddress))
    announce.cv.notifyAll

def Announce.fail (announce : Announce) (error : IO.Error) : IO Unit := do
  announce.state.atomically do
    if (← get).isNone then
      set (some (Except.error error) : Option (Except IO.Error Std.Net.SocketAddress))
    announce.cv.notifyAll

def Announce.earlyCompletionError : IO.Error :=
  .userError "the route terminated before publishing its bound address"

def Announce.watch (announce : Announce)
    (server : Task (Except IO.Error (Except IO.Error Unit))) : IO Unit := do
  let _ ← IO.asTask (do
      match ← IO.wait server with
      | .ok (.ok ()) => Announce.fail announce Announce.earlyCompletionError
      | .ok (.error routeError) => Announce.fail announce routeError
      | .error error => Announce.fail announce error)
    Task.Priority.dedicated
  pure ()

def Announce.wait (announce : Announce) : IO (Except IO.Error Std.Net.SocketAddress) :=
  announce.state.atomicallyOnce announce.cv
    (pred := do return (← get).isSome)
    (k := do
      match ← get with
      | some outcome => return outcome
      | none =>
          return (Except.error (.userError "the route startup wait woke without a state")))

/-! ## Loopback client -/

def netErrorText : LeanIn.Net.Error → String
  | .connect message => s!"connect: {message}"
  | .dns message => s!"dns: {message}"
  | .deadline => "deadline"
  | .cancelled => "cancelled"
  | .busy => "busy"
  | .closed => "closed"
  | .io message => s!"io: {message}"

def liftNet {α : Type} (action : LeanIn.Task.EAsync LeanIn.Net.Error α) :
    LeanIn.Task.EAsync IO.Error α :=
  ⟨fun k ctx => action.step (fun result ctx' =>
    k (match result with
      | .ok value => .ok value
      | .error error => .error (.userError (netErrorText error))) ctx') ctx⟩

def readToEnd (client : LeanIn.Net.Tcp.Client) :
    LeanIn.Task.EAsync IO.Error ByteArray := do
  let mut wire := ByteArray.empty
  let mut reading := true
  while reading do
    match ← LeanIn.Net.Tcp.recv client 65536 with
    | none => reading := false
    | some bytes => wire := wire ++ bytes
  pure wire

def exchange (port : Nat) (request : ByteArray) :
    LeanIn.Task.EAsync IO.Error ByteArray := do
  let client ← liftNet (LeanIn.Net.Tcp.connectAddr (LeanIn.Runtime.loopback port.toUInt16))
  LeanIn.Net.Tcp.send client request
  readToEnd client

def runClientExchange (port : Nat) (request : ByteArray) :
    IO (Except IO.Error ByteArray) := do
  let clientExecutor ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  try
    LeanIn.Runtime.withCarrierLoop fun loop => do
      let result : Except IO.Error ByteArray ← try
        LeanIn.Runtime.runOn loop clientExecutor (exchange port request)
      catch error => pure (.error error)
      try clientExecutor.stop catch _ => pure ()
      pure result
  catch error =>
    try clientExecutor.stop catch _ => pure ()
    pure (.error error)

def rawGet (target : String) : ByteArray :=
  s!"GET {target} HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n".toUTF8

/-! ## Server wiring -/

def failAfterCommitError : IO.Error :=
  .userError "the producer failed after its committed chunk"

structure WireContext where
  head : StreamingResponseHead
  normalChunks : Array ByteArray
  failChunk : ByteArray
  siblingChunks : Array ByteArray
  failGate : LeanIn.Task.Sync.Channel Unit
  failParked : IO.Ref Bool
  normalWritten : IO.Ref (Array ByteArray)
  failWritten : IO.Ref (Array ByteArray)
  siblingWritten : IO.Ref (Array ByteArray)
  normalWriteOk : IO.Ref Bool
  failWriteOk : IO.Ref Bool
  siblingWriteOk : IO.Ref Bool
  failures : Std.Mutex (Array String)

def WireContext.new (head : StreamingResponseHead)
    (normalChunks : Array ByteArray) (failChunk : ByteArray)
    (siblingChunks : Array ByteArray) : IO WireContext := do
  let failGate ← LeanIn.Task.Sync.Channel.new Unit 1
  let failParked ← IO.mkRef false
  let normalWritten ← IO.mkRef (#[] : Array ByteArray)
  let failWritten ← IO.mkRef (#[] : Array ByteArray)
  let siblingWritten ← IO.mkRef (#[] : Array ByteArray)
  let normalWriteOk ← IO.mkRef true
  let failWriteOk ← IO.mkRef true
  let siblingWriteOk ← IO.mkRef true
  let failures ← Std.Mutex.new (#[] : Array String)
  pure
    { head := head, normalChunks := normalChunks, failChunk := failChunk
      siblingChunks := siblingChunks, failGate := failGate, failParked := failParked
      normalWritten := normalWritten, failWritten := failWritten
      siblingWritten := siblingWritten, normalWriteOk := normalWriteOk
      failWriteOk := failWriteOk, siblingWriteOk := siblingWriteOk, failures := failures }

def writeRecorded (sink : ResponseSink) (chunks : List ByteArray)
    (written : IO.Ref (Array ByteArray)) (writeOk : IO.Ref Bool) :
    LeanIn.Runtime.Pinned Unit :=
  match chunks with
  | [] => pure ()
  | chunk :: rest => do
      let status ← ResponseSink.write sink chunk
      LeanIn.Runtime.Pinned.liftIO do
        written.modify fun acc => acc.push chunk
        if status != ResponseSinkStatus.ok then
          writeOk.set false
      writeRecorded sink rest written writeOk

def WireContext.handler (ctx : WireContext) : PinnedResponsePlanHandler Unit :=
  fun () request => do
    if request.head.method != .get then
      throw (.userError "expected a GET request")
    match ← request.body.next with
    | .end => pure ()
    | _ => throw (.userError "expected a bodyless request")
    let target := request.head.target
    if target == "/normal" then do
      let producer : ResponseSink → LeanIn.Runtime.Pinned Unit := fun sink =>
        writeRecorded sink ctx.normalChunks.toList ctx.normalWritten ctx.normalWriteOk
      pure (.streaming ctx.head { trailers := #[], produce := producer })
    else if target == "/fail" then do
      let producer : ResponseSink → LeanIn.Runtime.Pinned Unit := fun sink => do
        let status ← ResponseSink.write sink ctx.failChunk
        LeanIn.Runtime.Pinned.liftIO do
          ctx.failWritten.modify fun acc => acc.push ctx.failChunk
          if status != ResponseSinkStatus.ok then
            ctx.failWriteOk.set false
          ctx.failParked.set true
        match ← LeanIn.Runtime.Pinned.awaitTask
            (LeanIn.Task.Sync.Channel.recv ctx.failGate) with
        | .value _ => pure ()
        | .closed => pure ()
        | .empty => throw (.userError "the producer release gate reported empty")
        throw failAfterCommitError
      pure (.streaming ctx.head { trailers := #[], produce := producer })
    else if target == "/sibling" then do
      let producer : ResponseSink → LeanIn.Runtime.Pinned Unit := fun sink =>
        writeRecorded sink ctx.siblingChunks.toList ctx.siblingWritten ctx.siblingWriteOk
      pure (.streaming ctx.head { trailers := #[], produce := producer })
    else
      throw (.userError s!"unexpected request target: {target}")

def WireContext.onBodyFailure (ctx : WireContext) : IO.Error → IO Unit :=
  fun error => do
    ctx.failures.atomically do
      set ((← get).push (errorText error))
    pure ()

/-! ## Strict parse analysis and reporting -/

structure CaptureReport where
  parse : String
  status : Nat := 0
  reasonPhrase : String := ""
  transferEncoding : String := ""
  decoded : ByteArray := ByteArray.empty
  decodedSize : Nat := 0
  trailersCount : Nat := 0
  trailingSize : Nat := 0
  terminalChunk : Bool := false
  detail : String := ""

def analyze (wire : ByteArray) : CaptureReport :=
  match HandoffExperiment.Wire.parse wire with
  | .error reason =>
      { parse := "error", detail := reason }
  | .ok parsed =>
      let values := HandoffExperiment.Wire.headerValues parsed.head.headers "transfer-encoding"
      let teText := if values.isEmpty then "" else String.intercalate "," values.toList
      match parsed.result with
      | .complete decoded trailers trailing =>
          { parse := "complete", status := parsed.head.status,
            reasonPhrase := parsed.head.reason, transferEncoding := teText,
            decoded := decoded, decodedSize := decoded.size,
            trailersCount := trailers.size, trailingSize := trailing.size,
            terminalChunk := true }
      | .incomplete decoded reason =>
          { parse := "incomplete", status := parsed.head.status,
            reasonPhrase := parsed.head.reason, transferEncoding := teText,
            decoded := decoded, decodedSize := decoded.size,
            terminalChunk := false, detail := reason }
      | .nonChunked framing body =>
          { parse := "non_chunked", status := parsed.head.status,
            reasonPhrase := parsed.head.reason, transferEncoding := teText,
            decoded := body, decodedSize := body.size, terminalChunk := false,
            detail := reprStr framing }
      | .malformed reason =>
          { parse := "malformed", status := parsed.head.status,
            reasonPhrase := parsed.head.reason, transferEncoding := teText,
            detail := reason }

def emitCapture (label : String) (capture : CaptureReport) : IO Unit := do
  emit (label ++ "_parse") capture.parse
  emit (label ++ "_status") (toString capture.status)
  emit (label ++ "_transfer_encoding")
    (if capture.transferEncoding.isEmpty then "none" else capture.transferEncoding)
  emit (label ++ "_decoded") (bytesText capture.decoded)
  emit (label ++ "_decoded_size") (toString capture.decodedSize)
  emit (label ++ "_trailers_count") (toString capture.trailersCount)
  emit (label ++ "_trailing_size") (toString capture.trailingSize)
  emit (label ++ "_terminal_chunk") (toString capture.terminalChunk)
  if capture.detail.isEmpty then
    pure ()
  else
    emit (label ++ "_detail") capture.detail

def checkComplete (failed : IO.Ref (Array String)) (label : String)
    (capture : CaptureReport) (expected : ByteArray) (chunkCount : Nat)
    (writeOk : Bool) : IO Unit := do
  markFailure failed s!"{label}_parse_complete" (capture.parse == "complete")
  markFailure failed s!"{label}_status_200" (capture.status == 200)
  markFailure failed s!"{label}_transfer_encoding_chunked"
    (capture.transferEncoding.trimAscii.toString.toLower == "chunked")
  markFailure failed s!"{label}_decoded_matches_written" (capture.decoded == expected)
  markFailure failed s!"{label}_trailing_empty" (capture.trailingSize == 0)
  markFailure failed s!"{label}_trailers_empty" (capture.trailersCount == 0)
  markFailure failed s!"{label}_terminal_chunk" capture.terminalChunk
  markFailure failed s!"{label}_chunk_count" (chunkCount == 2)
  markFailure failed s!"{label}_writes_ok" writeOk

/-! ## Check run -/

def run : IO UInt32 := do
  let stub ← Upstream.Stub.make
  let failChunk : ByteArray := "committed".toUTF8
  let siblingChunks : Array ByteArray := #["one".toUTF8, "two".toUTF8]
  let ctx ← WireContext.new stub.head stub.chunks failChunk siblingChunks
  let executor : LeanIn.Runtime.Executor 256 ←
    LeanIn.Sched.Executor.new LeanIn.Task.Item 256 4
  let announce ← Announce.new
  let server ← IO.asTask (do
      let (_carriers, outcome) ←
        HttpServerLeanin.serveH1CarrierGroupPinnedStreamingSink executor () 4
          (LeanIn.Runtime.loopback 0) (WireContext.handler ctx)
          (count? := some 4)
          (announce := fun address _ => Announce.publish announce address)
          (onBodyFailure := WireContext.onBodyFailure ctx)
      pure outcome) Task.Priority.dedicated
  Announce.watch announce server
  match ← Announce.wait announce with
  | .error error => do
      emit "route_startup" "error"
      emit "error" (errorText error)
      emit "check_passed" "false"
      try executor.stop catch _ => pure ()
      let _ ← IO.wait server
      pure 1
  | .ok address => do
      let port := portOfAddress address
      let failed ← IO.mkRef (#[] : Array String)

      -- Normal producer return: two chunks, no explicit end call.
      let normalExchange ← runClientExchange port (rawGet "/normal")
      let normalEof := match normalExchange with
        | .ok _ => true
        | .error _ => false
      let normalCapture := match normalExchange with
        | .ok wire => analyze wire
        | .error error => { parse := "client_error", detail := errorText error }
      let normalChunks ← ctx.normalWritten.get
      let normalExpected := concatChunksFrom normalChunks 0
      emit "normal_client_eof" (toString normalEof)
      emit "normal_chunks_written" (toString normalChunks.size)
      emitCapture "normal" normalCapture
      markFailure failed "normal_client_eof" normalEof
      markFailure failed "normal_expected_nonempty" (normalExpected.size > 0)
      checkComplete failed "normal" normalCapture normalExpected normalChunks.size
        (← ctx.normalWriteOk.get)

      -- Start the failing producer, wait until it has committed its chunk and is parked.
      let failTask ← IO.asTask (runClientExchange port (rawGet "/fail"))
        Task.Priority.dedicated
      let parked ← waitForFlag ctx.failParked 2000
      emit "fail_producer_parked" (toString parked)

      -- Sibling connection while the failing producer is held.
      let siblingDuringStart := (← ctx.siblingWritten.get).size
      let siblingDuringExchange ← runClientExchange port (rawGet "/sibling")
      let siblingDuringEof := match siblingDuringExchange with
        | .ok _ => true
        | .error _ => false
      let siblingDuringCapture := match siblingDuringExchange with
        | .ok wire => analyze wire
        | .error error => { parse := "client_error", detail := errorText error }
      let siblingDuringAll ← ctx.siblingWritten.get
      let siblingDuringWrittenChunks := siblingDuringAll.toList.drop siblingDuringStart
      let siblingDuringExpected := concatChunksList siblingDuringWrittenChunks
      emit "sibling_during_client_eof" (toString siblingDuringEof)
      emit "sibling_during_chunks_written" (toString siblingDuringWrittenChunks.length)
      emitCapture "sibling_during" siblingDuringCapture
      markFailure failed "sibling_during_client_eof" siblingDuringEof
      markFailure failed "sibling_during_expected_nonempty"
        (siblingDuringExpected.size > 0)
      checkComplete failed "sibling_during" siblingDuringCapture siblingDuringExpected
        siblingDuringWrittenChunks.length (← ctx.siblingWriteOk.get)

      -- Release the failing producer and read its committed connection to EOF.
      LeanIn.Task.Sync.Channel.close ctx.failGate
      let failWait ← IO.wait failTask
      let failExchange : Except IO.Error ByteArray :=
        match failWait with
        | .ok result => result
        | .error error => .error error
      let failEof := match failExchange with
        | .ok _ => true
        | .error _ => false
      let failCapture := match failExchange with
        | .ok wire => analyze wire
        | .error error => { parse := "client_error", detail := errorText error }
      let failChunks ← ctx.failWritten.get
      let failExpected := concatChunksFrom failChunks 0
      emit "fail_client_eof" (toString failEof)
      emit "fail_chunks_written" (toString failChunks.size)
      emitCapture "fail" failCapture
      markFailure failed "fail_client_eof" failEof
      markFailure failed "fail_expected_nonempty" (failExpected.size > 0)
      markFailure failed "fail_chunks_written_one" (failChunks.size == 1)
      markFailure failed "fail_parse_incomplete" (failCapture.parse == "incomplete")
      markFailure failed "fail_status_200" (failCapture.status == 200)
      markFailure failed "fail_decoded_matches_committed"
        (failCapture.decoded == failExpected)
      markFailure failed "fail_no_terminal_chunk" (!failCapture.terminalChunk)
      markFailure failed "fail_writes_ok" (← ctx.failWriteOk.get)

      -- Sibling connection after the failing producer has failed.
      let siblingAfterStart := (← ctx.siblingWritten.get).size
      let siblingAfterExchange ← runClientExchange port (rawGet "/sibling")
      let siblingAfterEof := match siblingAfterExchange with
        | .ok _ => true
        | .error _ => false
      let siblingAfterCapture := match siblingAfterExchange with
        | .ok wire => analyze wire
        | .error error => { parse := "client_error", detail := errorText error }
      let siblingAfterAll ← ctx.siblingWritten.get
      let siblingAfterWrittenChunks := siblingAfterAll.toList.drop siblingAfterStart
      let siblingAfterExpected := concatChunksList siblingAfterWrittenChunks
      emit "sibling_after_client_eof" (toString siblingAfterEof)
      emit "sibling_after_chunks_written" (toString siblingAfterWrittenChunks.length)
      emitCapture "sibling_after" siblingAfterCapture
      markFailure failed "sibling_after_client_eof" siblingAfterEof
      markFailure failed "sibling_after_expected_nonempty"
        (siblingAfterExpected.size > 0)
      checkComplete failed "sibling_after" siblingAfterCapture siblingAfterExpected
        siblingAfterWrittenChunks.length (← ctx.siblingWriteOk.get)

      let served : Except IO.Error Unit ← match ← IO.wait server with
        | .ok outcome => pure outcome
        | .error error => pure (.error error)
      try executor.stop catch _ => pure ()
      let routeOk := match served with
        | .ok () => true
        | .error _ => false
      let routeText := match served with
        | .ok () => "ok"
        | .error error => "error:" ++ errorText error
      emit "route_outcome" routeText
      let failureRecords ← ctx.failures.atomically (get)
      let failureMatches := match failureRecords.toList with
        | [only] => only == errorText failAfterCommitError
        | _ => false
      emit "on_body_failure_count" (toString failureRecords.size)
      emit "fail_on_body_failure_matches" (toString failureMatches)
      markFailure failed "route_outcome_ok" routeOk
      markFailure failed "on_body_failure_once" (failureRecords.size == 1)
      markFailure failed "fail_on_body_failure_matches" failureMatches
      markFailure failed "fail_parked_before_sibling" parked

      let failedNames ← failed.get
      emit "failed_assertions" (toString failedNames.size)
      for name in failedNames do
        IO.eprintln s!"failed assertion: {name}"
      emit "check_passed" (toString failedNames.isEmpty)
      pure (if failedNames.isEmpty then 0 else 1)

end HandoffExperiment.WireCheck

def main (_args : List String) : IO UInt32 := do
  let code ← HandoffExperiment.WireCheck.run
  LeanIn.Runtime.Io.stop
  pure code
