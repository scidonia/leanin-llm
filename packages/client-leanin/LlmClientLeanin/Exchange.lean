import Http.Value
import Http.Client.Config
import Http.Protocol
import Http.Policy.Retry
import Http.Session
import Http.Session.Transport
import LeanIn.Runtime.Basic
import LeanIn.Runtime.Clock
import LeanIn.Runtime.Net
import LeanIn.Task.Basic
import Std.Sync.Mutex
import TransportLeanin
import TransportLeanin.Client
import TransportLeanin.Config
import TransportLeanin.Error
import TransportLeanin.Client.Error
import Llm.DeepSeek
import Llm.OpenAI
import Llm.Lifecycle
import Llm.Snapshot
import LlmClientLeanin.Error
import LlmClientLeanin.Config

/-!
# `LlmClientLeanin.Exchange`

The opaque per-exchange handle over a short-lived `TransportLeanin.Client.Standalone`. One handle
owns its own fresh standalone and `TransportLeanin.Controls`, a mutex-guarded first-wins attempt
lifecycle, a single cached terminal observation and at most one cleanup release of the upstream
stream and standalone. The head is separately awaitable from opening, body chunks are returned
unchanged in order and folded once through the operation-aware core observer in stream mode
(DeepSeek Chat Completions, OpenAI Chat Completions and OpenAI Responses), and a complete finite
body is classified by the pure core's matching provider-and-operation `classifyFinite`.

Stream cap semantics: `StreamLimits.maxPendingEventBytes` is a hard exchange limit that stays
active after optional observation stops. When a chunk crosses it, the observer progress API gives
the accepted leading framed bytes strictly before the first offending byte, including bytes
accepted after observation truncation; the exchange settles `.limitBreach` promptly without
waiting for EOF, releases upstream once through cleanup, retains earlier usage facts and the
observation-truncation fact in the terminal observation, delivers that valid prefix (then every
later `next` returns the terminal error), and never delivers the offending byte or any later byte.
`StreamLimits.maxResponseBytes` is deliberately observation-only: native bytes continue to be
delivered unchanged, exceeding it stops optional event dispatch and JSON/usage observation while
lightweight framing and the hard pending-event limit continue, and clean end classifies by
verified `[DONE]` completion (or truncation without it) while exposing observation truncation
separately on the observation. `ClientConfig.maxResponseBytes` and `finiteMaxResponseBytes` are
transport-level body bounds distinct from `StreamLimits`.
-/

namespace LlmClientLeanin

open Llm.Lifecycle
open Llm.Deployment
open Llm.Limits

/-- The private provider- and operation-tagged observer state carried by one exchange. Only
provider-and-operation-specific observer folds, snapshots and classifications are dispatched
through it; the exchange lifecycle, limits, cleanup and observation machinery stays shared. -/
private inductive ProviderObserver where
  | deepSeek (state : Llm.DeepSeek.ObserveState)
  | openAI (state : Llm.OpenAI.ObserveState)
  | openAIResponses (state : Llm.OpenAI.Responses.ObserveState)

private def providerObserverStart (provider : ProviderId) (operation : Operation) :
    ProviderObserver :=
  if provider == ProviderId.deepSeek then
    .deepSeek Llm.DeepSeek.observeStart
  else if provider == ProviderId.openAI then
    match operation with
    | .responses => .openAIResponses Llm.OpenAI.Responses.observeStart
    | _ => .openAI Llm.OpenAI.observeStart
  else
    .openAI Llm.OpenAI.observeStart

private def providerObserverEnd (observer : ProviderObserver) :
    Llm.Snapshot.ObserveSnapshot :=
  match observer with
  | .deepSeek state => Llm.DeepSeek.observeEnd state
  | .openAI state => Llm.OpenAI.observeEnd state
  | .openAIResponses state => Llm.OpenAI.Responses.observeEnd state

private def providerMalformedSnapshot (observer : ProviderObserver) (bytes : ByteArray) :
    Llm.Snapshot.ObserveSnapshot :=
  match observer with
  | .deepSeek _ => Llm.DeepSeek.malformedSnapshot bytes
  | .openAI _ => Llm.OpenAI.malformedSnapshot bytes
  | .openAIResponses _ => Llm.OpenAI.malformedSnapshot bytes

