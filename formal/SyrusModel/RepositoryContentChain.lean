/-!
# The repository-content provider chain treats only `NotFound` as final

This models `RepositoryContent::Reader#through_chain`. Providers are asked in
order. A value or `NotFound` stops the chain; `Unavailable`, `Unsupported`,
`UnknownRevision`, `Truncated`, and unexpected errors fall through. If every
provider falls through, Ruby raises the first `Truncated` (preserving its
partial answer), otherwise the last error; an empty chain raises `NoProvider`.

Proved over provider lists of every length and every answer: a fall-through
prefix cannot hide a later value or turn it into `NotFound`, all-fall-through
chains raise the specified error, and the first truncated partial is retained.
`beforeUnavailableFinal` exhibits the tempting faulty rule that made the first
unavailable provider final; `after_unavailable_falls_through` proves the fixed
rule for every fall-through prefix and suffix.
-/

namespace SyrusModel
namespace RepositoryContentChain

inductive Failure where
  | notFound
  | unavailable
  | unsupported
  | unknownRevision
  | truncated (fragment : Nat)
  | noProvider
  deriving DecidableEq, Repr

inductive Answer where
  | value (value : Nat)
  | notFound
  | unavailable
  | unsupported
  | unknownRevision
  | truncated (fragment : Nat)
  | unexpected
  deriving DecidableEq, Repr

inductive Result where
  | value (value : Nat)
  | raised (failure : Failure)
  deriving DecidableEq, Repr

def fallThrough : Answer → Bool
  | .value _ | .notFound => false
  | _ => true

def asFailure : Answer → Option Failure
  | .unavailable | .unexpected => some .unavailable
  | .unsupported => some .unsupported
  | .unknownRevision => some .unknownRevision
  | .truncated fragment => some (.truncated fragment)
  | _ => none

private def finish (truncated : Option Nat) (last : Option Failure) : Result :=
  match truncated, last with
  | some fragment, _ => .raised (.truncated fragment)
  | none, some failure => .raised failure
  | none, none => .raised .noProvider

private def go : List Answer → Option Nat → Option Failure → Result
  | [], truncated, last => finish truncated last
  | .value value :: _, _, _ => .value value
  | .notFound :: _, _, _ => .raised .notFound
  | answer :: rest, truncated, _ =>
      let firstPartial := match truncated, answer with
        | none, .truncated fragment => some fragment
        | prior, _ => prior
      go rest firstPartial (asFailure answer)

/-- `RepositoryContent::Reader#through_chain`. -/
def chain (answers : List Answer) : Result := go answers none none

/-- A faulty implementation that treats the first outage as final. -/
def beforeUnavailableFinal : List Answer → Result
  | [] => .raised .noProvider
  | .value value :: _ => .value value
  | .notFound :: _ => .raised .notFound
  | .unavailable :: _ => .raised .unavailable
  | .unexpected :: _ => .raised .unavailable
  | _ :: rest => beforeUnavailableFinal rest

def allFallThrough (answers : List Answer) : Bool := answers.all fallThrough

/-- Every fall-through prefix preserves the first later value. -/
theorem first_value_wins (earlier suffix : List Answer) (value : Nat)
    (h : allFallThrough earlier = true) :
    chain (earlier ++ .value value :: suffix) = .value value := by
  have go_value : ∀ (xs : List Answer) (fragment : Option Nat) (last : Option Failure),
      allFallThrough xs = true →
      go (xs ++ .value value :: suffix) fragment last = .value value := by
    intro xs
    induction xs with
    | nil => simp [go]
    | cons answer rest ih =>
        intro fragment last hall
        simp only [allFallThrough, List.all_cons, Bool.and_eq_true] at hall
        rcases hall with ⟨ha, hr⟩
        change allFallThrough rest = true at hr
        cases answer <;> simp_all [fallThrough]
        · simp only [go, asFailure]; exact ih fragment (some .unavailable)
        · simp only [go, asFailure]; exact ih fragment (some .unsupported)
        · simp only [go, asFailure]; exact ih fragment (some .unknownRevision)
        · simp only [go, asFailure]; cases fragment <;> apply ih
        · simp only [go, asFailure]; exact ih fragment (some .unavailable)
  exact go_value earlier none none h

/-- Every fall-through prefix preserves the first later `NotFound`. -/
theorem first_not_found_wins (earlier suffix : List Answer)
    (h : allFallThrough earlier = true) :
    chain (earlier ++ .notFound :: suffix) = .raised .notFound := by
  have go_not_found : ∀ (xs : List Answer) (fragment : Option Nat) (last : Option Failure),
      allFallThrough xs = true →
      go (xs ++ .notFound :: suffix) fragment last = .raised .notFound := by
    intro xs
    induction xs with
    | nil => simp [go]
    | cons answer rest ih =>
        intro fragment last hall
        simp only [allFallThrough, List.all_cons, Bool.and_eq_true] at hall
        rcases hall with ⟨ha, hr⟩
        change allFallThrough rest = true at hr
        cases answer <;> simp_all [fallThrough]
        · simp only [go, asFailure]; exact ih fragment (some .unavailable)
        · simp only [go, asFailure]; exact ih fragment (some .unsupported)
        · simp only [go, asFailure]; exact ih fragment (some .unknownRevision)
        · simp only [go, asFailure]; cases fragment <;> apply ih
        · simp only [go, asFailure]; exact ih fragment (some .unavailable)
  exact go_not_found earlier none none h

