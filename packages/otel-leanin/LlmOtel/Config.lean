/-!
# `LlmOtel.Config`

The validated configuration of the optional OpenTelemetry adapter: the explicit HTTP-span
deduplication switch, the configured deployment-id to bounded model-label mapping, and the
capacity of the bounded terminal-emission queue. `Config.create` refuses invalid configuration
with a bounded message that contains no configuration value; `Config.default` is a valid default.
-/

namespace LlmOtel

/-- The immutable adapter configuration. `create` validates every field, so a value built through
it has a model-label mapping validated per entry (each deployment id bounded and unique, each
label non-empty printable ASCII of bounded size) which may be empty, and a nonzero queue capacity.
-/
structure Config where
  /-- When `true`, the adapter starts no ingress or attempt spans and returns default handles,
  because an HTTP server or instrumentation layer already emits the HTTP spans. When `false`, the
  adapter emits its own live ingress and attempt spans. -/
  httpSpansEnabled : Bool := false
  /-- The configured deployment-id to bounded model-label mapping, keyed by validated deployment
  id. It is the only source of exported model labels; raw caller or observed model strings are
  never exported. -/
  modelLabels : List (String × String) := []
  /-- The capacity of the bounded terminal-emission queue; nonzero. -/
  queueCapacity : Nat := 256
deriving DecidableEq, Repr

private def isDeploymentIdChar (c : Char) : Bool :=
  ('A' ≤ c && c ≤ 'Z') || ('a' ≤ c && c ≤ 'z') || ('0' ≤ c && c ≤ '9') ||
    c == '.' || c == '_' || c == '-'

/-- A deployment id is non-empty, at most 64 characters, and drawn from `[A-Za-z0-9._-]`. -/
private def validDeploymentId (id : String) : Bool :=
  !id.isEmpty && id.length ≤ 64 && id.all isDeploymentIdChar

/-- A model label is non-empty, at most 128 UTF-8 bytes, and printable ASCII. -/
private def validModelLabel (label : String) : Bool :=
  !label.isEmpty && label.utf8ByteSize ≤ 128 &&
    label.all fun c => 32 ≤ c.toNat && c.toNat ≤ 126

private def validateLabels (labels : List (String × String)) : Except String Unit := do
  let mut seen : List String := []
  for (deploymentId, label) in labels do
    if !validDeploymentId deploymentId then
      throw "invalid deployment id"
    if seen.contains deploymentId then
      throw "duplicate deployment id"
    if !validModelLabel label then
      throw "invalid model label"
    seen := deploymentId :: seen
  pure ()

namespace Config

/-- The valid default configuration: HTTP-span deduplication off (`false`), so the adapter emits
its own ingress and attempt spans, an empty model-label mapping, and a terminal-emission queue
capacity of 256. -/
def default : Config := {}

/-- Validate and build an adapter configuration. The error is a fixed bounded message naming the
refused field and never echoes a configuration value. -/
def create (httpSpansEnabled : Bool) (modelLabels : List (String × String))
    (queueCapacity : Nat) : Except String Config := do
  if queueCapacity == 0 then
    throw "queue capacity must be nonzero"
  validateLabels modelLabels
  pure {
    httpSpansEnabled := httpSpansEnabled
    modelLabels := modelLabels
    queueCapacity := queueCapacity }

end Config

end LlmOtel