private def providerClassifyFinite (observer : ProviderObserver) (status : Nat)
    (body : ByteArray) : AttemptOutcome × Llm.Snapshot.ObserveSnapshot :=
  match observer with
  | .deepSeek _ =>
      let result := Llm.DeepSeek.classifyFinite status body
      (result.outcome, result.snapshot)
  | .openAI _ =>
      let result := Llm.OpenAI.classifyFinite status body
      (result.outcome, result.snapshot)
  | .openAIResponses _ =>
      let result := Llm.OpenAI.Responses.classifyFinite status body
      (result.outcome, result.snapshot)

private def providerClassifyCleanEnd (observer : ProviderObserver)
    (snapshot : Llm.Snapshot.ObserveSnapshot) : AttemptOutcome :=
  match observer with
  | .deepSeek _ => Llm.DeepSeek.classifyCleanEnd snapshot
  | .openAI _ => Llm.OpenAI.classifyCleanEnd snapshot
  | .openAIResponses _ => Llm.OpenAI.Responses.classifyCleanEnd snapshot

private def joinAwait {α : Type} (cell : LeanIn.Task.Join α) : LeanIn.Task.Async α :=
  ⟨fun k ctx => LeanIn.Task.Join.onReady cell ctx k⟩

private structure ExchangeState where
  summary : Llm.Request.RequestSummary
  deploymentId : DeploymentId
  usageRole : UsageRole
  mode : Mode
  finiteMax : Nat
  streamLimits : StreamLimits
  maxResponseBytes : Nat
  attempt : AttemptState := { phase := .admitted, cleanedUp := false }
  observation? : Option Observation := none
  terminalError? : Option ExchangeError := none
  cleanupCount : Nat := 0
  head? : Option ResponseHead := none
  headStatus : Option Nat := none
  headSeen : Bool := false
  ended : Bool := false
  observer : ProviderObserver := .deepSeek Llm.DeepSeek.observeStart
  finiteBody : ByteArray := ByteArray.empty
  bodyBytes : Nat := 0
  stream? : Option TransportLeanin.Client.StreamHandle := none
  streamReleased : Bool := false
  standalone? : Option TransportLeanin.Client.Standalone := none
  standaloneReleased : Bool := false

private structure ExchangeHandleImpl where
  openCell : LeanIn.Task.Join (Except ExchangeError TransportLeanin.Client.StreamHandle)
  settleCell : LeanIn.Task.Join Observation
  cleanupCell : LeanIn.Task.Join Unit
  stopTask : LeanIn.Task.Task Unit
  state : Std.Mutex ExchangeState

@[irreducible] def ExchangeHandle : Type := ExchangeHandleImpl

private def mkExchangeHandle (impl : ExchangeHandleImpl) : ExchangeHandle := by
  unfold ExchangeHandle
  exact impl

private def exchangeHandleImpl (handle : ExchangeHandle) : ExchangeHandleImpl := by
  unfold ExchangeHandle at handle
  exact handle

private def mapTransportError (error : TransportLeanin.Error) : ExchangeError :=
  if error.isCancelled then .cancelled
  else if error.isDeadlineExpired then .deadline
  else
    match error with
    | .tlsFailed _ => .tlsFailure
    | .unsupportedScheme _ => .protocolFailure
    | .invalidUrl _ => .protocolFailure
    | .invalidHost _ => .protocolFailure
    | .unsupportedAlpn _ => .protocolFailure
    | .invalidRecvChunkSize => .protocolFailure
    | .protocolFailed _ => .transportFailure
    | .resolveFailed _ => .transportFailure
    | .connectFailed _ => .transportFailure
    | .sendFailed _ => .transportFailure
    | .receiveFailed _ => .transportFailure
    | .cleanupFailed _ => .transportFailure

private def mapClientError (error : TransportLeanin.Client.Error) : ExchangeError :=
  match error with
  | .transport underlying => mapTransportError underlying
  | .protocolRefused _ => .protocolFailure
  | .unresolvedDestination _ => .protocolFailure
  | .wrongDestination _ _ => .protocolFailure
  | .unboundContext => .wrongLane
  | .wrongWorker _ _ => .wrongLane
  | .wrongExecutor => .wrongLane
  | .busy _ => .transportFailure
  | .closing => .closed
  | .closed => .closed
  | .drainDeadline => .deadline
  | .connectionLost _ => .transportFailure
  | .goAwayUnprocessed _ => .transportFailure
  | .h2ResponseFrameBudgetExceeded _ => .protocolFailure
  | .invalidH2ReceiveWindow _ => .protocolFailure
  | .streamProtocol _ => .transportFailure
  | .signer _ => .protocolFailure

