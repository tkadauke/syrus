import MysqlDbBrowserModel.ReadOnly
import SyrusModel.Oracle.Protocol

/-!
# The mysql_db_browser decisions as oracle models (formal/ORACLE.md)

Served by `mysql_db_browser_oracle` (`MysqlDbBrowserModel.Oracle`). Each
model's answer is the model's own definition; `formal/regenerate-fixtures`
writes `plugins/mysql_db_browser/formal/fixtures/<name>.json`, which the specs
under `plugins/mysql_db_browser/spec/formal/` compare with the Ruby.
-/

namespace MysqlDbBrowserModel
namespace Conformance

open Lean SyrusModel.Oracle

/-! ## `read_only`: `MysqlDbBrowser::QueryExecutor#execute` -/

def kindTable : List (ReadOnly.Kind × String) :=
  [(.read, "read"), (.write, "write"), (.disguisedWrite, "disguised_write")]

def outTable : List (ReadOnly.Out × String) :=
  [(.rejected, "rejected"), (.readTxn, "read_txn"), (.written, "written"), (.readTxnError, "read_txn_error")]

structure ReadOnlyInput where
  /-- What the statement really does: `read`, `write`, or `disguised_write`
  (a write the classifier takes for a read). -/
  kind : String
  coworker : Bool
  write_enabled : Bool
  /-- The statement carries `INTO OUTFILE`/`DUMPFILE`. -/
  file_write : Bool
  deriving ToJson, FromJson

structure ReadOnlyOutput where
  /-- `rejected`, `read_txn`, `written` or `read_txn_error`. -/
  outcome : String
  changes_data : Bool
  deriving ToJson, FromJson

def outName (o : ReadOnly.Out) : String :=
  ((outTable.find? (·.1 == o)).map (·.2)).getD ""

def readOnlyAnswer (i : ReadOnlyInput) : Except String ReadOnlyOutput := do
  let kind ← enumFromJson "kind" kindTable (toJson i.kind)
  let o := ReadOnly.execute ⟨kind, i.coworker, i.write_enabled, i.file_write⟩
  pure { outcome := outName o, changes_data := ReadOnly.changesData o }

def readOnlyInput (c : ReadOnly.Call) : ReadOnlyInput :=
  ⟨((kindTable.find? (·.1 == c.kind)).map (·.2)).getD "", c.coworker, c.writeEnabled, c.fileWrite⟩

/-- As `ReadOnly.execute` over every call the theorems quantify over. -/
def readOnly : Model :=
  Model.ofPartial "read_only" .fixture readOnlyAnswer (ReadOnly.calls.map readOnlyInput)

/-- The mysql_db_browser models, in fixture order. -/
def models : List Model := [readOnly]

#guard models.all fun m => (m.fixtureCases m.fixtureInputs).toOption.isSome
#guard models.map (·.fixtureInputs.length) == [24]
-- The answers are `writes_only_when_allowed` and `no_filesystem_write`: only a
-- real write by a non-coworker on a write-enabled connection changes data, and
-- every file write is rejected.
#guard (ReadOnly.calls.map readOnlyInput).all fun i =>
  match readOnlyAnswer i with
  | .ok o => o.changes_data == (i.kind == "write" && !i.coworker && i.write_enabled && !i.file_write) &&
      (!i.file_write || o.outcome == "rejected")
  | .error _ => false

end Conformance
end MysqlDbBrowserModel
