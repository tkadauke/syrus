/-!
# App API invocation-token confinement

This model mirrors the app API's invocation gates as a finite route table.
An invocation is identified by its surface (`run` or `chat`), routes are in
the ordinary app or admin namespace, and resource-bearing routes select a
Job, Workflow, Run, or Chat by an invocation-scoped relation, an explicit id
parameter, or the dedicated chat scope. All other app resources are outside
the ownership claim but remain in the table so route admission is total.

`confined` proves the claim for every input in this finite domain: a request
that reaches a modeled owned resource uses the token's own resource, and no
run or chat token reaches admin. `before_admin_refusal` retains the
counterexample for the old admin behavior, where an admin-owned invocation
token could reach the admin namespace.
-/

namespace SyrusModel
namespace AppApiInvocationScope

inductive Surface where | run | chat deriving DecidableEq, Repr
inductive Namespace where | app | admin deriving DecidableEq, Repr
inductive Resource where | job | workflow | run | chat | other deriving DecidableEq, Repr
inductive ScopeRule where | relation | parameter | chat | none | deny deriving DecidableEq, Repr
inductive Target where | own | foreign deriving DecidableEq, Repr
inductive Verb where | read | mutate deriving DecidableEq, Repr

structure Route where
  apiNamespace : Namespace
  resource : Resource
  scopeRule : ScopeRule

def ownedBy : Surface → Resource → Bool
  | .run, .job | .run, .workflow | .run, .run | .chat, .chat => true
  | _, _ => false

def invocationResource : Resource → Bool
  | .job | .workflow | .run | .chat => true
  | .other => false

def routeScopeAllows (surface : Surface) (route : Route) (target : Target) : Bool :=
  match route.scopeRule with
  | .relation | .parameter =>
      (!invocationResource route.resource || ownedBy surface route.resource) && target == .own
  | .chat => surface == .chat && route.resource == .chat && target == .own
  | .none => !invocationResource route.resource
  | .deny => false

/-- The composed result of admin refusal, the read-only CLI gate, and the
resource scope. -/
def reaches (surface : Surface) (verb : Verb) (route : Route) (target : Target) : Bool :=
  route.apiNamespace == .app && verb == .read && routeScopeAllows surface route target

def safe (surface : Surface) (verb : Verb) (route : Route) (target : Target) : Bool :=
  !reaches surface verb route target ||
    (route.apiNamespace == .app &&
      (!invocationResource route.resource || (ownedBy surface route.resource && target == .own)))

theorem confined (surface : Surface) (verb : Verb) (route : Route) (target : Target) :
    safe surface verb route target = true := by
  cases surface <;> cases verb <;> cases route with
  | mk apiNamespace resource scopeRule =>
      cases apiNamespace <;> cases resource <;> cases scopeRule <;> cases target <;> decide

def oldReachesWithoutAdminRefusal
    (surface : Surface) (verb : Verb) (route : Route) (target : Target) : Bool :=
  verb == .read && routeScopeAllows surface route target

theorem before_admin_refusal :
    oldReachesWithoutAdminRefusal .run .read ⟨.admin, .run, .relation⟩ .own = true := by
  decide

def oldRouteScopeAllows (surface : Surface) (route : Route) (target : Target) : Bool :=
  match route.scopeRule with
  | .relation | .parameter => !ownedBy surface route.resource || target == .own
  | .chat => surface == .chat && route.resource == .chat && target == .own
  | .none => !ownedBy surface route.resource
  | .deny => false

/-- Before cross-resource allowlists became explicit, a chat invocation could
read a foreign Job through a relation-scoped route. -/
theorem before_chat_cross_resource_confinement :
    oldRouteScopeAllows .chat ⟨.app, .job, .relation⟩ .foreign = true := by
  decide

end AppApiInvocationScope
end SyrusModel
