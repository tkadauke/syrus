/-!
# A read-only MySQL connection, or a coworker, never writes

`MysqlDbBrowser::QueryExecutor#execute` rejects `INTO OUTFILE`/`DUMPFILE`
outright, classifies the statement (`read_only_statement?`: SELECT, SHOW,
DESCRIBE, a read-only EXPLAIN or CTE, and never one carrying an executable
`/*! ... */` comment), and lets a statement classified as a write through
only for a non-coworker caller on a connection with write access enabled.
A statement classified as read-only runs inside `START TRANSACTION READ
ONLY`, so even a write the classifier missed cannot change data; the client
does not enable multiple statements per call.

Proved over every statement kind (a real read, a real write, and a write
that the classifier mistakes for a read), every caller (coworker or not),
every connection (write access or not) and file-write or not: data changes
only for a real write by a non-coworker on a write-enabled connection
(`writes_only_when_allowed`), and nothing is ever written to the server's
filesystem (`no_filesystem_write`).
-/

namespace MysqlDbBrowserModel
namespace ReadOnly

/-- What the statement really does, and how the classifier sees it. -/
inductive Kind where
  | read
  | write
  /-- A write the classifier takes for a read (the READ ONLY transaction is
  the second line). -/
  | disguisedWrite
  deriving DecidableEq, Repr

structure Call where
  kind : Kind
  coworker : Bool
  writeEnabled : Bool
  fileWrite : Bool
  deriving DecidableEq, Repr

def classifiedRead (k : Kind) : Bool := k != .write

inductive Out where | rejected | readTxn | written | readTxnError deriving DecidableEq, Repr

/-- `execute`. -/
def execute (c : Call) : Out :=
  if c.fileWrite then .rejected
  else if classifiedRead c.kind then
    -- START TRANSACTION READ ONLY: a real write inside it fails
    if c.kind == .disguisedWrite then .readTxnError else .readTxn
  else if c.coworker || !c.writeEnabled then .rejected
  else .written

def changesData (o : Out) : Bool := o == .written

def bools : List Bool := [true, false]
def calls : List Call :=
  [Kind.read, .write, .disguisedWrite].flatMap fun k => bools.flatMap fun cw => bools.flatMap fun we => bools.map fun f => ⟨k, cw, we, f⟩

theorem writes_only_when_allowed :
    calls.all (fun c => !changesData (execute c) ||
      (c.kind == .write && !c.coworker && c.writeEnabled && !c.fileWrite)) = true := by decide

theorem no_filesystem_write : calls.all (fun c => !c.fileWrite || execute c == .rejected) = true := by decide

end ReadOnly
end MysqlDbBrowserModel
