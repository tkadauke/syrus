require "rails_helper"

RSpec.describe Steps::Base, "recovery declarations" do
  def handler(parent = described_class, &block)
    Class.new(parent).tap { |klass| klass.class_eval(&block) if block }
  end

  it "returns frozen declarations and an explicit sentinel" do
    declaration = handler do
      recovers :grader_failure, with: :repair_with, automatic: false, session: :fresh,
               target: :loop_start, guidance: :required, copy: { title: "Repair" }
    end.recovery_for(:grader_failure)

    expect(declaration).to be_a(Steps::Base::Declaration)
    expect(declaration).to have_attributes(
      code: "grader_failure", with: :repair_with, automatic: false, session: :fresh,
      target: :loop_start, guidance: :required, copy: { title: "Repair" }
    )
    expect(declaration).to be_frozen
    expect(declaration.copy).to be_frozen
    expect(handler.recovery_for(:not_a_problem)).to equal(Steps::Base::UNDECLARED)
  end

  it "inherits declarations and lets a subclass narrow one code" do
    parent = handler do
      recovers :grader_failure, with: :repair_with, automatic: false, session: :fresh,
               target: :loop_start, guidance: :required
    end
    child = handler(parent)
    narrowed = handler(parent) do
      recovers :grader_failure, with: :retry_step, automatic: true, session: :fresh,
               target: :self, guidance: :none
    end

    expect(child.recovery_for(:grader_failure)).to equal(parent.recovery_for(:grader_failure))
    expect(narrowed.recovery_for(:grader_failure).with).to eq(:retry_step)
    expect(parent.recovery_for(:grader_failure).with).to eq(:repair_with)
  end

  it "applies family scope rules and lets handlers narrow them" do
    family = Module.new do
      extend Steps::Base::RecoveryDeclarations
      recovery_family
      recovers_scope :step, retryable: false, with: :repair_with
      recovery_uses :git, :prepare
    end
    family_handler = handler do
      include family
    end
    narrowed = handler(family_handler) do
      recovers :grader_failure, with: :escalate, automatic: false, session: :fresh,
               target: :self, guidance: :required
    end

    expect(family_handler.recovery_for(:grader_failure)).to have_attributes(
      with: :repair_with, automatic: false, session: :fresh, target: :self, guidance: :none
    )
    expect(family_handler.recovery_uses).to eq(%i[git prepare])
    expect(narrowed.recovery_for(:grader_failure).with).to eq(:escalate)
  end

  it "allows group rules only on the base class and recovery families" do
    expect do
      handler.recovers_scope :run, retryable: true, with: :retry_step
    end.to raise_error(ArgumentError, /only valid on Steps::Base and recovery family modules/)
  end

  it "explicitly covers every universal and agentic problem" do
    expected = Problem::Kind.entries.select { |problem| %i[any_run agentic].include?(problem.origin) }

    expect(expected).not_to be_empty
    expect(expected.map { |problem| described_class.recovery_for(problem.code) })
      .to all(be_a(Steps::Base::Declaration))
  end

  it "validates the closed declaration vocabularies" do
    expect do
      handler.recovers :grader_failure, with: :invented, automatic: false, session: :fresh,
                       target: :self, guidance: :none
    end.to raise_error(ArgumentError, /unknown recovery action/)
    expect do
      handler.recovers :grader_failure, with: :repair_with, automatic: nil, session: :fresh,
                       target: :self, guidance: :none
    end.to raise_error(ArgumentError, /automatic must be true or false/)
    expect do
      handler.recovers :grader_failure, with: :repair_with, automatic: false, session: :fresh,
                       target: :self, guidance: :none, copy: -> { "not data" }
    end.to raise_error(ArgumentError, /copy must contain only pure data/)
    expect { handler.recovery_uses :network }.to raise_error(ArgumentError, /unknown recovery capability/)
  end

  it "exports the DSL through the plugin-facing step base" do
    plugin_handler = Class.new(Syrus::Host::StepBase) do
      recovers :grader_failure, with: :repair_with, automatic: false, session: :fresh,
               target: :iteration, guidance: :optional
    end

    expect(plugin_handler.recovery_for(:grader_failure).target).to eq(:iteration)
    expect(Syrus::Host::StepBase::UNDECLARED).to equal(Steps::Base::UNDECLARED)
  end

  it "keeps automatic iteration reruns eligible for in-place execution" do
    declaration = Steps::Grader.recovery_for(:worker_died)

    expect(declaration).to have_attributes(with: :rerun_iteration, automatic: true)
    expect(declaration).to be_in_place
  end
end
