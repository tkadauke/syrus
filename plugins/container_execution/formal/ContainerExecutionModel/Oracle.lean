import ContainerExecutionModel.Conformance

def main (args : List String) : IO UInt32 :=
  SyrusModel.Oracle.run ContainerExecutionModel.Conformance.models args
