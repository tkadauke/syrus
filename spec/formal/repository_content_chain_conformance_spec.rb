require "rails_helper"

# Conformance (formal/ORACLE.md): the fixture exhausts every provider chain of
# length zero through three over every answer kind. This invokes the real
# public Reader#tree_sha with fake providers; distinct values and
# Truncated partials make first-answer and first-partial ordering observable.
RSpec.describe "RepositoryContentChain model conformance" do
  cases = FormalConformance.cases("repository_content_chain")

  class ChainAnswerProvider
    class << self
      def display_name = "Fake chain provider"
    end

    def initialize(answer) = @answer = answer

    def tree_sha(_revision)
      case @answer
      when "value_0", "value_1" then @answer
      when "not_found" then raise RepositoryContent::NotFound
      when "unavailable" then raise RepositoryContent::Unavailable
      when "unsupported" then raise RepositoryContent::Unsupported
      when "unknown_revision" then raise RepositoryContent::UnknownRevision
      when "truncated_0", "truncated_1"
        raise RepositoryContent::Truncated.new("truncated", partial: @answer.delete_prefix("truncated_").to_i)
      when "unexpected" then raise RuntimeError, "unexpected provider failure"
      else raise "unknown fixture answer #{@answer.inspect}"
      end
    end
  end

  def observed_result(answer_names)
    repository = Repository.new(owner: "owner", name: "repository")
    reader = RepositoryContent::Reader.new(repository:, user: nil)
    providers = answer_names.map { |answer| ChainAnswerProvider.new(answer) }
    allow(reader).to receive(:providers).and_return(providers)
    reader.tree_sha(reader.revision(SecureRandom.hex(20)))
  rescue RepositoryContent::NoProvider
    "no_provider"
  rescue RepositoryContent::NotFound
    "not_found"
  rescue RepositoryContent::Truncated => e
    "truncated_#{e.partial}"
  rescue RepositoryContent::UnknownRevision
    "unknown_revision"
  rescue RepositoryContent::Unsupported
    "unsupported"
  rescue RepositoryContent::Unavailable
    "unavailable"
  end

  it "covers every chain through three providers" do
    answers = %w[value_0 value_1 not_found unavailable unsupported unknown_revision truncated_0 truncated_1 unexpected]
    expect_input_coverage(cases, answers: sequences_of(answers, 0..3))
  end

  it "returns the modeled answer for every provider chain" do
    cases.each do |example|
      answers = example.fetch("answers")
      actual = observed_result(answers)
      expect(actual).to eq(example.fetch("result")), -> { "Provider chain #{answers.inspect} returned #{actual.inspect}, expected #{example.fetch("result").inspect}" }
    end
  end
end