private def mapStreamPolicyFailure
    (failure : Http.Session.StreamPolicyFailure TransportLeanin.Client.Error) : ExchangeError :=
  match failure with
  | .stream streamFailure =>
      match streamFailure with
      | .transport error => mapClientError error
      | .unsupported => .protocolFailure
      | .invalidRetryBudget => .protocolFailure
      | .cancelled => .cancelled
      | .deadline => .deadline
      | .adapterFailure _ => .transportFailure
  | .refusal refusal =>
      match refusal with
      | .wrongWorker => .wrongLane
      | .unboundContext => .wrongLane
      | .bodyTooLarge limit => .bodyTooLarge (limit + 1)
      | .unsupportedLocation _ => .protocolFailure
      | .unsupportedKind _ => .protocolFailure
  | .deliveryFailed _ => .transportFailure

private def outcomeOfError : ExchangeError → AttemptOutcome
  | .refused error => .refused error
  | .credential _ => .refused { code := .invalidCredential }
  | .cancelled => .cancelled
  | .deadline => .deadline
  | .bodyTooLarge observed =>
      .limitBreach (.responseBytes observed (if observed == 0 then 0 else observed - 1))
  | .limitBreach breach => .limitBreach breach
  | .tlsFailure => .transportFailure
  | .transportFailure => .transportFailure
  | .protocolFailure => .transportFailure
  | .closed => .transportFailure
  | .wrongLane => .transportFailure

private def errorOfOutcome : AttemptOutcome → Option ExchangeError
  | .success => none
  | .cancelled => some .cancelled
  | .deadline => some .deadline
  | .limitBreach (.responseBytes observed _) => some (.bodyTooLarge observed)
  | .limitBreach (.pendingEventBytes observed limit) =>
      some (.limitBreach (.pendingEventBytes observed limit))
  | .providerError _ _ => some .protocolFailure
  | .malformedStream => some .protocolFailure
  | .truncated => some .protocolFailure
  | .transportFailure => some .transportFailure
  | .refused error => some (.refused error)

private def terminalErrorOf (state : ExchangeState) : ExchangeError :=
  match state.terminalError? with
  | some error => error
  | none => .closed

/-- The settled terminal error, observed only after the one cleanup release has completed. -/
private def awaitTerminalError (handle : ExchangeHandle) : LeanIn.Task.Async ExchangeError := do
  let impl := exchangeHandleImpl handle
  joinAwait impl.cleanupCell
  LeanIn.Task.Async.ofIO (impl.state.atomically do pure (terminalErrorOf (← get)))

/-- Claim the first-wins terminal outcome, build and cache the single terminal observation, and
report whether this call fixed it. Every late finish leaves the state unchanged. -/
private def claimFinish (handle : ExchangeHandle) (requested : AttemptOutcome)
    (exchangeError? : Option ExchangeError := none)
    (snapshotOverride : Option Llm.Snapshot.ObserveSnapshot := none) :
    LeanIn.Task.Async (Option (Observation × Option ExchangeError)) := do
  let impl := exchangeHandleImpl handle
  LeanIn.Task.Async.ofIO (impl.state.atomically do
    let state ← get
    let result := Llm.Lifecycle.AttemptState.finish state.attempt requested
    if !result.accepted then
      pure (none : Option (Observation × Option ExchangeError))
    else
      let snapshot :=
        match snapshotOverride with
        | some snapshot => snapshot
        | none =>
            match state.mode with
            | .finite =>
                { (providerMalformedSnapshot state.observer ByteArray.empty) with
                  observedBytes := state.bodyBytes }
            | .stream => providerObserverEnd state.observer
      let observation :=
        Llm.Lifecycle.Observation.ofAttempt state.summary (some state.deploymentId)
          state.usageRole result.outcome snapshot none
      let terminalError :=
        match exchangeError? with
        | some error => some error
        | none => errorOfOutcome result.outcome
      set { state with
        attempt := result.state
        observation? := some observation
        terminalError? := terminalError }
      pure (some (observation, terminalError)))

