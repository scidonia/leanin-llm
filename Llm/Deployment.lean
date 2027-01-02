import Llm.Error

/-!
# `Llm.Deployment`

Provider identifiers, operations and request modes shared by deployment configuration and request
admission, together with validated deployment identities, origins, credential references and the
opaque validated deployment registry.
-/

namespace Llm.Deployment

open Llm.Error

private def isProviderChar (c : Char) : Bool :=
  let n := c.toNat
  (97 ≤ n && n ≤ 122) || (65 ≤ n && n ≤ 90) || (48 ≤ n && n ≤ 57)
    || c == '-' || c == '_' || c == '.'

private def isValidProviderName (name : String) : Bool :=
  !name.isEmpty && name.length ≤ 64 && name.toList.all isProviderChar

private structure ProviderIdImpl where
  valueValue : String
deriving DecidableEq, Repr

/-- A validated non-empty provider identifier. Built only by `ProviderId.ofString`. -/
@[irreducible] def ProviderId : Type := ProviderIdImpl

private def mkProviderId (value : String) : ProviderId := by
  unfold ProviderId
  exact { valueValue := value }

namespace ProviderId

instance : DecidableEq ProviderId := by
  unfold ProviderId
  exact inferInstance

instance : Repr ProviderId := by
  unfold ProviderId
  exact inferInstance

/-- Validate a provider identifier, rejecting empty, oversized or out-of-alphabet names. -/
def ofString (name : String) : Except Error ProviderId :=
  if isValidProviderName name then .ok (mkProviderId name)
  else .error { code := .invalidParameter, param := some "provider" }

/-- The identifier string of a validated provider. -/
def value (provider : ProviderId) : String := by
  unfold ProviderId at provider
  have impl : ProviderIdImpl := provider
  exact impl.valueValue

/-- The DeepSeek provider identifier, wire name `"deepseek"`. -/
def deepSeek : ProviderId := mkProviderId "deepseek"

/-- The OpenAI provider identifier, wire name `"openai"`. -/
def openAI : ProviderId := mkProviderId "openai"

/-- The Anthropic provider identifier, wire name `"anthropic"`. -/
def anthropic : ProviderId := mkProviderId "anthropic"

end ProviderId

/-- The provider exchange operation a request is addressed to. -/
inductive Operation where
  | chatCompletions
  | responses
  | messages
deriving DecidableEq, Repr

/-- The response delivery mode of a request. Omitted `stream` defaults to finite. -/
inductive Mode where
  | finite
  | stream
deriving DecidableEq, Repr

/-- The usage accounting role of a deployment, supplied explicitly by trusted configuration. -/
inductive UsageRole where
  | owner
  | relay
deriving DecidableEq, Repr

private structure DeploymentIdImpl where
  valueValue : String

/-- A validated non-empty deployment identifier. Built only by `DeploymentId.ofString`. -/
@[irreducible] def DeploymentId : Type := DeploymentIdImpl

private def mkDeploymentId (value : String) : DeploymentId := by
  unfold DeploymentId
  exact { valueValue := value }

namespace DeploymentId

/-- Validate a deployment identifier, rejecting empty, oversized or out-of-alphabet names. -/
def ofString (name : String) : Except Error DeploymentId :=
  if isValidProviderName name then .ok (mkDeploymentId name)
  else .error { code := .invalidParameter, param := some "id" }

/-- The identifier string of a validated deployment id. -/
def value (id : DeploymentId) : String := by
  unfold DeploymentId at id
  have impl : DeploymentIdImpl := id
  exact impl.valueValue

end DeploymentId

private def isVisibleAsciiChar (c : Char) : Bool :=
  let n := c.toNat
  33 ≤ n && n ≤ 126

private def isAsciiDigit (c : Char) : Bool :=
  let n := c.toNat
  48 ≤ n && n ≤ 57

private def isHostLabelChar (c : Char) : Bool :=
  isAsciiDigit c
    || (let n := c.toNat; (97 ≤ n && n ≤ 122) || (65 ≤ n && n ≤ 90))
    || c == '-'

private def validHostLabel (label : String) : Bool :=
  let chars := label.toList
  if chars.isEmpty || chars.length > 63 then false
  else if !chars.all isHostLabelChar then false
  else
    match chars with
    | first :: _ =>
        match chars.reverse with
        | last :: _ => first != '-' && last != '-'
        | [] => false
    | [] => false

private def isValidHost (host : String) : Bool :=
  !host.isEmpty && host.length ≤ 253
    && (host.splitOn ".").all validHostLabel

private def parsePort (text : String) : Option Nat :=
  let chars := text.toList
  if chars.isEmpty || chars.length > 5 || !chars.all isAsciiDigit then none
  else
    let digits := chars.map (fun c => c.toNat - 48)
    let value := digits.foldl (fun acc digit => acc * 10 + digit) 0
    if 1 ≤ value && value ≤ 65535 then some value else none

private def parseOriginParts (value : String) : Option (String × Option Nat) :=
  match value.toList with
  | 'h' :: 't' :: 't' :: 'p' :: 's' :: ':' :: '/' :: '/' :: rest =>
      let authority := String.ofList rest
      if authority.isEmpty then none
      else if !authority.toList.all (fun c => isHostLabelChar c || c == '.' || c == ':') then
        none
      else
        match authority.splitOn ":" with
        | [host] =>
            if isValidHost host then some (host, none) else none
        | [host, portText] =>
            if isValidHost host then
              match parsePort portText with
              | some port => some (host, some port)
              | none => none
            else none
        | _ => none
  | _ => none

private structure OriginImpl where
  hostValue : String
  portValue : Option Nat

