import Llm
import LlmOtel
import Otel

/-!
The behavior check executable of the `otel-leanin` package. Its scenarios exercise the public
`LlmOtel` surface and print `PASS <scenario>` or `FAIL <scenario>: <detail>` lines; a failed
assertion exits nonzero. With no scenario argument it runs every scenario implemented so far.

Scenarios: config.
-/

namespace OtelCheck

/-- The package's instrumentation surface compiles against the pinned `leanin-otel-api` `v0.4.0`
and the root `Llm.Instrumentation.Hooks` surface. -/
private def surfaceControl : Otel.Telemetry × Llm.Instrumentation.Hooks :=
  ({}, Llm.Instrumentation.Hooks.noop)

private def checkConfig : IO Bool := do
  let ok ← IO.mkRef true
  let fail (label detail : String) : IO Unit := do
    IO.println s!"FAIL config: {label}: {detail}"
    ok.set false
  let pass (label : String) : IO Unit :=
    IO.println s!"PASS config: {label}"

  let default := LlmOtel.Config.default
  if default.httpSpansEnabled == false && default.modelLabels.isEmpty
      && default.queueCapacity == 256 then
    pass "the default configuration disables HTTP spans, has no labels and capacity 256"
  else
    fail "the default configuration disables HTTP spans, has no labels and capacity 256"
      s!"httpSpansEnabled={default.httpSpansEnabled}, labels={default.modelLabels.length}, capacity={default.queueCapacity}"

  match LlmOtel.Config.create false [("deepseek-chat-main", "deepseek-chat Label_1.v2")] 8 with
  | .error message => fail "a valid configuration is accepted" message
  | .ok config =>
      if config.httpSpansEnabled == false
          && config.modelLabels == [("deepseek-chat-main", "deepseek-chat Label_1.v2")]
          && config.queueCapacity == 8 then
        pass "a valid configuration preserves its fields"
      else
        fail "a valid configuration preserves its fields" s!"{reprStr config}"

  let rejected (label : String) (result : Except String LlmOtel.Config)
      (forbidden : List String) : IO Unit := do
    match result with
    | .ok _ => fail label "configuration was accepted"
    | .error message =>
        if forbidden.any fun value => (message.splitOn value).length > 1 then
          fail label s!"error echoed a configuration value: {message}"
        else if message.isEmpty then
          fail label "error message is empty"
        else
          pass label

  let longId := String.ofList (List.replicate 65 'a')
  let longLabel := String.ofList (List.replicate 129 'a')
  let nonAscii := String.ofList ['m', 'o', 'd', Char.ofNat 233, 'l', 'e']
  rejected "an empty deployment id is refused"
    (LlmOtel.Config.create false [("", "model")] 1) []
  rejected "a deployment id longer than 64 characters is refused"
    (LlmOtel.Config.create false [(longId, "model")] 1) [longId]
  rejected "a deployment id with a disallowed character is refused"
    (LlmOtel.Config.create false [("SECRETCANARYID!", "model")] 1) ["SECRETCANARYID", "!"]
  rejected "a duplicate deployment id is refused"
    (LlmOtel.Config.create false [("SECRETDUPID", "a"), ("SECRETDUPID", "b")] 1)
    ["SECRETDUPID"]
  rejected "an empty model label is refused"
    (LlmOtel.Config.create false [("deployment", "")] 1) []
  rejected "a model label longer than 128 UTF-8 bytes is refused"
    (LlmOtel.Config.create false [("deployment", longLabel)] 1) [longLabel]
  rejected "a model label with a non-printable character is refused"
    (LlmOtel.Config.create false [("deployment", "SECRETLABEL\t")] 1) ["SECRETLABEL"]
  rejected "a model label with a non-ASCII character is refused"
    (LlmOtel.Config.create false [("deployment", nonAscii)] 1) [nonAscii]
  rejected "a zero queue capacity is refused"
    (LlmOtel.Config.create false [] 0) []
  ok.get

private def runScenario (scenario : String) : IO Bool := do
  match scenario with
  | "config" => checkConfig
  | _ =>
      IO.println s!"FAIL {scenario}: unknown scenario"
      pure false

private def allScenarios : List String := ["config"]

unsafe def main (args : List String) : IO UInt32 := do
  let _ := surfaceControl
  let scenarios := if args.isEmpty then allScenarios else args
  let mut ok := true
  for scenario in scenarios do
    if !(← runScenario scenario) then
      ok := false
  if ok then
    IO.println s!"PASS otel-check ({scenarios.length} scenario(s))"
    pure 0
  else
    pure 1

end OtelCheck

unsafe def main (args : List String) : IO UInt32 :=
  OtelCheck.main args
