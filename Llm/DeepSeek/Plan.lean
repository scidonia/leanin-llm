import Llm.Error
import Llm.Deployment
import Llm.Request

/-!
# `Llm.DeepSeek.Plan`

The DeepSeek exchange plan entry point and its sealed credential. Planning states under
`Llm.DeepSeek` are thin re-exports of the opaque plan defined in `Llm/Request.lean`, which owns
the validated request and its sealed body bytes.
-/

namespace Llm.DeepSeek

open Llm.Error
open Llm.Deployment
open Llm.Request

private def isValidCredentialChar (c : Char) : Bool :=
  let n := c.toNat
  33 ≤ n && n ≤ 126

private def isValidCredentialSecret (secret : String) : Bool :=
  !secret.isEmpty && secret.toList.all isValidCredentialChar

private structure CredentialImpl where
  secretValue : String

/-- An opaque credential secret. It cannot be constructed, projected or printed outside this
module; the only projection yields the `Authorization` header value. -/
@[irreducible] def Credential : Type := CredentialImpl

private def mkCredential (secret : String) : Credential := by
  unfold Credential
  exact { secretValue := secret }

namespace Credential

/-- Validate a credential secret, rejecting empty values, CR, LF, NUL, whitespace or any
non-visible ASCII byte. -/
def ofSecret (secret : String) : Except Error Credential :=
  if isValidCredentialSecret secret then .ok (mkCredential secret)
  else .error { code := .invalidCredential }

/-- The `Authorization` header value for a credential: `"Bearer " ++ secret`. The only
projection of a credential. -/
def authorizationHeaderValue (credential : Credential) : String := by
  unfold Credential at credential
  have impl : CredentialImpl := credential
  exact "Bearer " ++ impl.secretValue

end Credential

/-- The opaque planned exchange, re-exported from `Llm.Request`. -/
abbrev ExchangePlan := Llm.Request.ExchangePlan

/-- The payload-free summary of the admitted request the plan was built from. -/
def summary (plan : ExchangePlan) : RequestSummary := Llm.Request.planSummary plan

/-- The identifier of the selected deployment. -/
def deploymentId (plan : ExchangePlan) : DeploymentId :=
  Llm.Request.planDeploymentId plan

/-- The requested model of the planned exchange. -/
def requestedModel (plan : ExchangePlan) : String :=
  Llm.Request.planRequestedModel plan

/-- The resolved upstream model of the planned exchange. -/
def upstreamModel (plan : ExchangePlan) : String :=
  Llm.Request.planUpstreamModel plan

/-- The response delivery mode of the planned exchange. -/
def mode (plan : ExchangePlan) : Mode := Llm.Request.planMode plan

/-- The explicit usage role of the selected deployment. -/
def usageRole (plan : ExchangePlan) : UsageRole := Llm.Request.planUsageRole plan

/-- The byte count of the admitted native request body. -/
def bodyBytesCount (plan : ExchangePlan) : Nat := Llm.Request.planBodyBytesCount plan

/-- The canonical origin of the selected deployment. -/
def origin (plan : ExchangePlan) : Origin := Llm.Request.planOrigin plan

/-- The optional API version of the selected deployment. -/
def apiVersion (plan : ExchangePlan) : Option String := Llm.Request.planApiVersion plan

/-- The non-secret credential reference of the selected deployment. -/
def credentialRef (plan : ExchangePlan) : CredentialRef :=
  Llm.Request.planCredentialRef plan

/-- Plan a DeepSeek exchange by delegating to the sealed planner in `Llm.Request`: it requires
the DeepSeek provider and Chat Completions operation, looks up the deployment by
`(provider, operation, requestedModel)`, refuses a missing deployment or a rewritten upstream
model, and resolves an absent `upstreamModel` to `requestedModel`. No credential is touched by
planning. -/
def plan (registry : DeploymentRegistry) (request : ValidatedRequest) :
    Except Error ExchangePlan :=
  Llm.Request.plan registry request

end Llm.DeepSeek
