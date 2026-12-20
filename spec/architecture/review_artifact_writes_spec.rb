require "rails_helper"
require "prism"

RSpec.describe "review artifact writes" do
  HELPER_PATH = "app/services/review_evidence/artifact_update.rb"

  class DirectReviewArtifactWriteFinder < Prism::Visitor
    attr_reader :lines

    def initialize(artifact_keys)
      @artifact_keys = artifact_keys
      @review_artifact_variables = Set.new
      @lines = []
      super()
    end

    def visit_local_variable_write_node(node)
      if review_artifact_value?(node.value)
        @review_artifact_variables.add(node.name)
      else
        @review_artifact_variables.delete(node.name)
      end
      super
    end

    def visit_call_node(node)
      @lines << node.location.start_line if node.name == :set_artifact! && review_artifact_argument?(node)
      super
    end

    private

    def review_artifact_argument?(node)
      argument = node.arguments&.arguments&.first
      return false unless argument

      review_artifact_value?(argument) ||
        (argument.is_a?(Prism::LocalVariableReadNode) && @review_artifact_variables.include?(argument.name))
    end

    def review_artifact_value?(node)
      return @artifact_keys.include?(node.unescaped) if node.is_a?(Prism::StringNode)

      false
    end
  end

  def review_artifact_keys
    Step::Kind.review_gate_kinds.select { |kind| Step::Kind.fetch(kind).panel_capable }.map do |kind|
      Step::Kind.review_gate_for(kind).fetch(:artifact_key)
    end.to_set
  end

  def direct_writes(source)
    finder = DirectReviewArtifactWriteFinder.new(review_artifact_keys)
    Prism.parse(source).value.accept(finder)
    finder.lines
  end

  it "recognizes literal, multiline, and aliased direct writes" do
    source = <<~RUBY
      workflow.set_artifact!("adversarial_review_iterations", entries)
      workflow.set_artifact!(
        "security_review_iterations",
        entries
      )
      alias_key = "adversarial_review_iterations"
      workflow.set_artifact!(alias_key, entries)
      workflow.set_artifact!("coworker_review_iterations", entries)
      workflow.set_artifact!("unrelated", entries)
    RUBY

    expect(review_artifact_keys).to include("coworker_review_iterations")
    expect(direct_writes(source)).to eq([ 1, 2, 7, 8 ])
  end

  it "keeps every application panel-review artifact write behind the locked helper" do
    paths = Dir.glob(Rails.root.join("{app,lib,plugins/*/app,plugins/*/lib}/**/*.rb")).sort
    offenders = paths.reject { |path| Pathname(path).relative_path_from(Rails.root).to_s == HELPER_PATH }.flat_map do |path|
      relative = Pathname(path).relative_path_from(Rails.root).to_s
      direct_writes(File.read(path)).map { |line| "#{relative}:#{line}" }
    end

    expect(offenders).to be_empty, <<~MSG
      Panel-review artifact arrays must be updated through ReviewEvidence::ArtifactUpdate
      so their read/modify/write cycle holds the Workflow lock. Direct writes found:
        #{offenders.join("\n  ")}
    MSG
  end
end
