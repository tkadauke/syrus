import GithubSourceModel.Conformance

def main (args : List String) : IO UInt32 :=
  SyrusModel.Oracle.run GithubSourceModel.Conformance.models args
