/-!
# Brokered preview destination safety

This model mirrors preview capability parsing, `NetworkGuard` destination
checks, the controller's initial authorization and redirect authorization
callback, and `PreviewSession::Broker::Fetch#call`.

Origins and HTTP methods are quotiented to natural-number identities. A hop's
`networkSafe` fact represents all syntactic host/scheme/application-host and
resolved-address checks performed by `NetworkGuard`; the conformance fixture
exercises representative concrete destinations. The initial pair has already
been authorized by the controller. Every redirected pair must either equal
that initial pair or carry its own grant.

The old implementation compared only origins. `old_same_origin_303` keeps the
resulting counterexample explicit: a same-origin 303 rewrites POST to GET, and
the old check admitted the ungranted GET. The fixed rule compares the complete
(origin, method) pair, for which `accepted_hops_are_safe_and_authorized` proves
the requested safety property over redirect chains of arbitrary length.
-/

namespace SyrusModel
namespace PreviewBrokerSafety

structure Pair where
  origin : Nat
  method : Nat
  deriving DecidableEq, Repr

structure Hop where
  destination : Pair
  networkSafe : Bool
  redirectGrant : Bool
  deriving DecidableEq, Repr

def authorized (initial : Pair) (hop : Hop) : Bool :=
  hop.destination == initial || hop.redirectGrant

def hopAllowed (initial : Pair) (hop : Hop) : Bool :=
  hop.networkSafe && authorized initial hop

def fetchAllowed (initial : Pair) (hops : List Hop) : Bool :=
  hops.all (hopAllowed initial)

def oldHopAllowed (initial : Pair) (hop : Hop) : Bool :=
  hop.networkSafe && (hop.destination.origin == initial.origin || hop.redirectGrant)

theorem accepted_hops_are_safe_and_authorized (initial : Pair) (hops : List Hop)
    (h : fetchAllowed initial hops = true) (hop : Hop) (hmem : hop ∈ hops) :
    hop.networkSafe = true ∧ authorized initial hop = true := by
  have hall : ∀ candidate ∈ hops, hopAllowed initial candidate = true :=
    List.all_eq_true.mp h
  simpa [hopAllowed, Bool.and_eq_true] using hall hop hmem

/-- Named counterexample for the pre-fix origin-only redirect check: origin 1
is unchanged, method 1 (POST) becomes method 2 (GET), and GET has no grant. -/
theorem old_same_origin_303 :
    oldHopAllowed ⟨1, 1⟩ ⟨⟨1, 2⟩, true, false⟩ = true ∧
      hopAllowed ⟨1, 1⟩ ⟨⟨1, 2⟩, true, false⟩ = false := by
  decide

end PreviewBrokerSafety
end SyrusModel
