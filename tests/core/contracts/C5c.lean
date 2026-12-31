import Llm

open Llm
open Llm.Error
open Llm.Limits
open Llm.Deployment

def ensure (cond : Bool) (msg : String) : IO Unit := do
  if !cond then
    throw <| IO.userError msg

def expectOk {α : Type} (name : String) (res : Except Error α) : IO α := do
  match res with
  | .ok value => pure value
  | .error e =>
      throw <| IO.userError
        s!"{name}: expected ok, got {e.code.wireName} param {repr e.param}"

def containsSubstr (hay needle : String) : Bool :=
  (hay.splitOn needle).length > 1

def headerValue? (headers : List (String × String)) (name : String) : Option String :=
  match headers.find? (fun (headerName, _) => headerName == name) with
  | some (_, value) => some value
  | none => none

def withoutAuthorization (headers : List (String × String)) : List (String × String) :=
  headers.filter (fun (name, _) => name != "Authorization")

def main : IO Unit := do
  let body := "{\"model\":\"deepseek-chat\",\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}"
  let id ← expectOk "deployment id" (DeploymentId.ofString "deploy-c5c")
  let origin ← expectOk "origin" (Origin.ofString "https://api.deepseek.com:8443")
  let credentialRef ← expectOk "credential ref"
    (CredentialRef.ofString "env:DEEPSEEK_PROD_KEY")
  let deployment : Deployment := {
    id := id
    provider := ProviderId.deepSeek
    operation := .chatCompletions
    requestedModel := "deepseek-chat"
    upstreamModel := none
    origin := origin
    apiVersion := none
    credentialRef := credentialRef
    usageRole := .owner
  }
  let registry ← expectOk "registry" (DeploymentRegistry.ofList [deployment])
  let input : Llm.Request.RequestInput := {
    provider := ProviderId.deepSeek
    operation := .chatCompletions
    body := body.toUTF8
    nativeHeaders := []
  }
  let request ← expectOk "admission" (Llm.Request.admit RequestLimits.default input)
  let plan ← expectOk "plan" (Llm.DeepSeek.plan registry request)
  let secretA := "sk-synthetic-alpha-1"
  let secretB := "sk-synthetic-beta-2"
  let credA ← expectOk "credential A"
    (Llm.DeepSeek.Credential.ofSecret secretA)
  let credB ← expectOk "credential B"
    (Llm.DeepSeek.Credential.ofSecret secretB)

  let beforeSummary := Llm.DeepSeek.summary plan
  let beforeUpstreamModel := Llm.DeepSeek.upstreamModel plan
  let beforeMode := Llm.DeepSeek.mode plan
  let beforeBodyCount := Llm.DeepSeek.bodyBytesCount plan
  let beforeRequestedModel := Llm.DeepSeek.requestedModel plan
  let beforeOrigin := Origin.render (Llm.DeepSeek.origin plan)
  let beforeApiVersion := Llm.DeepSeek.apiVersion plan
  let beforeRefLabel := credentialRefLabel (Llm.DeepSeek.credentialRef plan)
  let beforeDeploymentId := DeploymentId.value (Llm.DeepSeek.deploymentId plan)
  let beforeUsageRole := Llm.DeepSeek.usageRole plan

  let upstreamA1 ← expectOk "build A first"
    (Llm.DeepSeek.buildUpstreamRequest plan credA)
  let upstreamB ← expectOk "build B"
    (Llm.DeepSeek.buildUpstreamRequest plan credB)
  let upstreamA2 ← expectOk "build A second"
    (Llm.DeepSeek.buildUpstreamRequest plan credA)

  let headersA1 := Llm.Request.headers upstreamA1
  let headersB := Llm.Request.headers upstreamB
  let headersA2 := Llm.Request.headers upstreamA2
  for (name, headers) in [("A first", headersA1), ("B", headersB), ("A second", headersA2)] do
    ensure (headers.length == 5)
      s!"{name} header count: got {headers.length}"

  ensure (headersA1 == headersA2)
    s!"repeated same-credential builds differed: first {repr headersA1}, second {repr headersA2}"
  ensure (headerValue? headersA1 "Authorization" == some ("Bearer " ++ secretA))
    s!"A first Authorization: got {repr (headerValue? headersA1 "Authorization")}"
  ensure (headerValue? headersA2 "Authorization" == some ("Bearer " ++ secretA))
    s!"A second Authorization: got {repr (headerValue? headersA2 "Authorization")}"
  ensure (headerValue? headersB "Authorization" == some ("Bearer " ++ secretB))
    s!"B Authorization: got {repr (headerValue? headersB "Authorization")}"
  ensure (withoutAuthorization headersA1 == withoutAuthorization headersB)
    s!"credential change altered headers other than Authorization: A {repr (withoutAuthorization headersA1)}, B {repr (withoutAuthorization headersB)}"
  ensure (headersA1 != headersB)
    "different credentials produced identical header lists"

  ensure (Llm.Request.bodyBytes upstreamA1 == body.toUTF8)
    "A first body bytes differ from admitted bytes"
  ensure (Llm.Request.bodyBytes upstreamB == body.toUTF8)
    "B body bytes differ from admitted bytes"
  ensure (Llm.Request.bodyBytes upstreamA2 == body.toUTF8)
    "A second body bytes differ from admitted bytes"
  ensure (Llm.Request.bodyBytes upstreamA1 == Llm.Request.bodyBytes upstreamA2)
    "repeated same-credential builds yielded different body bytes"
  ensure (Llm.Request.bodyBytes upstreamA1 == Llm.Request.bodyBytes upstreamB)
    "different-credential builds yielded different body bytes"

  ensure (Llm.DeepSeek.summary plan == beforeSummary)
    "plan summary changed after upstream builds"
  ensure (Llm.DeepSeek.upstreamModel plan == beforeUpstreamModel)
    "plan upstream model changed after upstream builds"
  ensure (Llm.DeepSeek.mode plan == beforeMode)
    "plan mode changed after upstream builds"
  ensure (Llm.DeepSeek.bodyBytesCount plan == beforeBodyCount)
    "plan body byte count changed after upstream builds"
  ensure (Llm.DeepSeek.requestedModel plan == beforeRequestedModel)
    "plan requested model changed after upstream builds"
  ensure (Origin.render (Llm.DeepSeek.origin plan) == beforeOrigin)
    "plan origin changed after upstream builds"
  ensure (Llm.DeepSeek.apiVersion plan == beforeApiVersion)
    "plan api version changed after upstream builds"
  ensure (credentialRefLabel (Llm.DeepSeek.credentialRef plan) == beforeRefLabel)
    "plan credential reference changed after upstream builds"
  ensure (DeploymentId.value (Llm.DeepSeek.deploymentId plan) == beforeDeploymentId)
    "plan deployment id changed after upstream builds"
  ensure (Llm.DeepSeek.usageRole plan == beforeUsageRole)
    "plan usage role changed after upstream builds"

  let planSurfaces : List String := [
    reprStr (Llm.DeepSeek.summary plan),
    Llm.DeepSeek.upstreamModel plan,
    Llm.DeepSeek.requestedModel plan,
    reprStr (Llm.DeepSeek.mode plan),
    reprStr (Llm.DeepSeek.bodyBytesCount plan),
    Origin.render (Llm.DeepSeek.origin plan),
    reprStr (Llm.DeepSeek.apiVersion plan),
    credentialRefLabel (Llm.DeepSeek.credentialRef plan),
    DeploymentId.value (Llm.DeepSeek.deploymentId plan),
    reprStr (Llm.DeepSeek.usageRole plan)
  ]
  ensure (containsSubstr secretA "sk-synthetic-alpha-1"
      && containsSubstr secretB "sk-synthetic-beta-2")
    "affirmative control failed: raw secret strings"
  ensure (containsSubstr (Llm.DeepSeek.Credential.authorizationHeaderValue credA) secretA
      && containsSubstr (Llm.DeepSeek.Credential.authorizationHeaderValue credB) secretB)
    "affirmative control failed: Authorization header values"
  for surface in planSurfaces do
    ensure (!containsSubstr surface secretA
        && !containsSubstr surface secretB)
      s!"credential appeared in plan surface {repr surface}"

  IO.println "C5c: PASS"
