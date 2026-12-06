import S3BackupDestinationModel.Conformance

/-!
# `s3_backup_destination_oracle`: the s3_backup_destination package's oracle executable

The shared oracle command line (`SyrusModel.Oracle.run`, formal/ORACLE.md)
over this plugin's models. Core never names it: Ruby and
`formal/regenerate-fixtures` find it as `<plugin directory>_oracle`.

This module defines `main`, so no library root imports it.
-/

def main (args : List String) : IO UInt32 :=
  SyrusModel.Oracle.run S3BackupDestinationModel.Conformance.models args
