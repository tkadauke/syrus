require "rails_helper"

# Decided over the simulator's git world (the same SimulatedGit the
# simulator's pr_open uses); spec/services/steps/pr_open_validated_head_spec.rb
# covers the same decisions over real repositories.
RSpec.describe ValidatedPublication do
  let(:world) { WorkEngine::Simulation::GitWorld.new(seed: "validated-publication") }
  let(:checkout) { world.checkout("child", branch: "syrus/child") }
  let(:git) { WorkEngine::Simulation::GitWorld::SimulatedGit.new(world, checkout) }

  # base -- main_1
  #     \
  #      parent_old -- validated          (the child's validated head)
  before do
    world.commit!(label: "base")
    world.commit!(label: "main_1", parents: [ "base" ], paths: [ "lib/main.rb" ])
    world.commit!(label: "parent_old", parents: [ "base" ], paths: [ "lib/parent.rb", "db/duplicate.rb" ])
    world.set_branch!("main", "main_1")
    world.set_branch!("syrus/parent", "parent_old")
  end

  def classify(validated, own_base: world.sha_for("parent_old"))
    described_class.classify(git: git, path: "simulated", validated_head: world.resolve!(validated), base_ref: "syrus/parent", own_base: own_base)
  end

  def parent_restacked!(absorbing: nil)
    world.rewrite_branch!("syrus/parent", onto: "main")
    world.advance_branch!("syrus/parent", paths: [ "db/duplicate.rb" ], patch: absorbing) if absorbing
    world.resolve!("syrus/parent")
  end

  it "has nothing to decide while the publication has changes against the base" do
    world.commit!(label: "validated", parents: [ "parent_old" ], paths: [ "lib/feature.rb" ])
    checkout.head = world.sha_for("validated")

    expect(classify("validated").status).to eq(:publishes)
  end

  it "is a genuine no-change outcome when HEAD carries a validated head the base already contains" do
    world.commit!(label: "validated", parents: [ "parent_old" ], paths: [ "lib/feature.rb" ])
    world.set_branch!("syrus/parent", "validated")
    checkout.head = world.advance_branch!("syrus/parent", paths: [ "lib/later.rb" ])

    expect(classify("validated").status).to eq(:carried)
  end

  it "recognises validated changes the restacked parent already made" do
    world.commit!(label: "validated", parents: [ "parent_old" ], paths: [ "db/duplicate.rb" ], patch: "drop-duplicate")
    checkout.head = parent_restacked!(absorbing: "drop-duplicate")

    verdict = classify("validated")

    expect(verdict.status).to eq(:already_in_base)
    expect(verdict.paths).to eq([ "db/duplicate.rb" ])
    expect(verdict.own_base).to eq(world.sha_for("parent_old"))
  end

  it "reports validated changes neither the publication nor the parent holds as lost" do
    world.commit!(label: "validated", parents: [ "parent_old" ], paths: [ "lib/feature.rb" ])
    checkout.head = parent_restacked!

    expect(classify("validated").status).to eq(:lost)
  end

  it "falls back to the merge base when no own base is known" do
    world.commit!(label: "validated", parents: [ "parent_old" ], paths: [ "lib/feature.rb" ])
    checkout.head = parent_restacked!

    verdict = classify("validated", own_base: nil)

    expect(verdict.status).to eq(:lost)
    expect(verdict.own_base).to eq(world.sha_for("base"))
  end

  it "proves nothing about a validated head the checkout does not have" do
    checkout.head = world.resolve!("syrus/parent")

    expect(described_class.classify(git: git, path: "simulated", validated_head: "f" * 40, base_ref: "syrus/parent").status)
      .to eq(:unavailable)
  end
end
