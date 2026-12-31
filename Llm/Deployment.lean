import Llm.Error

/-!
# `Llm.Deployment`

Provider identifiers, operations and request modes shared by deployment configuration and request
admission. Deployment records, origins, credential references and the validated deployment registry
are built on these types.
-/

namespace Llm.Deployment

open Llm.Error

private def isProviderChar (c : Char) : Bool :=
  let n := c.toNat
  (97 ≤ n && n ≤ 122) || (65 ≤ n && n ≤ 90) || (48 ≤ n && n ≤ 57)
    || c == '-' || c == '_' || c == '.'

private def isValidProviderName (name : String) : Bool :=
  !name.isEmpty && name.length ≤ 64 && name.toList.all isProviderChar

/-- A validated non-empty provider identifier. Only validated names can be constructed. -/
structure ProviderId where
  private impl : String
deriving DecidableEq, Repr

namespace ProviderId

/-- Validate a provider identifier, rejecting empty, oversized or out-of-alphabet names. -/
def ofString (name : String) : Except Error ProviderId :=
  if isValidProviderName name then .ok { impl := name }
  else .error { code := .invalidParameter, param := some "provider" }

/-- The identifier string of a validated provider. -/
def value (provider : ProviderId) : String := provider.impl

/-- The DeepSeek provider identifier, wire name `"deepseek"`. -/
def deepSeek : ProviderId := { impl := "deepseek" }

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

end Llm.Deployment
