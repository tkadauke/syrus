module BuildCache
  module XcodeCompilerCas
    module Artifact
      ARTIFACT_KEY = "xcode_compilation_cache_metrics"

      module_function

      def read(workflow)
        Array(workflow.artifact(ARTIFACT_KEY))
      end

      def record!(workflow, run:, step_kind:, label:, source_path:, metrics:)
        entry = {
          "run_id" => run.id,
          "step_kind" => step_kind.to_s,
          "label" => label.to_s,
          "iteration" => run.iteration,
          "captured_at" => Time.current.iso8601,
          "source_path" => source_path.to_s,
          "metrics" => metrics
        }
        workflow.set_artifact!(ARTIFACT_KEY, read(workflow) + [ entry ])
        entry
      end
    end
  end
end
