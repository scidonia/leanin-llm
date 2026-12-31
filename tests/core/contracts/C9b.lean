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

def utf8Of (name : String) (bytes : ByteArray) : IO String := do
  match String.fromUTF8? bytes with
  | some text => pure text
  | none => throw <| IO.userError s!"{name}: fixture is not valid UTF-8"

def pathOf (root : System.FilePath) (rel : String) : System.FilePath :=
  System.FilePath.mk (root.toString ++ "/" ++ rel)

def expectOk {α : Type} (name : String) (res : Except Error α) : IO α := do
  match res with
  | .ok value => pure value
  | .error error =>
      throw <| IO.userError
        s!"{name}: expected ok, got {error.code.wireName} param {repr error.param}"

def readFixture (dir : System.FilePath) (sub name : String) : IO (String × ByteArray) := do
  let bytes ← IO.FS.readBinFile (pathOf dir (sub ++ "/" ++ name))
  ensure (!bytes.isEmpty) s!"{name}: fixture is empty"
  let text ← utf8Of name bytes
  pure (text, bytes)

def mkDeployment (idText model : String) : IO Deployment := do
  let id ← expectOk s!"deployment id {idText}" (DeploymentId.ofString idText)
  let origin ← expectOk "origin" (Origin.ofString "https://upstream.invalid")
  let ref ← expectOk "credential ref" (CredentialRef.ofString "env:SYNTHETIC_FIXTURE_KEY")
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

def admitBytes (bytes : ByteArray) : Except Error ValidatedRequest :=
  Llm.Request.admit RequestLimits.default {
    provider := ProviderId.deepSeek
    operation := .chatCompletions
    body := bytes
    nativeHeaders := []
  }

def checkAccepted (fixtureDir : System.FilePath) (registry : DeploymentRegistry)
    (credential : Llm.DeepSeek.Credential) (name : String) (model : String)
    (mode : Mode) : IO Unit := do
  let (text, bytes) ← readFixture fixtureDir "requests" name
  let request ← expectOk s!"{name}: admission" (admitBytes bytes)
  let summaryValue := Llm.Request.summary request
  ensure (summaryValue.provider == ProviderId.deepSeek) s!"{name}: summary provider"
  ensure (summaryValue.operation == .chatCompletions) s!"{name}: summary operation"
  ensure (summaryValue.requestedModel == model)
    s!"{name}: summary requested model {repr summaryValue.requestedModel}, expected {model}"
  ensure (summaryValue.mode == mode)
    s!"{name}: summary mode {repr summaryValue.mode}, expected {repr mode}"
  ensure (summaryValue.bodyBytesCount == bytes.size)
    s!"{name}: summary body bytes {summaryValue.bodyBytesCount}, expected {bytes.size}"
  ensure (summaryValue.nativeHeaderCount == 0) s!"{name}: summary native header count"

  let plan ← expectOk s!"{name}: plan" (Llm.DeepSeek.plan registry request)
  ensure (Llm.DeepSeek.requestedModel plan == model)
    s!"{name}: plan requested model {repr (Llm.DeepSeek.requestedModel plan)}"
  ensure (Llm.DeepSeek.upstreamModel plan == model)
    s!"{name}: plan upstream model {repr (Llm.DeepSeek.upstreamModel plan)}"
  ensure (Llm.DeepSeek.mode plan == mode) s!"{name}: plan mode"
  ensure (Llm.DeepSeek.bodyBytesCount plan == bytes.size)
    s!"{name}: plan body bytes {Llm.DeepSeek.bodyBytesCount plan}, expected {bytes.size}"
  ensure (Origin.render (Llm.DeepSeek.origin plan) == "https://upstream.invalid")
    s!"{name}: plan origin {Origin.render (Llm.DeepSeek.origin plan)}"

  let upstream ← expectOk s!"{name}: upstream"
    (Llm.DeepSeek.buildUpstreamRequest plan credential)
  ensure (Llm.Request.method upstream == "POST") s!"{name}: upstream method"
  ensure (Llm.Request.origin upstream == "https://upstream.invalid")
    s!"{name}: upstream origin"
  ensure (Llm.Request.path upstream == "/chat/completions") s!"{name}: upstream path"
  ensure (Llm.Request.query upstream == none) s!"{name}: upstream query"
  ensure (Llm.Request.bodyBytes upstream == bytes)
    s!"{name}: upstream body bytes differ from admitted fixture bytes"
  let accept := match mode with
    | .stream => "text/event-stream"
    | .finite => "application/json"
  let expectedHeaders : List (String × String) := [
    ("Host", "upstream.invalid"),
    ("Authorization", "Bearer sk-synthetic-fixture-key"),
    ("Content-Type", "application/json"),
    ("Content-Length", toString bytes.size),
    ("Accept", accept)
  ]
  ensure (Llm.Request.headers upstream == expectedHeaders)
    s!"{name}: upstream headers {repr (Llm.Request.headers upstream)}, expected {repr expectedHeaders}"

  let summaryRendered := s!"{repr summaryValue}"
  ensure (!containsSubstr summaryRendered "inert-extension-marker")
    s!"{name}: summary rendering exposes inert-extension-marker"
  ensure (!containsSubstr summaryRendered "synthetic-ünicode-marker")
    s!"{name}: summary rendering exposes synthetic-ünicode-marker"
  if name == "unknown_inert_extensions.json" then
    ensure (containsSubstr text "inert-extension-marker")
      s!"{name}: raw fixture lacks inert-extension-marker control"
  if name == "utf8_extension.json" then
    ensure (containsSubstr text "synthetic-ünicode-marker")
      s!"{name}: raw fixture lacks synthetic-ünicode-marker control"

