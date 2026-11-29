# frozen_string_literal: true

module Deploy
  # Whether a workload has finished rolling, read from its own status fields.
  #
  # This replaces repeatedly re-invoking `kubectl rollout status --timeout=90s`
  # and grepping its English for "exceeded its progress deadline". Three
  # reasons. A structured read cannot be broken by kubectl rewording itself. It
  # answers *how far along* the rollout is, not just "not yet", so a slow
  # deploy and a stuck one stop looking identical. And `rollout status` holds a
  # watch open for its whole timeout, so the old loop's poll interval and its
  # diagnose interval were the same number, which is why asking for more
  # frequent progress reports meant tearing down and re-establishing a watch
  # more often.
  #
  # `generation` versus `observedGeneration` is the first gate for all three
  # kinds: until the controller has observed the spec we just changed, every
  # replica count still describes the previous rollout, and a status read
  # before then is how a rollout "completes" instantly without having started.
  class WorkloadStatus
    PROGRESS_DEADLINE_EXCEEDED = "ProgressDeadlineExceeded"

    class Workload
      def self.for(kind, spec:, status:)
        {
          "daemonset" => DaemonSet,
          "statefulset" => StatefulSet
        }.fetch(kind, Deployment).new(spec:, status:)
      end

      def initialize(spec:, status:)
        @spec = spec
        @status = status
      end

      def desired = Integer(spec["replicas"] || 0)
      def updated = Integer(status["updatedReplicas"] || 0)
      def available = Integer(status["availableReplicas"] || 0)
      def total = Integer(status["replicas"] || 0)
      def revisions_settled? = true

      private

      attr_reader :spec, :status
    end

    class Deployment < Workload
    end

    class DaemonSet < Workload
      def desired = Integer(status["desiredNumberScheduled"] || 0)
      def updated = Integer(status["updatedNumberScheduled"] || 0)
      def available = Integer(status["numberAvailable"] || 0)
      def total = Integer(status["currentNumberScheduled"] || 0)
    end

    class StatefulSet < Workload
      def available = Integer(status["readyReplicas"] || 0)

      def revisions_settled?
        status["currentRevision"].to_s == status["updateRevision"].to_s
      end
    end

    attr_reader :target, :document

    def initialize(target:, document:)
      @target = target
      @document = document || {}
    end

    def kind
      document.fetch("kind", target.to_s.split("/").first.to_s).to_s.downcase
    end

    def converged?
      return observed? && vacant_daemonset? if kind == "daemonset" && desired.zero?

      observed? && desired.positive? && updated == desired &&
        available == desired && !surplus? && revisions_settled?
    end

    # A DaemonSet whose every eligible node is cordoned or down schedules
    # nothing, so no pod can run the previous revision either. Waiting for it
    # would only run out the rollout timeout and fail a deploy that replaced
    # everything it could -- the usual state during host maintenance. A
    # Deployment scaled to zero stays unconverged: that is a configuration
    # mistake, not a node outage.
    def vacant_daemonset?
      updated.zero? && available.zero? && !surplus?
    end

    # A Deployment whose ReplicaSet never made progress inside its own
    # progressDeadlineSeconds. Kubernetes has already given up; waiting out our
    # timeout on top of its timeout only delays the diagnosis.
    def failed?
      conditions.any? do |condition|
        condition["type"] == "Progressing" &&
          condition["status"] == "False" &&
          condition["reason"] == PROGRESS_DEADLINE_EXCEEDED
      end
    end

    def failure_message
      conditions
        .find { |condition| condition["reason"] == PROGRESS_DEADLINE_EXCEEDED }
        &.fetch("message", nil)
    end

    def observed?
      Integer(status["observedGeneration"] || 0) >= Integer(metadata["generation"] || 0)
    end

    def summary
      return "#{target}: controller has not observed the new spec yet" unless observed?

      "#{target}: #{updated}/#{desired} updated, #{available} available#{surplus_note}"
    end

    def desired
      workload.desired
    end

    def updated
      workload.updated
    end

    def available
      workload.available
    end

    # Pods from the previous revision that are still up. `rollout status` waits
    # for these too, and so must this: a deploy is not done while the old image
    # is still serving.
    def total
      workload.total
    end

    def surplus?
      total > desired
    end

    # A StatefulSet reports its revisions rather than counting old pods, so
    # partition progress needs its own read.
    def revisions_settled?
      workload.revisions_settled?
    end

    private

    def surplus_note
      surplus? ? ", #{total - desired} from the previous revision still up" : ""
    end

    def metadata
      document["metadata"] || {}
    end

    def spec
      document["spec"] || {}
    end

    def status
      document["status"] || {}
    end

    def conditions
      Array(status["conditions"])
    end

    def workload
      @workload ||= Workload.for(kind, spec:, status:)
    end
  end
end
