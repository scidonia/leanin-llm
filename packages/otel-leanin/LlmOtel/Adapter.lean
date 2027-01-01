import Llm.Instrumentation
import LlmOtel.Config
import LlmOtel.Queue
import LlmOtel.Attributes
import Otel
import Std.Sync

/-!
# `LlmOtel.Adapter`

The OpenTelemetry adapter over the `Llm.Instrumentation.Hooks` surface. Ingress-start and
attempt-start callbacks start live spans through the configured telemetry bundle's tracer and
return opaque handles carrying unique tokens; the matching end callbacks resolve and remove the
stored span by that token, record closed attributes and status, and end the span exactly once.
Attempt spans are children of the ingress span resolved from the parent handle token. Duplicate,
unknown and default handles are no-ops, every callback contains its own exceptions, and
`Config.httpSpansEnabled = true` suppresses span starts while keeping the hooks callable.

`Adapter.create` creates the six usage counter instruments from the supplied meter at creation
time and installs the bounded terminal-emission queue of `Config.queueCapacity`. Each terminal
attempt observation is reduced to closed `TerminalFacts` and enqueued after the attempt span ends;
the queue worker records owner-role usage counter increments for known counts and one structured
log record with fixed body, closed severity and closed attributes plus the valid attempt span
context. Relay-role observations emit span and log terminal facts without token counter
increments. `Adapter.stats`, `flush` and `shutdown` delegate to that queue and never flush or shut
down the application-owned telemetry handles.

The handle table is mutex-protected and token allocation is monotonic and collision-checked, so
concurrent exchanges never cross-correlate handles or parent contexts.
-/

namespace LlmOtel

open Llm.Instrumentation
open Llm.Lifecycle
open Llm.Deployment
open Otel

private structure UsageCounters where
  input : Otel.Counter
  output : Otel.Counter
  totalReported : Otel.Counter
  cacheRead : Otel.Counter
  cacheWrite : Otel.Counter
  reasoning : Otel.Counter

private structure IngressEntry where
  span : Span

private structure AttemptEntry where
  span : Span
  mode : Mode

private structure AdapterState where
  nextToken : USize := 1
  ingressEntries : List (USize × IngressEntry) := []
  attemptEntries : List (USize × AttemptEntry) := []

private structure AdapterImpl where
  config : Config
  telemetry : Otel.Telemetry
  table : Std.Mutex AdapterState
  counters : UsageCounters
  queue : Otel.ExportQueue TerminalFacts
  hooks : Llm.Instrumentation.Hooks

/-- The opaque adapter value: a validated configuration, the telemetry bundle it was created
with, its mutex-protected handle table, its usage counters, its bounded terminal-emission queue
and the hook callbacks bound to them. -/
@[irreducible] def Adapter : Type := AdapterImpl

private def mkAdapter (config : Config) (telemetry : Otel.Telemetry)
    (table : Std.Mutex AdapterState) (counters : UsageCounters)
    (queue : Otel.ExportQueue TerminalFacts) (hooks : Llm.Instrumentation.Hooks) : Adapter := by
  unfold Adapter
  exact { config := config, telemetry := telemetry, table := table, counters := counters, queue := queue, hooks := hooks }

private def adapterImpl (adapter : Adapter) : AdapterImpl := by
  unfold Adapter at adapter
  exact adapter

/-- Allocate a token that is not currently present in either handle table; the counter is
monotonic under the enclosing mutex transaction. -/
private partial def allocateToken (state : AdapterState) : USize × AdapterState :=
  let candidate := state.nextToken
  let nextState := { state with nextToken := candidate + 1 }
  if state.ingressEntries.any (fun entry => entry.1 == candidate) ||
      state.attemptEntries.any (fun entry => entry.1 == candidate) then
    allocateToken nextState
  else
    (candidate, nextState)

private def resolveParent? (state : AdapterState) (parent : Option IngressHandle) :
    Option SpanContext :=
  match parent with
  | none => none
  | some handle =>
      match IngressHandle.token? handle with
      | none => none
      | some token =>
          match state.ingressEntries.find? (fun entry => entry.1 == token) with
          | none => none
          | some entry =>
              let context := entry.2.span.context
              if context.isValid then some context else none

