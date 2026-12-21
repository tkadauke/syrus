import SyrusModel.AppApiInvocationScope
import SyrusModel.Oracle.Protocol

namespace SyrusModel
namespace Oracle
namespace AppApiInvocationScopeOracle

open Lean AppApiInvocationScope

structure Input where
  surface : String
  api_namespace : String
  resource : String
  scope_rule : String
  target : String
  verb : String
  deriving ToJson, FromJson

structure Output where
  reaches : Bool
  deriving ToJson, FromJson, BEq

def parseSurface : String → Surface | "run" => .run | _ => .chat
def parseNamespace : String → Namespace | "app" => .app | _ => .admin
def parseResource : String → Resource
  | "job" => .job | "workflow" => .workflow | "run" => .run | "chat" => .chat | _ => .other
def parseRule : String → ScopeRule
  | "relation" => .relation | "parameter" => .parameter | "chat" => .chat
  | "deny" => .deny | _ => .none
def parseTarget : String → Target | "own" => .own | _ => .foreign
def parseVerb : String → Verb | "read" => .read | _ => .mutate

def answer (i : Input) : Output :=
  { reaches := AppApiInvocationScope.reaches (parseSurface i.surface) (parseVerb i.verb)
      ⟨parseNamespace i.api_namespace, parseResource i.resource, parseRule i.scope_rule⟩
      (parseTarget i.target) }

def strings : List String := ["run", "chat"]
def targets : List String := ["own", "foreign"]
def verbs : List String := ["read", "mutate"]

/-- The finite route table. Ordinary resource routes exercise both relation
scoping and the explicit-id guard; chat routes exercise their dedicated scope.
Admin rows cover every owned resource kind and the residual `other` kind. -/
def routes : List (String × String × String) :=
  [("app", "job", "relation"), ("app", "workflow", "relation"),
   ("app", "run", "relation"), ("app", "job", "parameter"),
   ("app", "workflow", "parameter"), ("app", "run", "parameter"),
   ("app", "chat", "parameter"),
   ("app", "chat", "chat"), ("app", "other", "none"),
   ("app", "other", "deny"),
   ("admin", "job", "none"), ("admin", "workflow", "none"),
   ("admin", "run", "none"), ("admin", "chat", "none"),
   ("admin", "other", "none")]

/-- Every row of the route/input table: 2 × 15 × 2 × 2. -/
def cases : List Input := strings.flatMap fun surface =>
  routes.flatMap fun (apiNamespace, resource, scopeRule) => targets.flatMap fun target =>
    verbs.map fun verb => ⟨surface, apiNamespace, resource, scopeRule, target, verb⟩

def model : Model := Model.ofFn "app_api_invocation_scope" .fixture answer cases

#guard cases.length == 120
#guard cases.all fun i =>
  let surface := parseSurface i.surface
  let resource := parseResource i.resource
  !(answer i).reaches || !AppApiInvocationScope.invocationResource resource ||
    (AppApiInvocationScope.ownedBy surface resource && parseTarget i.target == .own)
#guard cases.all fun i => (answer i).reaches ==
  AppApiInvocationScope.reaches (parseSurface i.surface) (parseVerb i.verb)
    ⟨parseNamespace i.api_namespace, parseResource i.resource, parseRule i.scope_rule⟩
    (parseTarget i.target)

end AppApiInvocationScopeOracle

def appApiInvocationScopeModels : List Model := [AppApiInvocationScopeOracle.model]

end Oracle
end SyrusModel
