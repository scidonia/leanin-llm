import Llm.Instrumentation
import LlmOtel.Config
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

The handle table is mutex-protected and token allocation is monotonic and collision-checked, so
concurrent exchanges never cross-correlate handles or parent contexts.
-/

namespace LlmOtel

open Llm.Instrumentation
open Llm.Lifecycle
open Otel

private structure IngressEntry where
  span : Span

private structure AttemptEntry where
  span : Span

private structure AdapterState where
  nextToken : USize := 1
  ingressEntries : List (USize × IngressEntry) := []
  attemptEntries : List (USize × AttemptEntry) := []

private structure AdapterImpl where
  config : Config
  telemetry : Otel.Telemetry
  table : Std.Mutex AdapterState
  hooks : Llm.Instrumentation.Hooks

/-- The opaque adapter value: a validated configuration, the telemetry bundle it was created
with, its mutex-protected handle table and the hook callbacks bound to them. -/
@[irreducible] def Adapter : Type := AdapterImpl

private def mkAdapter (config : Config) (telemetry : Otel.Telemetry)
    (table : Std.Mutex AdapterState) (hooks : Llm.Instrumentation.Hooks) : Adapter := by
  unfold Adapter
  exact { config := config, telemetry := telemetry, table := table, hooks := hooks }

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
          attemptEntries := (token, { span := span }) :: state.attemptEntries }
        pure token
      pure (AttemptHandle.ofToken token)
    catch _ =>
      try span.endSpan catch _ => pure ()
      pure AttemptHandle.none

private def finishAttempt (config : Config) (table : Std.Mutex AdapterState)
    (handle : AttemptHandle) (observation : Llm.Lifecycle.Observation) : IO Unit := do
  match AttemptHandle.token? handle with
  | none => pure ()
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

namespace Adapter

/-- Create an adapter for a validated configuration and the application's telemetry bundle. No
worker thread, queue or telemetry handle is installed by the adapter; the hooks bind directly to
the supplied tracer. -/
def create (config : Config) (telemetry : Otel.Telemetry) : IO Adapter := do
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
        finishAttempt config table handle observation
      catch _ =>
        pure () }
  pure (mkAdapter config telemetry table hooks)

/-- The four lifecycle hook callbacks bound to this adapter. -/
def hooks (adapter : Adapter) : Llm.Instrumentation.Hooks :=
  (adapterImpl adapter).hooks

/-- The adapter's terminal-emission queue statistics. Until the bounded terminal-emission queue
is installed, no terminal task is queued and the default (zero-valued) statistics are reported. -/
def stats (_adapter : Adapter) : IO Otel.ExportQueueStats :=
  pure {}

/-- Wait for accepted terminal-emission tasks; a no-op until the bounded queue is installed. -/
def flush (_adapter : Adapter) : IO Unit :=
  pure ()

/-- Stop the adapter's worker; a no-op until the bounded queue is installed, and never a
shutdown of the application-owned telemetry handles. -/
def shutdown (_adapter : Adapter) : IO Unit :=
  pure ()

end Adapter

end LlmOtel