private def startIngress (config : Config) (telemetry : Otel.Telemetry)
    (table : Std.Mutex AdapterState) (facts : IngressFacts) : IO IngressHandle := do
  if config.httpSpansEnabled then
    pure IngressHandle.none
  else
    let span ← telemetry.tracer.startSpan "llm.ingress" none .server
      (ingressStartAttributes facts)
    try
      let token ← table.atomically do
        let state ← get
        let (token, state) := allocateToken state
        set { state with
          ingressEntries := (token, { span := span }) :: state.ingressEntries }
        pure token
      pure (IngressHandle.ofToken token)
    catch _ =>
      try span.endSpan catch _ => pure ()
      pure IngressHandle.none

private def finishIngress (table : Std.Mutex AdapterState) (handle : IngressHandle)
    (facts : IngressEndFacts) : IO Unit := do
  match IngressHandle.token? handle with
  | none => pure ()
  | some token =>
      let entry? ← table.atomically do
        let state ← get
        match state.ingressEntries.find? (fun entry => entry.1 == token) with
        | none => pure none
        | some entry =>
            set { state with
              ingressEntries :=
                state.ingressEntries.filter (fun candidate => candidate.1 != token) }
            pure (some entry.2)
      match entry? with
      | none => pure ()
      | some entry =>
          try
            entry.span.recordAttributes (ingressEndAttributes facts)
            entry.span.setStatus (ingressEndStatus facts)
          catch _ =>
            pure ()
          try
            entry.span.endSpan
          catch _ =>
            pure ()

private def startAttempt (config : Config) (telemetry : Otel.Telemetry)
    (table : Std.Mutex AdapterState) (facts : AttemptFacts) : IO AttemptHandle := do
  if config.httpSpansEnabled then
    pure AttemptHandle.none
  else
    let parent? ← table.atomically do
      let state ← get
      pure (resolveParent? state facts.parent)
    let span ← telemetry.tracer.startSpan "llm.attempt" parent? .client
      (attemptStartAttributes config facts)
    try
      let token ← table.atomically do
        let state ← get
        let (token, state) := allocateToken state
        set { state with
          attemptEntries :=
            (token, { span := span, mode := facts.mode }) :: state.attemptEntries }
        pure token
      pure (AttemptHandle.ofToken token)
    catch _ =>
      try span.endSpan catch _ => pure ()
      pure AttemptHandle.none

private def recordCounter (counter : Otel.Counter) (value : Option Nat)
    (attributes : Attributes) : IO Unit := do
  match value with
  | none => pure ()
  | some n => Otel.Counter.addInt counter (Int.ofNat n) attributes

private def recordUsageCounters (counters : UsageCounters) (counts : TerminalCounts)
    (attributes : Attributes) : IO Unit := do
  recordCounter counters.input counts.input attributes
  recordCounter counters.output counts.output attributes
  recordCounter counters.totalReported counts.totalReported attributes
  recordCounter counters.cacheRead counts.cacheRead attributes
  recordCounter counters.cacheWrite counts.cacheWrite attributes
  recordCounter counters.reasoning counts.reasoning attributes

private def consumeTerminal (telemetry : Otel.Telemetry) (counters : UsageCounters) :
    List TerminalFacts → IO Unit := fun factsList => do
  for facts in factsList do
    if facts.usageRole == .owner then
      recordUsageCounters counters facts.counts facts.attributes
    telemetry.logger.log facts.severity (.string terminalLogBody) facts.attributes
      none none facts.spanContext

private def enqueueTerminal (config : Config) (queue : Otel.ExportQueue TerminalFacts)
    (mode : Option Mode) (spanContext : Option SpanContext)
    (observation : Llm.Lifecycle.Observation) : IO Unit := do
  let facts := terminalFacts config observation mode spanContext
  let _ ← queue.enqueue facts
  pure ()

