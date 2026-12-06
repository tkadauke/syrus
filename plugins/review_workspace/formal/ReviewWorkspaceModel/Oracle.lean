import ReviewWorkspaceModel.Conformance

/-!
# `review_workspace_oracle`: the review_workspace package's oracle executable

The shared oracle command line (`SyrusModel.Oracle.run`, formal/ORACLE.md)
over this plugin's models. Core never names it: Ruby and
`formal/regenerate-fixtures` find it as `<plugin directory>_oracle`.

This module defines `main`, so no library root imports it.
-/

def main (args : List String) : IO UInt32 :=
  SyrusModel.Oracle.run ReviewWorkspaceModel.Conformance.models args
