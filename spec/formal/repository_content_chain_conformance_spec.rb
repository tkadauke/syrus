require "rails_helper"

# Conformance (formal/ORACLE.md): the fixture exhausts every provider chain of
# length zero through three over every answer kind. This invokes the real
# private Reader#through_chain with fake providers; distinct values and
# Truncated partials make first-answer and first-partial ordering observable.
RSpec.describe "RepositoryContentChain model conformance" do
  cases = FormalConformance.cases("repository_content_chain")

  class ChainAnswerProvider
    class << self
      def display_name = "Fake chain provider"
    end

    def initialize(answer) = @answer = answer

    def call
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
    repository = instance_double(Repository, slug: "owner/repository")
    reader = RepositoryContent::Reader.new(repository:, user: nil)
    providers = answer_names.map { |answer| ChainAnswerProvider.new(answer) }
    allow(reader).to receive(:providers).and_return(providers)
    allow(reader).to receive(:record)

    reader.send(:through_chain, :tree, &:call)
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
    expect(cases.size).to eq(820)
    expect(cases.map { |example| example.fetch("answers").length }.tally)
      .to eq(0 => 1, 1 => 9, 2 => 81, 3 => 729)
  end

  cases.each do |example|
    answers, result = example.values_at("answers", "result")

    it "maps #{answers.inspect} to #{result}" do
      expect(observed_result(answers)).to eq(result)
    end
  end
end
