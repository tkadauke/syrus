require "rails_helper"

# Conformance for CanonicalUpdateRevision.lean. The fixture exhausts four
# canonical-writer labels, current revisions zero through two, and absent,
# matching, and stale base revisions. Revision numbers abstract the SHA-256
# fingerprints used by Ruby; applying a write advances the abstract revision.
RSpec.describe "Design doc canonical update revision model conformance" do
  cases = FormalConformance.cases("design_doc_canonical_update_revision")

  let(:owner) { Factories.user(email_address: "owner@example.com") }

  def design_doc(current)
    DesignDoc.create!(
      owner_user: owner,
      title: "Revision #{current}",
      markdown: "Body #{current}",
      visibility: "private"
    )
  end

  it "covers every writer, current revision, and optional base revision" do
    writers = %w[canonical_update suggestion_accept autosave admin_update]
    revisions = (0..2).to_a
    inputs = cases.map { |example| example.fetch_values("writer", "current", "base") }
    expect(inputs).to match_array(writers.product(revisions, [ nil, *revisions ]))
  end

  cases.each do |example|
    writer, current, base = example.values_at("writer", "current", "base")
    expected = example.slice("applied", "next_revision")

    it "#{expected.fetch('applied') ? 'applies' : 'rejects'} #{writer} at #{current} from #{base.inspect}" do
      doc = design_doc(current)
      base_revision = base == current ? doc.canonical_revision : ("stale-#{base}" if base)

      revision = doc.canonical_revision
      applied = begin
        DesignDocs::Update.call(
          design_doc: doc,
          user: owner,
          attributes: { title: "Updated by #{writer}", base_revision: base_revision }
        )
        true
      rescue DesignDocs::Update::RevisionConflict
        false
      end

      expect(doc.reload.canonical_revision != revision).to eq(applied)
      actual = {
        "applied" => applied,
        "next_revision" => applied ? current + 1 : current
      }
      expect(actual).to eq(expected)
    end
  end
end
