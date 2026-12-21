/-!
# Container launches stay inside their workload policy

The backend resolves either the grader or chat-agent policy, checks that the
policy is available, builds the bind mounts and network in `RunSpec`, and then
launches through Docker CLI or the broker. Both launchers drop every Linux
capability and enable no-new-privileges.

The model abstracts paths to their policy role. A request has one workspace
mount and may ask for a read-only mount or artifact mount; configured grader
tool paths and the MCP socket are the two backend-added roles. A chat request
also has its one provider-home mount. `accepted` mirrors the mount-related
part of `ChatAgent#available?`; the other availability checks (kind, configured
egress/profile, and workdir containment) can only refuse a launch and cannot
add authority. Graders accept the request mount shapes represented here.

The theorems are structural over every Boolean combination in this domain,
not a bounded search: every launched mount has a role allowed by its selected
policy, its network is allowed, and both launchers grant no capabilities.
-/

namespace ContainerExecutionModel
namespace WorkloadPolicy

inductive Policy where | grader | chat deriving DecidableEq, Repr
inductive Mount where | workspace | providerHome | readOnly | artifacts | tool | mcp deriving DecidableEq, Repr
inductive Network where | none | dedicated deriving DecidableEq, Repr

structure Input where
  policy : Policy
  readOnly : Bool
  artifacts : Bool
  tool : Bool
  mcp : Bool
  deriving Repr

structure Launch where
  mounts : List Mount
  network : Network
  dockerDropsAll : Bool
  brokerDropsAll : Bool
  deriving Repr

def accepted : Input → Bool
  | ⟨.grader, _, _, _, _⟩ => true
  | ⟨.chat, ro, artifacts, _, mcp⟩ => !ro && !artifacts && mcp

def mounts : Input → List Mount
  | ⟨.grader, ro, artifacts, tool, mcp⟩ =>
      [.workspace] ++ (if ro then [.readOnly] else []) ++
        (if artifacts then [.artifacts] else []) ++
        (if tool then [.tool] else []) ++ (if mcp then [.mcp] else [])
  | ⟨.chat, ro, artifacts, _, mcp⟩ =>
      [.workspace, .providerHome] ++ (if ro then [.readOnly] else []) ++
        (if artifacts then [.artifacts] else []) ++ (if mcp then [.mcp] else [])

def network : Policy → Network | .grader => .none | .chat => .dedicated

def launch (i : Input) : Option Launch :=
  if accepted i then some ⟨mounts i, network i.policy, true, true⟩ else none

def mountAllowed : Policy → Mount → Bool
  | .grader, .providerHome => false
  | .grader, _ => true
  | .chat, .workspace | .chat, .providerHome | .chat, .mcp => true
  | .chat, _ => false

def networkAllowed : Policy → Network → Bool
  | .grader, .none => true
  | .chat, .dedicated => true
  | _, _ => false

theorem launched_mounts_allowed (i : Input) (out : Launch) (h : launch i = some out) :
    out.mounts.all (mountAllowed i.policy) = true := by
  cases i with
  | mk policy ro artifacts tool mcp =>
    cases policy <;> cases ro <;> cases artifacts <;> cases tool <;> cases mcp <;>
      simp [launch, accepted, mounts, mountAllowed] at h ⊢ <;> subst out <;> decide

theorem launched_network_allowed (i : Input) (out : Launch) (h : launch i = some out) :
    networkAllowed i.policy out.network = true := by
  cases i with
  | mk policy ro artifacts tool mcp =>
    cases policy <;> cases ro <;> cases artifacts <;> cases tool <;> cases mcp <;>
      simp [launch, accepted, network, networkAllowed] at h ⊢ <;> subst out <;> decide

theorem launched_without_capabilities (i : Input) (out : Launch) (h : launch i = some out) :
    out.dockerDropsAll = true ∧ out.brokerDropsAll = true := by
  cases i with
  | mk policy ro artifacts tool mcp =>
    cases policy <;> cases ro <;> cases artifacts <;> cases tool <;> cases mcp <;>
      simp [launch, accepted] at h ⊢ <;> subst out <;> decide

end WorkloadPolicy
end ContainerExecutionModel
