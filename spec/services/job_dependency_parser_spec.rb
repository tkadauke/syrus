require "rails_helper"

RSpec.describe JobDependencyParser do
  let_it_be(:repository) { Factories.repository(owner: "acme", name: "widgets") }

  def refs(text)
    described_class.parse(text: text, default_repository: repository).map do |ref|
      [ ref.owner, ref.repo, ref.number ]
    end
  end

  it "parses a single issue reference" do
    expect(refs("Depends-on: #42")).to eq([ [ "acme", "widgets", 42 ] ])
  end

  it "parses a bare same-repository issue number" do
    expect(refs("Depends-on: 42")).to eq([ [ "acme", "widgets", 42 ] ])
  end

  it "parses comma-separated references" do
    expect(refs("Depends-on: #43, 44")).to eq([
      [ "acme", "widgets", 43 ],
      [ "acme", "widgets", 44 ]
    ])
  end

  it "unions multiple dependency lines and synonyms" do
    expect(refs("Depends on: #1\nBlocked-by: #2\nblocked by: #3")).to eq([
      [ "acme", "widgets", 1 ],
      [ "acme", "widgets", 2 ],
      [ "acme", "widgets", 3 ]
    ])
  end

  it "parses owner/repo-prefixed references" do
    expect(refs("Depends-on: tkadauke/raytracer#102")).to eq([
      [ "tkadauke", "raytracer", 102 ]
    ])
  end

  it "does not parse digits embedded in words, versions, or repository paths as bare references" do
    expect(refs("Depends-on: release-42 acme/widgets v1.2")).to eq([])
  end

  it "ignores malformed lines gracefully" do
    expect(refs("Depends-on: tomorrow\nBlocks: #9\nDepends-on: acme/widgets")).to eq([])
  end

  it "bounds a pathological unbroken Depends-on line instead of scanning it unbounded" do
    text = "Depends-on: #{'a' * 200_000}"

    expect(refs(text)).to eq([])
  end

  it "caps the number of parsed references so a huge list can't trigger unbounded dependency lookups" do
    text = "Depends-on: #{(1..500).map(&:to_s).join(' ')}"

    result = refs(text)

    expect(result.size).to eq(described_class::MAX_REFERENCES)
    expect(result.first).to eq([ "acme", "widgets", 1 ])
  end
end
