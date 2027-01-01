import Llm

open Llm.Error
open Llm.Limits
open Llm.Deployment
open Llm.Request

def ensure (cond : Bool) (msg : String) : IO Unit := do
  if !cond then
    throw <| IO.userError msg

def containsSubstr (hay needle : String) : Bool :=
  (hay.splitOn needle).length > 1

def joinComma : List String → String
  | [] => ""
  | [item] => item
  | item :: rest => item ++ "," ++ joinComma rest

/-- A synthetic object body with `count` distinct keys `k0`..`k{count-1}` and matching numeric
values. When `escapeAt` is `some 37`, key `k37` is spelled with an equivalent `\u0033` escape. -/
def wideEntries (count : Nat) (escapeAt : Option Nat) : List String :=
  (List.range count).map fun i =>
    let key := match escapeAt with
      | some index => if i == index then "k\\u00337" else "k" ++ toString i
      | none => "k" ++ toString i
    "\"" ++ key ++ "\":" ++ toString i

def expectedWideMembers (count : Nat) : List (String × Llm.Json.JsonNode) :=
  (List.range count).map fun i => ("k" ++ toString i, .number (toString i))

def expectOkNode (name : String) (res : Except Error Llm.Json.JsonNode) :
    IO Llm.Json.JsonNode := do
  match res with
  | .ok node => pure node
  | .error error =>
      throw <| IO.userError
        s!"{name}: expected ok, got {error.code.wireName} param {repr error.param}"

def expectOkMembers (name : String) (res : Except Error (List (String × Llm.Json.JsonNode))) :
    IO (List (String × Llm.Json.JsonNode)) := do
  match res with
  | .ok members => pure members
  | .error error =>
      throw <| IO.userError
        s!"{name}: expected ok, got {error.code.wireName} param {repr error.param}"

def expectOk {α : Type} (name : String) (res : Except Error α) : IO α := do
  match res with
  | .ok value => pure value
  | .error error =>
      throw <| IO.userError
        s!"{name}: expected ok, got {error.code.wireName} param {repr error.param}"

def mkDeployment (idText model : String) : IO Deployment := do
  let id ← expectOk s!"deployment id {idText}" (DeploymentId.ofString idText)
  let origin ← expectOk "origin" (Origin.ofString "https://upstream.invalid")
  let ref ← expectOk "credential ref" (CredentialRef.ofString "env:SYNTHETIC_WIDE_KEY")
  pure {
    id := id
    provider := ProviderId.deepSeek
    operation := .chatCompletions
    requestedModel := model
    upstreamModel := none
    origin := origin
    apiVersion := none
    credentialRef := ref
    usageRole := .owner
  }

def checkParseWide (label : String) (bytes : ByteArray) : IO Unit := do
  let expected := expectedWideMembers 512
  let node ← expectOkNode s!"{label}: parseStrictJson"
    (Llm.Json.parseStrictJson RequestLimits.default bytes)
  match node with
  | .object members =>
      ensure (members.length == 512)
        s!"{label}: parseStrictJson member count {members.length}"
      ensure (members == expected)
        s!"{label}: parseStrictJson members differ from ordered k0..k511 with numeric values"
      ensure (members.any fun (key, value) => key == "k37" && value == .number "37")
        s!"{label}: parseStrictJson decoded escaped key is not k37 with value 37"
  | other =>
      throw <| IO.userError
        s!"{label}: parseStrictJson root is not an object: {repr other}"

  let members ← expectOkMembers s!"{label}: parseStrictObject"
    (Llm.Json.parseStrictObject RequestLimits.default bytes)
  ensure (members.length == 512)
    s!"{label}: parseStrictObject member count {members.length}"
  ensure (members == expected)
    s!"{label}: parseStrictObject members differ from ordered k0..k511 with numeric values"
  ensure (members.any fun (key, value) => key == "k37" && value == .number "37")
    s!"{label}: parseStrictObject decoded escaped key is not k37 with value 37"

