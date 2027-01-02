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
            # Only advertised when a visible example exists. The picker rechecks
            # each record, including exact numeric searches outside this window.
            subjects(owner, "", @context.limit, discovery: true).each do |subject|
              break if @context.cancelled?
              subject.commands.each { |key, status| rows[key] = true if status == true }
            end
          end
        end
        rows
      end

      def lookup(key, query)
        owner = SUBJECTS.find { |subject| subject::KEYS.include?(key) }
        return [] unless owner

        rows = []
        subjects(owner, query.strip, @context.limit).each do |subject|
          break if @context.cancelled?
          rows << subject.choice if subject.commands[key] == true
        end
        rows
      end

      private

      def subjects(owner, query, limit, discovery: false)
        scope = owner.scope(@jobs)
        if discovery
          # Keep active and failed attempts discoverable even when many newer
          # successful Runs would fill the entire first page.
          samples = scope.except(:includes).reorder(nil).group(*owner::GROUPS).limit(limit).maximum(:id)
          scope = scope.where(id: samples.values)
        end
        if query.present?
          match = /\A(?:#{owner::TYPE}[- ]?|#)?(\d+)\z/i.match(query)
          return [] unless match
          scope = scope.where(id: match[1])
        end
        scope.reorder(id: :desc).limit(limit).map { |record| owner.new(@context.user, record) }
      end
    end
  end
end