/-- Publish a settled outcome to the opening and result waiters. Called after cleanup so both
waiters observe the one cleanup release. -/
private def publishFinish (handle : ExchangeHandle)
    (settled? : Option (Observation × Option ExchangeError)) : LeanIn.Task.Async Unit := do
  let impl := exchangeHandleImpl handle
  match settled? with
  | none => pure ()
  | some (observation, terminalError?) => do
      let push ← LeanIn.Task.Async.push
      match terminalError? with
      | some error =>
          LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolveFirst impl.openCell push (.error error))
      | none => pure ()
      LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolveFirst impl.settleCell push observation)

private def releaseStream (handle : ExchangeHandle) : LeanIn.Task.Async Unit := do
  let impl := exchangeHandleImpl handle
  let stream? ← LeanIn.Task.Async.ofIO (impl.state.atomically do
    let state ← get
    if state.streamReleased then
      pure (none : Option TransportLeanin.Client.StreamHandle)
    else
      match state.stream? with
      | some stream =>
          set { state with streamReleased := true }
          pure (some stream)
      | none => pure none)
  match stream? with
  | some stream =>
      let _ ← TransportLeanin.Client.StreamHandle.cancel stream
      pure ()
  | none => pure ()

private def releaseStandalone (handle : ExchangeHandle) : LeanIn.Task.Async Unit := do
  let impl := exchangeHandleImpl handle
  let standalone? ← LeanIn.Task.Async.ofIO (impl.state.atomically do
    let state ← get
    if state.standaloneReleased then
      pure (none : Option TransportLeanin.Client.Standalone)
    else
      match state.standalone? with
      | some standalone =>
          set { state with standaloneReleased := true }
          pure (some standalone)
      | none => pure none)
  match standalone? with
  | some standalone =>
      let _ ← TransportLeanin.Client.Standalone.close standalone
      pure ()
  | none => pure ()

private def cleanupExchange (handle : ExchangeHandle) : LeanIn.Task.Async Unit := do
  let impl := exchangeHandleImpl handle
  let performed ← LeanIn.Task.Async.ofIO (impl.state.atomically do
    let state ← get
    let result := Llm.Lifecycle.AttemptState.cleanupOnce state.attempt
    if result.performed then
      set { state with attempt := result.state, cleanupCount := state.cleanupCount + 1 }
      pure true
    else
      set { state with attempt := result.state }
      pure false)
  if performed then
    releaseStream handle
    releaseStandalone handle
    let push ← LeanIn.Task.Async.push
    LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolveFirst impl.cleanupCell push ())
  else
    pure ()

private def settleExchange (handle : ExchangeHandle) (outcome : AttemptOutcome)
    (exchangeError? : Option ExchangeError := none)
    (snapshotOverride : Option Llm.Snapshot.ObserveSnapshot := none) :
    LeanIn.Task.Async Unit := do
  let settled? ← claimFinish handle outcome exchangeError? snapshotOverride
  match settled? with
  | none => pure ()
  | some settled => do
      cleanupExchange handle
      publishFinish handle (some settled)

private def headersToPairs (headers : Array Http.Header) : List (String × String) :=
  headers.toList.map fun header => (header.name, header.textValue?.getD header.value)

