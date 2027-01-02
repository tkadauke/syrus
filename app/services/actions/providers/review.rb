module Actions
  module Providers
    class Review
      KEY = "review"
      SUBJECTS = [ Actions::Review::PullRequest, Actions::Review::Execution, Actions::Review::Feedback ].freeze

      def self.resolve(user, key, target, jobs: Job.visible_to(user))
        owner = SUBJECTS.find { |subject| subject::KEYS.include?(key) }
        return unless owner && target && target[:type] == owner::TYPE && target[:id].to_s.match?(/\A[1-9]\d*\z/)

        record = owner.scope(jobs).find_by(id: target[:id])
        subject = owner.new(user, record) if record
        subject if subject && subject.revision == target[:revision]
      end

      def self.discover(context)
        new(context).discover
      end

      def self.lookup(key, query, context)
        new(context).lookup(key, query)
      end

      def initialize(context)
        @context = context
        @jobs = Job.visible_to(context.user)
        if context.current&.dig(:type) == "job"
          @jobs = @jobs.where(id: context.current[:id])
        end
      end

      def discover
        rows = {}
        SUBJECTS.each do |owner|
          break if @context.cancelled?

          target = [ @context.focus, @context.current ].compact.find { |item| item[:type] == owner::TYPE }
          if target
            subject = self.class.resolve(@context.user, owner::KEYS.first, target, jobs: @jobs)
            rows.merge!(subject.commands) if subject
          else
            discover_choices(owner, rows)
          end
        end
        rows
      end

      def lookup(key, query)
        owner = SUBJECTS.find { |subject| subject::KEYS.include?(key) }
        return [] unless owner

        scope = picker_scope(owner, key)
        if query.present?
          match = /\A(?:#{owner::TYPE}[- ]?|#)?(\d+)\z/i.match(query.strip)
          return [] unless match
          scope = scope.where(id: match[1])
        end
        choices = []
        owner.each_choice(scope, @context) do |subject|
          choices << subject.choice if subject.commands([ key ])[key] == true
          break if choices.size == @context.limit
        end
        choices
      end

      private

      def picker_scope(owner, key)
        jobs = @jobs
        unless @context.user.admin? || owner::READ_ONLY.include?(key)
          jobs = jobs.effectively_owned_by(@context.user)
        end
        owner.picker_scope(jobs, key)
      end

      def discover_choices(owner, rows)
        owner::KEYS.each do |key|
          break if @context.cancelled?
          scope = picker_scope(owner, key)
          owner.each_choice(scope, @context) do |subject|
            next unless subject.commands([ key ])[key] == true

            rows[key] = true
            break
          end
        end
      end
    end
  end
end