private def finishAttempt (config : Config) (queue : Otel.ExportQueue TerminalFacts)
    (table : Std.Mutex AdapterState) (handle : AttemptHandle)
    (observation : Llm.Lifecycle.Observation) : IO Unit := do
  match AttemptHandle.token? handle with
  | none =>
      if config.httpSpansEnabled then
        try
          enqueueTerminal config queue none none observation
        catch _ =>
          pure ()
      else
        pure ()
  | some token =>
      let entry? ← table.atomically do
        let state ← get
        match state.attemptEntries.find? (fun entry => entry.1 == token) with
        | none => pure none
        | some entry =>
            set { state with
              attemptEntries :=
                state.attemptEntries.filter (fun candidate => candidate.1 != token) }
            pure (some entry.2)
      match entry? with
      | none => pure ()
      | some entry =>
          try
            entry.span.recordAttributes (attemptEndAttributes config observation)
            entry.span.setStatus (attemptEndStatus observation)
          catch _ =>
            pure ()
          try
            entry.span.endSpan
          catch _ =>
            pure ()
          let spanContext? :=
            if entry.span.context.isValid then some entry.span.context else none
          try
            enqueueTerminal config queue (some entry.mode) spanContext? observation
          catch _ =>
            pure ()

namespace Adapter

/-- Create an adapter for a validated configuration and the application's telemetry bundle. The
usage counter instruments are created from `telemetry.meter` at creation time and the bounded
terminal-emission queue of `config.queueCapacity` is installed; the hooks bind to the supplied
tracer, logger and counters, and no exporter or telemetry handle lifecycle is owned here. -/
def create (config : Config) (telemetry : Otel.Telemetry) : IO Adapter := do
  let inputCounter ← telemetry.meter.counter counterInputTokens
    ({} : Otel.InstrumentOptions)
  let outputCounter ← telemetry.meter.counter counterOutputTokens
    ({} : Otel.InstrumentOptions)
  let totalReportedCounter ← telemetry.meter.counter counterTotalReportedTokens
    ({} : Otel.InstrumentOptions)
  let cacheReadCounter ← telemetry.meter.counter counterCacheReadTokens
    ({} : Otel.InstrumentOptions)
  let cacheWriteCounter ← telemetry.meter.counter counterCacheWriteTokens
    ({} : Otel.InstrumentOptions)
  let reasoningCounter ← telemetry.meter.counter counterReasoningTokens
    ({} : Otel.InstrumentOptions)
  let counters : UsageCounters :=
    { input := inputCounter
      output := outputCounter
      totalReported := totalReportedCounter
      cacheRead := cacheReadCounter
      cacheWrite := cacheWriteCounter
      reasoning := reasoningCounter }
  let queue ← Queue.boundedExportQueue config.queueCapacity (consumeTerminal telemetry counters)
  let table ← Std.Mutex.new ({} : AdapterState)
  let hooks : Llm.Instrumentation.Hooks := {
    ingressStart := fun facts => do
      try
        startIngress config telemetry table facts
      catch _ =>
        pure IngressHandle.none
    ingressEnd := fun handle facts => do
      try
        finishIngress table handle facts
      catch _ =>
        pure ()
    attemptStart := fun facts => do
      try
        startAttempt config telemetry table facts
      catch _ =>
        pure AttemptHandle.none
    attemptEnd := fun handle observation => do
      try
        finishAttempt config queue table handle observation
      catch _ =>
        pure () }
  pure (mkAdapter config telemetry table counters queue hooks)

/-- The four lifecycle hook callbacks bound to this adapter. -/
def hooks (adapter : Adapter) : Llm.Instrumentation.Hooks :=
  (adapterImpl adapter).hooks

/-- The adapter's bounded terminal-emission queue statistics. -/
def stats (adapter : Adapter) : IO Otel.ExportQueueStats :=
  (adapterImpl adapter).queue.stats

/-- Wait for accepted terminal-emission tasks; telemetry handles are not flushed. -/
def flush (adapter : Adapter) : IO Unit :=
  (adapterImpl adapter).queue.flush

/-- Stop the adapter's terminal-emission worker after draining accepted tasks; idempotent, and
never a shutdown of the application-owned telemetry handles. -/
def shutdown (adapter : Adapter) : IO Unit :=
  (adapterImpl adapter).queue.shutdown

end Adapter

end LlmOtel