private partial def headLoop (handle : ExchangeHandle)
    (stream : TransportLeanin.Client.StreamHandle) :
    LeanIn.Task.Async (Except ExchangeError ResponseHead) := do
  let impl := exchangeHandleImpl handle
  let state ← LeanIn.Task.Async.ofIO (impl.state.atomically do pure (← get))
  match state.head? with
  | some head => pure (.ok head)
  | none =>
      if state.attempt.isTerminal then
        pure (.error (terminalErrorOf state))
      else
        match ← TransportLeanin.Client.StreamHandle.next? stream with
        | .error failure =>
            let error := mapStreamPolicyFailure failure
            settleExchange handle (outcomeOfError error) (some error) none
            let final ← awaitTerminalError handle
            pure (.error final)
        | .ok none =>
            let error := ExchangeError.protocolFailure
            settleExchange handle .transportFailure (some error) none
            pure (.error error)
        | .ok (some (.head response)) =>
            let stored ← LeanIn.Task.Async.ofIO (impl.state.atomically do
              let current ← get
              if current.attempt.isTerminal then
                pure (Except.error (terminalErrorOf current))
              else
                let head : ResponseHead := {
                  status := response.status.code
                  headers := headersToPairs response.headers }
                set { current with
                  head? := some head
                  headStatus := some response.status.code
                  headSeen := true }
                pure (Except.ok head))
            match stored with
            | .ok head => pure (.ok head)
            | .error error => pure (.error error)
        | .ok (some (.trailers _)) => headLoop handle stream
        | .ok (some (.piece (.trailers _))) => headLoop handle stream
        | .ok (some (.message _)) =>
            let error := ExchangeError.protocolFailure
            settleExchange handle .transportFailure (some error) none
            pure (.error error)
        | .ok (some (.piece (.data _))) =>
            let error := ExchangeError.protocolFailure
            settleExchange handle .transportFailure (some error) none
            pure (.error error)
        | .ok (some (.data _)) =>
            let error := ExchangeError.protocolFailure
            settleExchange handle .transportFailure (some error) none
            pure (.error error)
        | .ok (some .end) =>
            let error := ExchangeError.protocolFailure
            settleExchange handle .transportFailure (some error) none
            pure (.error error)

private inductive NextDecision where
  | deliver
  | terminal (error : ExchangeError)
  | breach (limit : Nat)
  | prefixBreach (breach : LimitBreach) (prefixBytes : Nat)

private partial def nextEnd (handle : ExchangeHandle)
    (_stream : TransportLeanin.Client.StreamHandle) :
    LeanIn.Task.Async (Except ExchangeError (Option ByteArray)) := do
  let impl := exchangeHandleImpl handle
  let state ← LeanIn.Task.Async.ofIO (impl.state.atomically do pure (← get))
  if state.attempt.isTerminal then
    pure (.error (terminalErrorOf state))
  else
    match state.mode with
    | .finite =>
        let body? ← LeanIn.Task.Async.ofIO (impl.state.atomically do
          let current ← get
          if current.attempt.isTerminal then
            pure (none : Option ByteArray)
          else
            set { current with ended := true }
            pure (some current.finiteBody))
        match body? with
        | none =>
            let final ← awaitTerminalError handle
            pure (.error final)
        | some body =>
            match state.headStatus with
            | some status =>
                let (outcome, snapshot) := providerClassifyFinite state.observer status body
                settleExchange handle outcome none (some snapshot)
            | none =>
                let snapshot :=
                  { (providerMalformedSnapshot state.observer ByteArray.empty) with
                    observedBytes := body.size }
                settleExchange handle .truncated none (some snapshot)
            pure (.ok none)
    | .stream =>
        let snapshot? ← LeanIn.Task.Async.ofIO (impl.state.atomically do
          let current ← get
          if current.attempt.isTerminal then
            pure (none : Option Llm.DeepSeek.ObserveSnapshot)
          else
            set { current with ended := true }
            pure (some (providerObserverEnd current.observer)))
        match snapshot? with
        | none =>
            let final ← awaitTerminalError handle
            pure (.error final)
        | some snapshot =>
            match state.headStatus with
            | some 200 =>
                settleExchange handle (providerClassifyCleanEnd state.observer snapshot) none
                  (some snapshot)
            | some status =>
                let fallback :=
                  { (providerMalformedSnapshot state.observer ByteArray.empty) with
                    observedBytes := state.bodyBytes }
                settleExchange handle
                  (AttemptOutcome.providerError (some status) none) none (some fallback)
            | none =>
                settleExchange handle .truncated none (some snapshot)
            pure (.ok none)