/-- A validated canonical HTTPS origin. Built only by `Origin.ofString`. -/
@[irreducible] def Origin : Type := OriginImpl

private def mkOrigin (host : String) (port : Option Nat) : Origin := by
  unfold Origin
  exact { hostValue := host, portValue := port }

namespace Origin

/-- Validate a canonical origin: `https` scheme, valid host, optional decimal port `1..65535`,
and no path, query, fragment, userinfo, whitespace or control characters. -/
def ofString (value : String) : Except Error Origin :=
  match parseOriginParts value with
  | some (host, port) => .ok (mkOrigin host port)
  | none => .error { code := .invalidOrigin, param := some "origin" }

/-- Render a validated origin in canonical `https://host[:port]` form. -/
def render (origin : Origin) : String := by
  unfold Origin at origin
  have impl : OriginImpl := origin
  exact match impl.portValue with
    | none => "https://" ++ impl.hostValue
    | some port => "https://" ++ impl.hostValue ++ ":" ++ toString port

end Origin

private def isValidCredentialRefLabel (label : String) : Bool :=
  !label.isEmpty && label.length ≤ 128 && label.toList.all isVisibleAsciiChar

private structure CredentialRefImpl where
  labelValue : String

/-- An opaque non-secret reference label naming where a credential is resolved from. It cannot be
constructed, projected or printed outside this module. -/
@[irreducible] def CredentialRef : Type := CredentialRefImpl

private def mkCredentialRef (label : String) : CredentialRef := by
  unfold CredentialRef
  exact { labelValue := label }

namespace CredentialRef

/-- Validate a non-empty, bounded, visible-ASCII credential reference label. -/
def ofString (label : String) : Except Error CredentialRef :=
  if isValidCredentialRefLabel label then .ok (mkCredentialRef label)
  else .error { code := .invalidCredentialRef, param := some "credentialRef" }

end CredentialRef

/-- The non-secret reference label of a validated credential reference. -/
def credentialRefLabel (ref : CredentialRef) : String := by
  unfold CredentialRef at ref
  have impl : CredentialRefImpl := ref
  exact impl.labelValue

private def isValidApiVersion (value : String) : Bool :=
  !value.isEmpty && value.length ≤ 64 && value.toList.all isVisibleAsciiChar

/-- A trusted deployment: one explicit provider, operation, requested model, origin, API
version, optional beta version, credential reference and usage role. -/
structure Deployment where
  id : DeploymentId
  provider : ProviderId
  operation : Operation
  requestedModel : String
  upstreamModel : Option String
  origin : Origin
  apiVersion : Option String
  betaVersion : Option String := none
  credentialRef : CredentialRef
  usageRole : UsageRole

private structure DeploymentKey where
  providerName : String
  operation : Operation
  requestedModel : String

private def validateDeployment (seen : List DeploymentKey) (deployment : Deployment) :
    Except Error (List DeploymentKey) := do
  match deployment.apiVersion with
  | some version =>
      if isValidApiVersion version then pure ()
      else throw { code := .invalidApiVersion, param := some "apiVersion" }
  | none => pure ()
  match deployment.betaVersion with
  | some version =>
      if isValidApiVersion version then pure ()
      else throw { code := .invalidApiVersion, param := some "betaVersion" }
  | none => pure ()
  let key : DeploymentKey := {
    providerName := deployment.provider.value
    operation := deployment.operation
    requestedModel := deployment.requestedModel
  }
  if seen.any (fun existing =>
      existing.providerName == key.providerName
        && existing.operation == key.operation
        && existing.requestedModel == key.requestedModel) then
    throw { code := .duplicateDeployment }
  pure (key :: seen)

private def validateDeployments (seen : List DeploymentKey) :
    List Deployment -> Except Error (List Deployment)
  | [] => pure []
  | deployment :: rest => do
      let seen' ← validateDeployment seen deployment
      let checked ← validateDeployments seen' rest
      pure (deployment :: checked)

private structure DeploymentRegistryImpl where
  entriesValue : List Deployment

/-- An opaque validated registry of deployments. Built only by `DeploymentRegistry.ofList`,
which rejects duplicate `(provider, operation, requestedModel)` keys and invalid configuration. -/
@[irreducible] def DeploymentRegistry : Type := DeploymentRegistryImpl

private def mkDeploymentRegistry (entries : List Deployment) : DeploymentRegistry := by
  unfold DeploymentRegistry
  exact { entriesValue := entries }

private def registryEntries (registry : DeploymentRegistry) : List Deployment := by
  unfold DeploymentRegistry at registry
  have impl : DeploymentRegistryImpl := registry
  exact impl.entriesValue

namespace DeploymentRegistry

/-- Build a validated deployment registry, rejecting duplicate keys and invalid API or beta
versions. -/
def ofList (deployments : List Deployment) : Except Error DeploymentRegistry := do
  let checked ← validateDeployments [] deployments
  pure (mkDeploymentRegistry checked)

/-- Look up a deployment by `(provider, operation, requestedModel)` only; `upstreamModel` is
never consulted as a selector. -/
def lookup (registry : DeploymentRegistry) (provider : ProviderId) (operation : Operation)
    (requestedModel : String) : Option Deployment :=
  (registryEntries registry).find? (fun deployment =>
    deployment.provider == provider
      && deployment.operation == operation
      && deployment.requestedModel == requestedModel)

/-- The deployment entries in registry order. -/
def entries (registry : DeploymentRegistry) : List Deployment := registryEntries registry

/-- The number of deployments in the registry. -/
def size (registry : DeploymentRegistry) : Nat := (entries registry).length

end DeploymentRegistry

end Llm.Deployment
