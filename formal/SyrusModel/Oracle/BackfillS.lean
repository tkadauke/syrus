import SyrusModel.EntityMerge
import SyrusModel.EventSequence
import SyrusModel.Oracle.Protocol

/-! # Frontend entity and event-sequence oracles

These fixtures let Vitest replay the TypeScript decisions against the Lean
models over the same bounded input spaces used by their proofs.
-/

namespace SyrusModel
namespace Oracle

open Lean

namespace EntityMergeOracle

structure WriteJson where
  rev : Nat
  a : Option Nat
  b : Option Nat
  deriving ToJson, FromJson

structure Input where writes : List WriteJson deriving ToJson, FromJson

structure Output where
  rev : Option Nat
  a : Option Nat
  b : Option Nat
  deriving ToJson, FromJson

def answer (input : Input) : Output :=
  match EntityMerge.run (input.writes.map fun w => ⟨w.rev, w.a, w.b⟩) with
  | none => ⟨none, none, none⟩
  | some entity => ⟨some entity.rev, entity.a, entity.b⟩

def cases : List Input := EntityMerge.triples.map fun writes =>
  ⟨writes.map fun w => ⟨w.rev, w.a, w.b⟩⟩

def model : Model := Model.ofFn "entity_merge" .fixture answer cases

end EntityMergeOracle

namespace EventSequenceOracle

structure Input where deliveries : List Nat deriving ToJson, FromJson
structure Output where applied : List Nat deriving ToJson, FromJson

def answer (input : Input) : Output :=
  ⟨(EventSequence.runWith EventSequence.receive input.deliveries).applied⟩

def cases : List Input :=
  (List.range 5).flatMap fun n =>
    let events := (List.range n).map (· + 1)
    (EventSequence.permutations events).flatMap fun order =>
      ⟨order⟩ :: (List.range order.length).map fun i =>
        ⟨order.take (i + 1) ++ [order.getD i 0] ++ order.drop (i + 1)⟩

def model : Model := Model.ofFn "event_sequence" .fixture answer cases

#guard cases.length == 153

end EventSequenceOracle

def backfillSModels : List Model := [EntityMergeOracle.model, EventSequenceOracle.model]

end Oracle
end SyrusModel
