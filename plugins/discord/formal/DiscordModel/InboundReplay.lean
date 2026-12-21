/-!
# Discord: a replayed inbound message starts at most one turn

Discord may replay a `MESSAGE_CREATE` dispatch after Gateway RESUME or a
reconnect. `GatewayConnectionJob#process_dispatch` accepts an ordinary direct
message and `#route_message` passes its message and channel ids to the shared
`InboundMessageRouter`. The router's receipt protocol is the same one modelled
for Telegram: a unique receipt is claimed for the native message id, then the
receipt is locked and a message (and its turn) is created only when the receipt
does not already name one.

The finite domain is two deliveries of the same eligible Discord dispatch.
Each delivery performs dispatch, receipt claim, and locked create in that
order. `orders` is all 20 order-preserving interleavings of those six events;
`one_turn_per_message` checks every one. Filters, unstable deliveries, and
different native message ids are outside this model and are detailed in the
mirror manifest.
-/

namespace DiscordModel
namespace InboundReplay

structure S where
  receipts : Nat
  messages : Nat
  turns : Nat
  dispatched : Fin 2 -> Bool
  claimed : Fin 2 -> Option Bool

inductive Ev where
  | dispatch (delivery : Fin 2)
  | claim (delivery : Fin 2)
  | create (delivery : Fin 2)
  deriving DecidableEq, Repr

def update (f : Fin 2 -> α) (i : Fin 2) (value : α) : Fin 2 -> α :=
  fun j => if j = i then value else f j

/- `dispatch` is the accepted `MESSAGE_CREATE`; `claim` is the unique receipt
insert-or-find; `create` is the receipt-locked message creation. Only the
delivery that creates the message starts its turn. -/
def step (s : S) : Ev -> S
  | .dispatch d => { s with dispatched := update s.dispatched d true }
  | .claim d =>
      if !s.dispatched d then s
      else if s.receipts == 0 then
        { s with receipts := 1, claimed := update s.claimed d (some true) }
      else
        { s with claimed := update s.claimed d (some false) }
  | .create d =>
      match s.claimed d with
      | none => s
      | some _ =>
          if s.messages == 0 then
            { s with messages := 1, turns := s.turns + 1 }
          else s

def run (s : S) : List Ev -> S
  | [] => s
  | event :: rest => run (step s event) rest

def merge : List Ev -> List Ev -> List (List Ev)
  | [], ys => [ys]
  | xs, [] => [xs]
  | x :: xs, y :: ys =>
      (merge xs (y :: ys)).map (x :: ·) ++
        (merge (x :: xs) ys).map (y :: ·)

def delivery (d : Fin 2) : List Ev := [.dispatch d, .claim d, .create d]

def orders : List (List Ev) := merge (delivery 0) (delivery 1)

def initial : S :=
  { receipts := 0
    messages := 0
    turns := 0
    dispatched := fun _ => false
    claimed := fun _ => none }

theorem twenty_interleavings : orders.length = 20 := by native_decide

/- Across all 20 schedules in the stated two-replay domain, the native
message creates exactly one receipt and message and starts exactly one turn. -/
theorem one_turn_per_message :
    orders.all (fun events =>
      let result := run initial events
      result.receipts == 1 && result.messages == 1 && result.turns == 1) = true := by
  native_decide

end InboundReplay
end DiscordModel