private def handleDataChunk (handle : ExchangeHandle) (bytes : ByteArray) :
    LeanIn.Task.Async (Except ExchangeError (Option ByteArray)) := do
  let impl := exchangeHandleImpl handle
  let decision ← LeanIn.Task.Async.ofIO (impl.state.atomically do
    let current ← get
    if current.attempt.isTerminal then
      pure (NextDecision.terminal (terminalErrorOf current))
    else
      let isFinite := current.mode == .finite
      if isFinite && current.finiteBody.size + bytes.size > current.finiteMax then
        set { current with bodyBytes := current.bodyBytes + bytes.size }
        pure (.breach current.finiteMax)
      else
        let progress? :=
          if current.mode == .stream && current.headStatus == some 200 then
            match current.observer with
            | .deepSeek observerState =>
                let progress :=
                  Llm.DeepSeek.observeChunkProgress current.streamLimits observerState bytes
                some (ProviderObserver.deepSeek progress.state, progress.acceptedBytes,
                  progress.breach)
            | .openAI observerState =>
                let progress :=
                  Llm.OpenAI.observeChunkProgress current.streamLimits observerState bytes
                some (ProviderObserver.openAI progress.state, progress.acceptedBytes,
                  progress.breach)
            | .openAIResponses observerState =>
                let progress :=
                  Llm.OpenAI.Responses.observeChunkProgress current.streamLimits observerState
                    bytes
                some (ProviderObserver.openAIResponses progress.state, progress.acceptedBytes,
                  progress.breach)
          else none
        let observer :=
          match progress? with
          | some (nextObserver, _, _) => nextObserver
          | none => current.observer
        let finiteBody :=
          if isFinite then current.finiteBody ++ bytes else current.finiteBody
        set { current with
          observer := observer
          finiteBody := finiteBody
          bodyBytes := current.bodyBytes + bytes.size }
        match progress? with
        | some (_, acceptedBytes, breach) =>
            match breach with
            | some breach@(.pendingEventBytes _ _) =>
                pure (.prefixBreach breach acceptedBytes)
            | _ => pure (.deliver)
        | none => pure (.deliver))
  match decision with
  | .terminal error => pure (.error error)
  | .breach limit =>
      let observed := limit + 1
      let observer ← LeanIn.Task.Async.ofIO (impl.state.atomically do pure (← get).observer)
      let snapshot :=
        { (providerMalformedSnapshot observer ByteArray.empty) with
          observedBytes := observed }
      let error := ExchangeError.bodyTooLarge observed
      settleExchange handle (.limitBreach (.responseBytes observed limit))
        (some error) (some snapshot)
      pure (.error error)
  | .prefixBreach breach prefixBytes =>
      let error := ExchangeError.limitBreach breach
      settleExchange handle (.limitBreach breach) (some error) none
      let state ← LeanIn.Task.Async.ofIO (impl.state.atomically do pure (← get))
      let deliverPrefix :=
        match state.observation? with
        | some observation =>
            match observation.outcome with
            | .limitBreach settledBreach => settledBreach == breach
            | _ => false
        | none => false
      if deliverPrefix then
        if prefixBytes == 0 then
          pure (.error error)
        else
          pure (.ok (some (bytes.extract 0 prefixBytes)))
      else
        let final ← awaitTerminalError handle
        pure (.error final)
  | .deliver => pure (.ok (some bytes))

private partial def nextLoop (handle : ExchangeHandle)
    (stream : TransportLeanin.Client.StreamHandle) :
    LeanIn.Task.Async (Except ExchangeError (Option ByteArray)) := do
  let impl := exchangeHandleImpl handle
  let state ← LeanIn.Task.Async.ofIO (impl.state.atomically do pure (← get))
  if state.ended then
    pure (.ok none)
  else if state.attempt.isTerminal then
    pure (.error (terminalErrorOf state))
  else
    match ← TransportLeanin.Client.StreamHandle.next? stream with
    | .error failure =>
        let error := mapStreamPolicyFailure failure
        settleExchange handle (outcomeOfError error) (some error) none
        let final ← awaitTerminalError handle
        pure (.error final)
    | .ok none => nextEnd handle stream
    | .ok (some (.head response)) =>
        let stored ← LeanIn.Task.Async.ofIO (impl.state.atomically do
          let current ← get
          if current.attempt.isTerminal then
            pure (Except.error (terminalErrorOf current))
          else if current.headSeen then
            pure (Except.error ExchangeError.protocolFailure)
          else
            let head : ResponseHead := {
              status := response.status.code
              headers := headersToPairs response.headers }
            set { current with
              head? := some head
              headStatus := some response.status.code
              headSeen := true }
            pure (Except.ok ()))
        match stored with
        | .ok () => nextLoop handle stream
        | .error error =>
            settleExchange handle .transportFailure (some error) none
            pure (.error error)
    | .ok (some (.trailers _)) => nextLoop handle stream
    | .ok (some (.piece (.trailers _))) => nextLoop handle stream
    | .ok (some (.message _)) =>
        let error := ExchangeError.protocolFailure
        settleExchange handle .transportFailure (some error) none
        pure (.error error)
    | .ok (some (.data bytes)) =>
        if bytes.isEmpty then
          nextLoop handle stream
        else
          handleDataChunk handle bytes
    | .ok (some (.piece (.data bytes))) =>
        if bytes.isEmpty then
          nextLoop handle stream
        else
          handleDataChunk handle bytes
    | .ok (some .end) => nextEnd handle stream

