import SyrusModel.RuntimeSessionUniqueness

/-!
# A coworker chat has at most one live runtime session per runtime key

`Coworkers::RunContextContributor.context_attributes` restores the destination
chat for a coworker Run.  Core runtime ownership then uses the coworker Job as
the ownership row and applies `RuntimeStartTool`'s locked find-or-create.  A
direct coworker-chat call uses the chat row itself.  Thus both paths instantiate
`SyrusModel.RuntimeSessionUniqueness` for a fixed
(chat/Job ownership scope, repository, provider, workspace) key.

This file proves, for any number of concurrent coworker starters and every
finite interleaving of lookup, create, and the session becoming non-live, that
at most one session for the key is live.  It also retains the two-starter
counterexample from the host model: without the ownership row lock, both can
look up an empty set and create.

Visual-review sessions do not instantiate this property: they are created for
a Run and carry no chat session.
-/

namespace CoworkersModel
namespace RuntimeSessionUniqueness

open SyrusModel.RuntimeSessionUniqueness

theorem after_coworker_starts (existingLive : Nat) (schedule : List Action)
    (h : existingLive ≤ 1) :
    (run lockedStep (initial existingLive) schedule).live ≤ 1 :=
  after_one_live existingLive schedule h

theorem before_coworker_starts_without_lock :
    (run unlockedStep twoStarters
      [.lookup 0, .lookup 1, .create 0, .create 1]).live = 2 :=
  before_two_starters_create

end RuntimeSessionUniqueness
end CoworkersModel
