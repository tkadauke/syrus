module FailureProblems
  # Marks a module as a source adapter: the one place a failure's text may be
  # read, because it is the code that ran the command and holds its output.
  #
  #   module FailureProblems::Git
  #     extend FailureProblems::SourceParser
  #   end
  #
  # Registration is the permission. spec/architecture/no_text_matched_outcomes_spec.rb
  # allows text matches inside the files of registered parsers and nowhere else
  # that decides an outcome, and requires every module under failure_problems/
  # to register, so a new handler cannot match text without being visible here.
  #
  # A parser that has to read text declares the Problem with provenance
  # `text_fallback`, so the fallback is visible downstream and can be replaced
  # by a typed signal later. Consumers of the Problem read the carrier, never
  # the message.
  module SourceParser
    REGISTRY = Concurrent::Map.new

    def self.extended(parser)
      REGISTRY[parser.name] = true
    end

    def self.registered
      REGISTRY.keys.sort.map(&:constantize)
    end

    # Repository-relative path of every registered parser's source file.
    def self.source_files(root: Rails.root)
      registered.filter_map do |parser|
        file = Object.const_source_location(parser.name)&.first
        Pathname(file).relative_path_from(root).to_s if file
      end.sort
    end
  end
end