private def openTask {cap : Nat} (executor : LeanIn.Runtime.Executor cap)
    (config : ClientConfig) (handle : ExchangeHandle)
    (standaloneConfig : TransportLeanin.Client.Standalone.Config)
    (controls : IO TransportLeanin.Controls) (request : Http.Request) :
    LeanIn.Task.Async Unit := do
  let impl := exchangeHandleImpl handle
  match ← TransportLeanin.Client.Standalone.new executor standaloneConfig controls with
  | .error error =>
      let mapped := mapClientError error
      let state ← LeanIn.Task.Async.ofIO (impl.state.atomically do pure (← get))
      if !state.attempt.isTerminal && !state.attempt.cleanedUp then
        settleExchange handle (outcomeOfError mapped) (some mapped) none
      else
        pure ()
  | .ok standalone =>
      let proceed ← LeanIn.Task.Async.ofIO (impl.state.atomically do
        let state ← get
        set { state with standalone? := some standalone }
        pure (state.attempt.isTerminal || state.attempt.cleanedUp))
      if proceed then
        releaseStream handle
        releaseStandalone handle
      else
        match ← TransportLeanin.Client.Standalone.openStream standalone request .streaming
            { followRedirects := false, maxBodyBytes := some config.maxResponseBytes,
              retainBody := false } with
        | .error failure =>
            let mapped := mapStreamPolicyFailure failure
            let state ← LeanIn.Task.Async.ofIO (impl.state.atomically do pure (← get))
            if !state.attempt.isTerminal && !state.attempt.cleanedUp then
              settleExchange handle (outcomeOfError mapped) (some mapped) none
            else
              releaseStream handle
              releaseStandalone handle
        | .ok stream =>
            let proceed ← LeanIn.Task.Async.ofIO (impl.state.atomically do
              let state ← get
              set { state with stream? := some stream }
              pure (!state.attempt.isTerminal && !state.attempt.cleanedUp))
            if proceed then
              let push ← LeanIn.Task.Async.push
              LeanIn.Task.Async.ofIO
                (LeanIn.Task.Join.resolveFirst impl.openCell push (.ok stream))
            else
              releaseStream handle
              releaseStandalone handle

namespace Exchange

/-- Start one exchange with its own fresh standalone and controls, spawning the opening task so
the handle is returned before the response head arrives. -/
def start {cap : Nat} (executor : LeanIn.Runtime.Executor cap) (config : ClientConfig)
    (summary : Llm.Request.RequestSummary) (deploymentId : DeploymentId)
    (usageRole : UsageRole) (mode : Mode) (origin : Http.Client.Origin)
    (request : Http.Request) (options : ExchangeOptions) :
    LeanIn.Task.Async ExchangeHandle := do
  let deadlineAt ←
    match options.deadlineMs with
    | none => pure (none : Option Nat)
    | some milliseconds => do
        let now ← LeanIn.Task.Async.ofIO config.clock.now
        pure (some (now + milliseconds * 1000000))
  let openCell ← LeanIn.Task.Async.ofIO
    (LeanIn.Task.Join.new (α := Except ExchangeError TransportLeanin.Client.StreamHandle))
  let settleCell ← LeanIn.Task.Async.ofIO (LeanIn.Task.Join.new (α := Observation))
  let cleanupCell ← LeanIn.Task.Async.ofIO (LeanIn.Task.Join.new (α := Unit))
  let stopCell ← LeanIn.Task.Async.ofIO (LeanIn.Task.Join.new (α := Unit))
  let stopToken ← LeanIn.Task.Async.ofIO LeanIn.Task.Cancel.new
  let stopTask : LeanIn.Task.Task Unit := ⟨stopCell, stopToken⟩
  let controls : TransportLeanin.Controls := {
    hooks := config.hooks
    clock := config.clock
    stop := stopTask
    readDeadline := none
    deadlineAt := deadlineAt }
  let destination : Http.Client.DestinationConfig := {
    origin := origin
    protocol := .http1
    tls := {
      verification := { caFile := config.caFile }
      serverName := config.serverName }
    retry := ({ maxAttempts := 1 } : Http.Policy.Retry.Policy Nat)
    maxBodyBytes := config.maxResponseBytes }
  let standaloneConfig : TransportLeanin.Client.Standalone.Config := {
    destination := destination
    connectTimeout := config.connectTimeout
    resolver := LeanIn.Net.Resolver.default
    maxConnections := 1
    drainDeadlineMs := config.drainDeadlineMs }
  let state ← LeanIn.Task.Async.ofIO (Std.Mutex.new ({
    summary := summary
    deploymentId := deploymentId
    usageRole := usageRole
    mode := mode
    finiteMax := config.finiteMaxResponseBytes
    streamLimits := config.streamLimits
    maxResponseBytes := config.maxResponseBytes
    observer := providerObserverStart summary.provider summary.operation } : ExchangeState))
  let handle := mkExchangeHandle {
    openCell := openCell
    settleCell := settleCell
    cleanupCell := cleanupCell
    stopTask := stopTask
    state := state }
  let _ ← LeanIn.Task.Async.spawn
    (openTask executor config handle standaloneConfig (pure controls) request)
  pure handle