def main : IO Unit := do
  let wideText := "{" ++ joinComma (wideEntries 512 (some 37)) ++ "}"
  ensure (containsSubstr wideText "\\u00337")
    "wide object: raw escaped spelling for k37 is absent"
  ensure (containsSubstr wideText "\"k0\":0" && containsSubstr wideText "\"k511\":511")
    "wide object: endpoint keys missing"
  let wideInput := wideText.toUTF8
  let wideBefore := wideInput
  checkParseWide "wide object" wideInput
  ensure (wideInput == wideBefore)
    "wide object: input ByteArray changed across parsing"

  let siblingText := "{\"left\":{\"shared\":1},\"right\":{\"shared\":2}}"
  let siblingBytes := siblingText.toUTF8
  let siblingBefore := siblingBytes
  let siblingExpected : List (String × Llm.Json.JsonNode) := [
    ("left", .object [("shared", .number "1")]),
    ("right", .object [("shared", .number "2")])
  ]
  match (← expectOkNode "sibling objects: parseStrictJson"
      (Llm.Json.parseStrictJson RequestLimits.default siblingBytes)) with
  | .object members =>
      ensure (members == siblingExpected)
        s!"sibling objects: parseStrictJson members {repr members}"
  | other =>
      throw <| IO.userError s!"sibling objects: root is not an object: {repr other}"
  let siblingMembers ← expectOkMembers "sibling objects: parseStrictObject"
    (Llm.Json.parseStrictObject RequestLimits.default siblingBytes)
  ensure (siblingMembers == siblingExpected)
    s!"sibling objects: parseStrictObject members {repr siblingMembers}"
  ensure (siblingBytes == siblingBefore)
    "sibling objects: input ByteArray changed across parsing"

  let admissionText :=
    "{\"model\":\"deepseek-chat\",\"stream\":false," ++
      "\"messages\":[{\"role\":\"user\",\"content\":\"synthetic wide object\"}]," ++
      "\"wide\":{" ++ joinComma (wideEntries 512 (some 37)) ++ "}}"
  ensure (containsSubstr admissionText "\\u00337")
    "admission body: raw escaped spelling for k37 is absent"
  ensure (containsSubstr admissionText "\"stream\":false")
    "admission body: stream false field absent"
  let admissionBytes := admissionText.toUTF8
  let admissionBefore := admissionBytes
  let request ← expectOk "wide admission" (Llm.Request.admit RequestLimits.default {
    provider := ProviderId.deepSeek
    operation := .chatCompletions
    body := admissionBytes
    nativeHeaders := []
  })
  let summaryValue := Llm.Request.summary request
  ensure (summaryValue.provider == ProviderId.deepSeek)
    "wide admission: summary provider"
  ensure (summaryValue.requestedModel == "deepseek-chat")
    s!"wide admission: summary model {repr summaryValue.requestedModel}"
  ensure (summaryValue.mode == .finite)
    s!"wide admission: summary mode {repr summaryValue.mode}"
  ensure (summaryValue.bodyBytesCount == admissionBytes.size)
    s!"wide admission: summary body bytes {summaryValue.bodyBytesCount}"

  let deployment ← mkDeployment "deploy-syn-wide" "deepseek-chat"
  let registry ← expectOk "registry" (DeploymentRegistry.ofList [deployment])
  let plan ← expectOk "wide plan" (Llm.DeepSeek.plan registry request)
  ensure (Llm.DeepSeek.requestedModel plan == "deepseek-chat")
    "wide plan: requested model"
  ensure (Llm.DeepSeek.upstreamModel plan == "deepseek-chat")
    "wide plan: upstream model"
  ensure (Llm.DeepSeek.mode plan == .finite)
    "wide plan: mode"
  ensure (Llm.DeepSeek.bodyBytesCount plan == admissionBytes.size)
    "wide plan: body bytes count"

  let credential ← expectOk "credential"
    (Llm.DeepSeek.Credential.ofSecret "sk-synthetic-wide-key")
  let upstream ← expectOk "wide upstream"
    (Llm.DeepSeek.buildUpstreamRequest plan credential)
  ensure (Llm.Request.method upstream == "POST")
    "wide upstream: method"
  ensure (Llm.Request.origin upstream == "https://upstream.invalid")
    "wide upstream: origin"
  ensure (Llm.Request.path upstream == "/chat/completions")
    "wide upstream: path"
  ensure (Llm.Request.bodyBytes upstream == admissionBytes)
    "wide upstream: body bytes differ from admitted input bytes"
  ensure (admissionBytes == admissionBefore)
    "wide admission: input ByteArray changed across admission and planning"

  IO.println "C12a: PASS"