def main : IO Unit := do
  let repoRoot ← IO.currentDir
  let fixtureDir := pathOf repoRoot "tests/fixtures"
  let chatDeployment ← mkDeployment "deploy-syn-chat" "deepseek-chat"
  let reasonerDeployment ← mkDeployment "deploy-syn-reasoner" "deepseek-reasoner"
  let registry ← expectOk "registry"
    (DeploymentRegistry.ofList [chatDeployment, reasonerDeployment])
  let credential ← expectOk "credential"
    (Llm.DeepSeek.Credential.ofSecret "sk-synthetic-fixture-key")

  checkAccepted fixtureDir registry credential "text_stream.json"
    "deepseek-chat" .stream
  checkAccepted fixtureDir registry credential "finite_stream_false.json"
    "deepseek-chat" .finite
  checkAccepted fixtureDir registry credential "finite_stream_omitted.json"
    "deepseek-chat" .finite
  checkAccepted fixtureDir registry credential "unknown_inert_extensions.json"
    "deepseek-reasoner" .stream
  checkAccepted fixtureDir registry credential "trailing_whitespace.json"
    "deepseek-chat" .stream
  checkAccepted fixtureDir registry credential "utf8_extension.json"
    "deepseek-chat" .finite

  let (_, trailingBytes) ← readFixture fixtureDir "requests" "trailing_whitespace.json"
  let trailingList := trailingBytes.toList
  ensure (trailingList.length >= 4) "trailing_whitespace.json: fixture too short"
  ensure (trailingList.drop (trailingList.length - 4) == [0x20, 0x09, 0x0D, 0x0A])
    "trailing_whitespace.json: does not end with space tab CR LF"

  let (streamText, _) ← readFixture fixtureDir "requests" "text_stream.json"
  ensure (containsSubstr streamText "stream" && containsSubstr streamText "true")
    "text_stream.json: does not carry stream true"
  let (falseText, _) ← readFixture fixtureDir "requests" "finite_stream_false.json"
  ensure (containsSubstr falseText "stream" && containsSubstr falseText "false")
    "finite_stream_false.json: does not carry stream false"
  let (omittedText, _) ← readFixture fixtureDir "requests" "finite_stream_omitted.json"
  ensure (!containsSubstr omittedText "stream")
    "finite_stream_omitted.json: carries a stream field"
  let (utf8Text, _) ← readFixture fixtureDir "requests" "utf8_extension.json"
  ensure (containsSubstr utf8Text "héllo ✓ 😀")
    "utf8_extension.json: missing UTF-8 payload"

  IO.println "C9b: PASS"