end Exchange

namespace ExchangeHandle

/-- Wait for the response head. The head is awaited separately from opening, so cancellation or
deadline can settle before any response byte is consumed. -/
def head (handle : ExchangeHandle) :
    LeanIn.Task.Async (Except ExchangeError ResponseHead) := do
  let impl := exchangeHandleImpl handle
  let state ← LeanIn.Task.Async.ofIO (impl.state.atomically do pure (← get))
  if state.attempt.isTerminal then
    match state.observation?.map (fun observation => observation.outcome) with
    | some outcome =>
        if outcome == .success then
          joinAwait impl.cleanupCell
          match state.head? with
          | some responseHead => pure (.ok responseHead)
          | none => pure (.error (terminalErrorOf state))
        else
            let final ← awaitTerminalError handle
            pure (.error final)
    | none =>
        let final ← awaitTerminalError handle
        pure (.error final)
  else
    match state.head? with
    | some responseHead => pure (.ok responseHead)
    | none =>
        match ← joinAwait impl.openCell with
        | .error error => pure (.error error)
        | .ok stream => headLoop handle stream

/-- Return the next native response body bytes after per-leg HTTP decoding, in order, or `none`
at the end of the body. Each streamed chunk is folded once through the core SSE observer before
the bytes are returned; finite mode parses the complete bounded body at the end. -/
def next (handle : ExchangeHandle) :
    LeanIn.Task.Async (Except ExchangeError (Option ByteArray)) := do
  let impl := exchangeHandleImpl handle
  match ← joinAwait impl.openCell with
  | .error error => pure (.error error)
  | .ok stream => nextLoop handle stream

/-- Idempotent cancellation authority: settle first-wins as `cancelled`, release the live stream
and standalone once, and leave every other exchange untouched. -/
def cancel (handle : ExchangeHandle) : LeanIn.Task.Async Unit := do
  let impl := exchangeHandleImpl handle
  let push ← LeanIn.Task.Async.push
  LeanIn.Task.Async.ofIO (LeanIn.Task.Task.cancel impl.stopTask push ())
  settleExchange handle .cancelled (some .cancelled) none
  joinAwait impl.cleanupCell

/-- Awaits settlement and returns the single terminal observation; repeated calls return the
same cached observation. -/
def result (handle : ExchangeHandle) : LeanIn.Task.Async Observation := do
  let impl := exchangeHandleImpl handle
  let observation? ← LeanIn.Task.Async.ofIO (impl.state.atomically do
    pure (← get).observation?)
  match observation? with
  | some observation => do
      joinAwait impl.cleanupCell
      pure observation
  | none => joinAwait impl.settleCell

/-- The cleanup release count: `0` before cleanup and `1` after the one cleanup. -/
def cleanupCount (handle : ExchangeHandle) : LeanIn.Task.Async Nat := do
  let impl := exchangeHandleImpl handle
  LeanIn.Task.Async.ofIO (impl.state.atomically do pure (← get).cleanupCount)

end ExchangeHandle

end LlmClientLeanin
