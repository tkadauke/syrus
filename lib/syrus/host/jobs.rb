require "forwardable"

module Syrus
  module Host
    # Job queries for plugins that list, rank, or count Jobs. Every method
    # returns a relation or a plain value; Job persistence, transitions, and
    # callbacks are not promised.
    module Jobs
      extend SingleForwardable

      def_delegators "::Job", :all, :none, :where, :find, :find_by, :create!, :transaction,
        :visible_to, :open_threads, :priority_rank

      # Callers scope records to the viewer and supply latest workflows keyed by Job ID.
      def self.work_statuses_by_id(records, workflows:)
        ::App::WorkStatus.jobs_by_id(records, workflows:)
      end

      def self.user_facing_kinds = ::Job::Kind.user_facing_values

      # The Jobs awaiting +user+'s approval, by the definition the approve
      # action uses, narrowed to +scope+.
      def self.awaiting_approval_by(user, scope: ::Job.all) = ::Jobs::Approvable.awaiting_approval_by(user, scope)

      def self.terminal_states = ::Job::TERMINAL_STATES
      def self.closure_reasons = ::Job::ClosureReason.values
      def self.successful_closure_reasons = ::Job::ClosureReason.successful_values
    end
  end
end
