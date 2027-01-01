import Llm

open Llm
open Llm.Limits
open Llm.Usage
open Llm.Error
open Llm.Lifecycle
open Llm.Deployment
open Llm.Request

def ensure (cond : Bool) (msg : String) : IO Unit := do
  if !cond then
    throw <| IO.userError msg

def hasSubstring (haystack needle : String) : Bool :=
  (haystack.splitOn needle).length > 1

def observeFrom (limits : StreamLimits) (stream : String) : Llm.DeepSeek.ObserveSnapshot :=
  Llm.DeepSeek.observeEnd
    (Llm.DeepSeek.observeChunk limits Llm.DeepSeek.observeStart stream.toUTF8)

def main : IO Unit := do
  -- 1. Scanner snapshot exposes framing progress and observation truncation separately.
  let combinedText := "data: 1234567"
  let combinedChunk := combinedText.toUTF8
  ensure (combinedChunk.size == 13)
    s!"scanner combined: fixture size {combinedChunk.size}, expected 13"
  let combinedLimits : StreamLimits :=
    { maxResponseBytes := some 8, maxPendingEventBytes := 12 }
  let (stateC, eventsC) :=
    Llm.DeepSeek.Sse.foldChunk combinedLimits Llm.DeepSeek.Sse.empty [] combinedChunk
      (fun acc (event : Llm.DeepSeek.Sse.SseEvent) => event.data :: acc)
  ensure eventsC.isEmpty
    s!"scanner combined: optional events dispatched after observation stop: {repr eventsC}"
  let snapC := Llm.DeepSeek.Sse.snapshot (Llm.DeepSeek.Sse.finish stateC)
  ensure (snapC.observedBytes == 8)
    s!"scanner combined: observedBytes {snapC.observedBytes}, expected 8"
  ensure (snapC.framedBytes == 12)
    s!"scanner combined: framedBytes {snapC.framedBytes}, expected 12"
  ensure (snapC.breach == some (.pendingEventBytes 13 12))
    s!"scanner combined: breach {repr snapC.breach}, expected pendingEventBytes 13 12"
  ensure snapC.observationTruncated
    "scanner combined: observationTruncated is false"

  let okStream := "data: ok\n\n".toUTF8
  ensure (okStream.size == 10)
    s!"scanner normal: fixture size {okStream.size}, expected 10"
  let (stateN, eventsN) :=
    Llm.DeepSeek.Sse.foldChunk StreamLimits.default Llm.DeepSeek.Sse.empty [] okStream
      (fun acc (event : Llm.DeepSeek.Sse.SseEvent) => event.data :: acc)
  ensure (eventsN == ["ok"])
    s!"scanner normal: events {repr eventsN}, expected ok"
  let snapN := Llm.DeepSeek.Sse.snapshot (Llm.DeepSeek.Sse.finish stateN)
  ensure (snapN.observedBytes == 10)
    s!"scanner normal: observedBytes {snapN.observedBytes}, expected 10"
  ensure (snapN.framedBytes == snapN.observedBytes)
    s!"scanner normal: framedBytes {snapN.framedBytes} differs from observedBytes {snapN.observedBytes}"
  ensure (!snapN.observationTruncated)
    "scanner normal: observationTruncated is true"
  ensure (snapN.breach == none)
    s!"scanner normal: breach {repr snapN.breach}, expected none"

  let tieLimits : StreamLimits :=
    { maxResponseBytes := some 12, maxPendingEventBytes := 12 }
  let (stateT, _) :=
    Llm.DeepSeek.Sse.foldChunk tieLimits Llm.DeepSeek.Sse.empty () combinedChunk
      (fun acc (_ : Llm.DeepSeek.Sse.SseEvent) => acc)
  let snapT := Llm.DeepSeek.Sse.snapshot (Llm.DeepSeek.Sse.finish stateT)
  ensure (snapT.observedBytes == 12)
    s!"scanner tie: observedBytes {snapT.observedBytes}, expected 12"
  ensure (snapT.framedBytes == 12)
    s!"scanner tie: framedBytes {snapT.framedBytes}, expected 12"
  ensure (snapT.breach == some (.pendingEventBytes 13 12))
    s!"scanner tie: breach {repr snapT.breach}, expected pendingEventBytes 13 12"
  ensure (!snapT.observationTruncated)
    "scanner tie: observationTruncated is true"

  -- 2. Framed-event routing delivers events that complete after observation stop to the
  -- framed callback and leaves the active callback untouched.
  let framedLimits : StreamLimits :=
    { maxResponseBytes := some 8, maxPendingEventBytes := 1000 }
  let (_, accF1) :=
    Llm.DeepSeek.Sse.foldChunkFramed framedLimits Llm.DeepSeek.Sse.empty
      (([] : List String), ([] : List String)) okStream
      (fun (active, framed) (event : Llm.DeepSeek.Sse.SseEvent) =>
        (event.data :: active, framed))
      (fun (active, framed) (event : Llm.DeepSeek.Sse.SseEvent) =>
        (active, event.data :: framed))
  ensure accF1.1.isEmpty
    s!"framed route: active events {repr accF1.1}, expected none after observation stop"
  ensure (accF1.2 == ["ok"])
    s!"framed route: framed events {repr accF1.2}, expected ok"

  let activeLimits : StreamLimits :=
    { maxResponseBytes := some 10, maxPendingEventBytes := 1000 }
  let (_, accF2) :=
    Llm.DeepSeek.Sse.foldChunkFramed activeLimits Llm.DeepSeek.Sse.empty
      (([] : List String), ([] : List String)) okStream
      (fun (active, framed) (event : Llm.DeepSeek.Sse.SseEvent) =>
        (event.data :: active, framed))
      (fun (active, framed) (event : Llm.DeepSeek.Sse.SseEvent) =>
        (active, event.data :: framed))
  ensure (accF2.1 == ["ok"])
    s!"active route: active events {repr accF2.1}, expected ok"
  ensure accF2.2.isEmpty
    s!"active route: framed events {repr accF2.2}, expected none"

  -- 3. Observer snapshot exposes observation truncation separately from any breach.
  let usageEvent :=
    "data: {\"model\":\"deepseek-chat\",\"choices\":[],\"usage\":{\"prompt_tokens\":11,\"completion_tokens\":7,\"total_tokens\":18}}\n\n"
  let usageBytes := usageEvent.toUTF8
  ensure (usageBytes.size == 115)
    s!"observe: usage fixture size {usageBytes.size}, expected 115"
  let doneEvent := "data: [DONE]\n\n"
  ensure (doneEvent.toUTF8.size == 14)
    s!"observe: done fixture size {doneEvent.toUTF8.size}, expected 14"
  let cappedLimits : StreamLimits :=
    { maxResponseBytes := some 115, maxPendingEventBytes := 1000 }

  let midCapLimits : StreamLimits :=
    { maxResponseBytes := some 3, maxPendingEventBytes := 1000 }
  let midCapSnap := observeFrom midCapLimits "data: ok\n\n"
  ensure (midCapSnap.breach == none)
    s!"observe mid-cap: breach {repr midCapSnap.breach}, expected none"
  ensure midCapSnap.observationTruncated
    "observe mid-cap: observationTruncated is false"
  ensure (midCapSnap.observedBytes == 3)
    s!"observe mid-cap: observedBytes {midCapSnap.observedBytes}, expected 3"

  let normalSnap := observeFrom StreamLimits.default (usageEvent ++ doneEvent)
  ensure (normalSnap.breach == none)
    s!"observe normal: breach {repr normalSnap.breach}, expected none"
  ensure (!normalSnap.observationTruncated)
    "observe normal: observationTruncated is true"
  ensure normalSnap.done
    "observe normal: done is false"
  ensure (Llm.DeepSeek.classifyCleanEnd normalSnap == .success)
    s!"observe normal: classification {repr (Llm.DeepSeek.classifyCleanEnd normalSnap)}, expected success"
  ensure (normalSnap.usage.availability == .complete)
    s!"observe normal: usage availability {repr normalSnap.usage.availability}, expected complete"

  let pendingLimits : StreamLimits :=
    { StreamLimits.default with maxPendingEventBytes := 4 }
  let pendingSnap := observeFrom pendingLimits "data: ok\n\n"
  ensure (pendingSnap.breach == some (.pendingEventBytes 5 4))
    s!"observe pending-only: breach {repr pendingSnap.breach}, expected pendingEventBytes 5 4"
  ensure (!pendingSnap.observationTruncated)
    "observe pending-only: observationTruncated is true"

  let cappedDoneSnap := observeFrom cappedLimits (usageEvent ++ doneEvent)
  ensure (cappedDoneSnap.breach == none)
    s!"observe capped done: breach {repr cappedDoneSnap.breach}, expected none"
  ensure cappedDoneSnap.done
    "observe capped done: done is false"
  ensure cappedDoneSnap.observationTruncated
    "observe capped done: observationTruncated is false"
  ensure (cappedDoneSnap.observedBytes == 115)
    s!"observe capped done: observedBytes {cappedDoneSnap.observedBytes}, expected 115"
  ensure (Llm.DeepSeek.classifyCleanEnd cappedDoneSnap == .success)
    s!"observe capped done: classification {repr (Llm.DeepSeek.classifyCleanEnd cappedDoneSnap)}, expected success"
  ensure (cappedDoneSnap.usage.availability == .partial)
    s!"observe capped done: usage availability {repr cappedDoneSnap.usage.availability}, expected partial"

  let providerBodyMarker := "SECRET_PROVIDER_BODY"
  let trailingErrorEvent :=
    "data: {\"error\":{\"code\":\"overloaded\",\"message\":\"" ++ providerBodyMarker ++
      "\"}}\n\n"
  let trailingStream := usageEvent ++ trailingErrorEvent
  let truncatedSnap := observeFrom cappedLimits trailingStream
  ensure (truncatedSnap.breach == none)
    s!"observe truncated: breach {repr truncatedSnap.breach}, expected none"
  ensure (!truncatedSnap.done)
    "observe truncated: done is true"
  ensure truncatedSnap.observationTruncated
    "observe truncated: observationTruncated is false"
  ensure (truncatedSnap.observedBytes == 115)
    s!"observe truncated: observedBytes {truncatedSnap.observedBytes}, expected 115"
  ensure (Llm.DeepSeek.classifyCleanEnd truncatedSnap == .truncated)
    s!"observe truncated: classification {repr (Llm.DeepSeek.classifyCleanEnd truncatedSnap)}, expected truncated"
  ensure (truncatedSnap.usage.availability == .partial)
    s!"observe truncated: usage availability {repr truncatedSnap.usage.availability}, expected partial"
  ensure (!truncatedSnap.sawErrorEvent)
    "observe truncated: post-cap error event was parsed"
  ensure (truncatedSnap.invalidEventCount == 0)
    s!"observe truncated: invalidEventCount {truncatedSnap.invalidEventCount}, expected 0"

  -- 4. Lifecycle observation copies observationTruncated independently of outcome and
  -- remains payload-free.
  let payloadMarker := "SECRET_PAYLOAD_MARKER"
  let credentialMarker := "Bearer SECRET_CREDENTIAL_MARKER"
  let requestBodyString :=
    "{\"model\":\"deepseek-chat\",\"messages\":[{\"role\":\"user\",\"content\":\"" ++
      payloadMarker ++ " " ++ credentialMarker ++ "\"}],\"stream\":true}"
  let input : RequestInput := {
    provider := ProviderId.deepSeek
    operation := .chatCompletions
    body := requestBodyString.toUTF8
  }
  let admitted ←
    match Llm.Request.admit RequestLimits.default input with
    | .ok value => pure value
    | .error error => throw <| IO.userError s!"admission failed: {repr error}"
  let requestSummary := Llm.Request.summary admitted

  let cappedOutcome := Llm.DeepSeek.classifyCleanEnd cappedDoneSnap
  ensure (cappedOutcome == .success)
    s!"lifecycle success: outcome {repr cappedOutcome}, expected success"
  let cappedObservation := Observation.ofAttempt requestSummary none .relay
    cappedOutcome cappedDoneSnap none
  ensure cappedObservation.observationTruncated
    "lifecycle success: observationTruncated is false"
  ensure (cappedObservation.observationTruncated == cappedDoneSnap.observationTruncated)
    "lifecycle success: observationTruncated differs from snapshot"
  ensure (cappedObservation.outcome == .success)
    s!"lifecycle success: outcome {repr cappedObservation.outcome}, expected success"

  let cleanOutcome := Llm.DeepSeek.classifyCleanEnd normalSnap
  ensure (cleanOutcome == .success)
    s!"lifecycle clean: outcome {repr cleanOutcome}, expected success"
  let cleanObservation := Observation.ofAttempt requestSummary none .owner
    cleanOutcome normalSnap none
  ensure (!cleanObservation.observationTruncated)
    "lifecycle clean: observationTruncated is true"
  ensure (cleanObservation.observationTruncated == normalSnap.observationTruncated)
    "lifecycle clean: observationTruncated differs from snapshot"
  ensure (cleanObservation.outcome == .success)
    s!"lifecycle clean: outcome {repr cleanObservation.outcome}, expected success"

  let pendingOutcome := Llm.DeepSeek.classifyCleanEnd pendingSnap
  let pendingObservation := Observation.ofAttempt requestSummary none .owner
    pendingOutcome pendingSnap none
  ensure (!pendingObservation.observationTruncated)
    "lifecycle pending-only: observationTruncated is true"
  ensure (pendingObservation.observationTruncated == pendingSnap.observationTruncated)
    "lifecycle pending-only: observationTruncated differs from snapshot"

  let truncatedOutcome := Llm.DeepSeek.classifyCleanEnd truncatedSnap
  ensure (truncatedOutcome == .truncated)
    s!"lifecycle truncated: outcome {repr truncatedOutcome}, expected truncated"
  let truncatedObservation := Observation.ofAttempt requestSummary none .relay
    truncatedOutcome truncatedSnap none
  ensure truncatedObservation.observationTruncated
    "lifecycle truncated: observationTruncated is false"
  ensure (truncatedObservation.observationTruncated == truncatedSnap.observationTruncated)
    "lifecycle truncated: observationTruncated differs from snapshot"
  ensure (truncatedObservation.outcome == .truncated)
    s!"lifecycle truncated: outcome {repr truncatedObservation.outcome}, expected truncated"

  ensure (hasSubstring requestBodyString payloadMarker)
    "control: request body does not contain SECRET_PAYLOAD_MARKER"
  ensure (hasSubstring requestBodyString credentialMarker)
    "control: request body does not contain Bearer SECRET_CREDENTIAL_MARKER"
  ensure (hasSubstring trailingStream providerBodyMarker)
    "control: raw stream does not contain SECRET_PROVIDER_BODY"
  let renderedCapped := s!"{repr cappedObservation}"
  let renderedTruncated := s!"{repr truncatedObservation}"
  ensure (hasSubstring renderedCapped "deepseek-chat")
    "positive rendering control: capped observation rendering lacks deepseek-chat"
  ensure (hasSubstring renderedTruncated "deepseek-chat")
    "positive rendering control: truncated observation rendering lacks deepseek-chat"
  for (label, text) in [("capped", renderedCapped), ("truncated", renderedTruncated)] do
    ensure (!hasSubstring text payloadMarker)
      s!"{label}: observation leaks SECRET_PAYLOAD_MARKER"
    ensure (!hasSubstring text credentialMarker)
      s!"{label}: observation leaks Bearer SECRET_CREDENTIAL_MARKER"
    ensure (!hasSubstring text providerBodyMarker)
      s!"{label}: observation leaks SECRET_PROVIDER_BODY"
    ensure (!hasSubstring text "Authorization")
      s!"{label}: observation contains Authorization"
    ensure (!hasSubstring text "Bearer")
      s!"{label}: observation contains Bearer"
    ensure (!hasSubstring text "https://")
      s!"{label}: observation contains an https:// URL"

  IO.println "C14b: PASS"
