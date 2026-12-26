import IosModel.Conformance

def main (args : List String) : IO UInt32 :=
  SyrusModel.Oracle.run IosModel.Conformance.models args