/-- In particular, outages can never manufacture `NotFound` before a later
provider's value. -/
theorem after_unavailable_falls_through (earlier suffix : List Answer) (value : Nat)
    (h : allFallThrough earlier = true) :
    chain (earlier ++ .unavailable :: .value value :: suffix) = .value value := by
  rw [List.append_cons]
  exact first_value_wins (earlier ++ [.unavailable]) suffix value (by
    simpa [allFallThrough, fallThrough] using h)

/-- The old rule loses an answer behind an unavailable replica. -/
theorem before_unavailable_hides_value :
    beforeUnavailableFinal [.unavailable, .value 7] = .raised .unavailable := by
  decide

/-- With no decisive answer and no truncated partial, Ruby raises the last error. -/
theorem all_fall_through_raises_last (earlier : List Answer) (last : Answer)
    (hp : allFallThrough earlier = true)
    (hn : (earlier ++ [last]).all (fun a => match a with | .truncated _ => false | _ => true) = true)
    (hl : fallThrough last = true) :
    chain (earlier ++ [last]) = .raised ((asFailure last).getD .unavailable) := by
  have go_last : ∀ (xs : List Answer) (prior : Option Failure),
      allFallThrough xs = true →
      xs.all (fun a => match a with | .truncated _ => false | _ => true) = true →
      go (xs ++ [last]) none prior = .raised ((asFailure last).getD .unavailable) := by
    intro xs
    induction xs with
    | nil =>
        intro prior _ _
        cases last <;> simp_all [go, finish, fallThrough, asFailure]
    | cons answer rest ih =>
        intro prior hall htr
        simp only [allFallThrough, List.all_cons, Bool.and_eq_true] at hall
        simp only [List.all_cons, Bool.and_eq_true] at htr
        rcases hall with ⟨ha, hr⟩
        rcases htr with ⟨hat, hrt⟩
        change allFallThrough rest = true at hr
        cases answer <;> simp_all [fallThrough]
        · exact ih (some .unavailable)
        · exact ih (some .unsupported)
        · exact ih (some .unknownRevision)
        · exact ih (some .unavailable)
  apply go_last earlier none hp
  rw [List.all_append, Bool.and_eq_true] at hn
  exact hn.1

/-- A first `Truncated` partial outranks every later fall-through error and is
carried unchanged. -/
theorem first_partial_is_carried (earlier suffix : List Answer) (fragment : Nat)
    (hp : allFallThrough earlier = true)
    (hnt : earlier.all (fun a => match a with | .truncated _ => false | _ => true) = true)
    (hs : allFallThrough suffix = true) :
    chain (earlier ++ .truncated fragment :: suffix) = .raised (.truncated fragment) := by
  have go_fragment : ∀ (xs : List Answer) (last : Option Failure),
      allFallThrough xs = true →
      go xs (some fragment) last = .raised (.truncated fragment) := by
    intro xs
    induction xs with
    | nil => simp [go, finish]
    | cons answer rest ih =>
        intro last hall
        simp only [allFallThrough, List.all_cons, Bool.and_eq_true] at hall
        rcases hall with ⟨ha, hr⟩
        change allFallThrough rest = true at hr
        cases answer <;> simp_all [fallThrough]
        · exact ih (some .unavailable)
        · exact ih (some .unsupported)
        · exact ih (some .unknownRevision)
        · exact ih _
        · exact ih (some .unavailable)
  have reach_fragment : ∀ (xs : List Answer) (last : Option Failure),
      allFallThrough xs = true →
      xs.all (fun a => match a with | .truncated _ => false | _ => true) = true →
      go (xs ++ .truncated fragment :: suffix) none last = .raised (.truncated fragment) := by
    intro xs
    induction xs with
    | nil =>
        intro last _ _
        simp only [List.nil_append, go, asFailure]
        exact go_fragment suffix (.some (.truncated fragment)) hs
    | cons answer rest ih =>
        intro last hall htr
        simp only [allFallThrough, List.all_cons, Bool.and_eq_true] at hall
        simp only [List.all_cons, Bool.and_eq_true] at htr
        rcases hall with ⟨ha, hr⟩
        rcases htr with ⟨hat, hrt⟩
        change allFallThrough rest = true at hr
        cases answer <;> simp_all [fallThrough]
        · exact ih (some .unavailable)
        · exact ih (some .unsupported)
        · exact ih (some .unknownRevision)
        · exact ih (some .unavailable)
  exact reach_fragment earlier none hp hnt

end RepositoryContentChain
end SyrusModel
