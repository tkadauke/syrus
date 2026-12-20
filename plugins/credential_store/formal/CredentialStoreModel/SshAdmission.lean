/-!
# SSH execution reaches only an enrolled, matching host

`SshExec` first admits the invocation and credential, then builds a
`UserKnownHostsFile` from the enrolled key, parses that key for the requested
host and port again, and only then calls the SSH runner.  `admitted` models
that complete path.  The booleans abstract string validation and cryptographic
key parsing to the success/failure answers of the mirrored Ruby methods; the
fixture drives both answers through those real methods.

The theorem is over every input in this Boolean domain, not a bounded trace or
one schedule.  SSH admission has no concurrent transition: enrollment is
copied into the broker lease metadata before the runner path begins.
-/

namespace CredentialStoreModel
namespace SshAdmission

structure Input where
  inputValid : Bool
  hostAuthorized : Bool
  metadataMatches : Bool
  constrained : Bool
  enrolled : Bool
  keyMatches : Bool
  chat : Bool
  allowRisky : Bool
  allowUnconstrained : Bool
  risky : Bool
  permissionAuthorized : Bool
  deriving DecidableEq, Repr

/-- `validate_inputs!`, `credential_denial_reason`, `with_known_hosts`, and
`run_ssh`, in call order. -/
def admitted (i : Input) : Bool :=
  i.inputValid &&
  i.hostAuthorized &&
  i.metadataMatches &&
  (i.constrained || i.allowUnconstrained) &&
  i.enrolled &&
  i.keyMatches &&
  !(i.chat && (i.allowRisky || i.allowUnconstrained)) &&
  (!i.risky || i.allowRisky || (i.chat && i.permissionAuthorized))

/-- A chat's two explicit allowance arguments are self-authorization.  A
permission bound to the exact invocation is external authorization and is
therefore deliberately not included here. -/
def chatSelfAuthorized (i : Input) : Bool :=
  i.chat && (i.allowRisky || i.allowUnconstrained)

theorem execution_requires_enrolled_matching_authorized_host (i : Input) :
    admitted i = true →
      i.hostAuthorized = true ∧ i.enrolled = true ∧ i.keyMatches = true := by
  intro h
  simp [admitted] at h
  obtain ⟨⟨⟨⟨⟨⟨⟨_, host⟩, _⟩, _⟩, enrolled⟩, key⟩, _⟩, _⟩ := h
  exact ⟨host, enrolled, key⟩

theorem execution_never_uses_chat_self_authorization (i : Input) :
    admitted i = true → chatSelfAuthorized i = false := by
  intro h
  simp [admitted, chatSelfAuthorized] at *
  obtain ⟨⟨⟨⟨⟨⟨⟨_, _⟩, _⟩, _⟩, _⟩, _⟩, noSelf⟩, _⟩ := h
  intro chatTrue
  rcases noSelf with chatFalse | flags
  · simp [chatTrue] at chatFalse
  · exact flags

end SshAdmission
end CredentialStoreModel
