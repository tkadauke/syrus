require "rails_helper"

RSpec.describe DesignDocs::AnchorMarkers do
  describe ".insert" do
    it "places range markers at the visible offsets, skipping existing markers" do
      raw = %(Alpha <!-- syrus:anchor id="p1" -->beta gamma delta)
      inserted = described_class.insert(markdown: raw, marker_id: "r1", start_offset: 6, end_offset: 10, anchor_kind: "range")

      expect(inserted.selected_markdown).to eq("beta")
      expect(inserted.markdown).to eq(
        %(Alpha <!-- syrus:range-start id="r1" --><!-- syrus:anchor id="p1" -->beta<!-- syrus:range-end id="r1" --> gamma delta)
      )
      expect(described_class.strip(inserted.markdown)).to eq(described_class.strip(raw))
    end

    # Regression: the offset walk searched for the next marker at every
    # character, each search scanning ahead to it, so marking a range near the
    # end of a large doc with few markers was quadratic -- reviewing one
    # suggestion on a 300 KB doc took most of a minute inside a row lock.
    it "searches for markers once per marker, not once per character" do
      pattern = described_class::ANY_PATTERN.dup
      stub_const("#{described_class}::ANY_PATTERN", pattern)
      searches = 0
      allow(pattern).to receive(:match).and_wrap_original { |original, *args| searches += 1; original.call(*args) }
      small, large = [ 200, 2_000 ].map do |lines|
        markdown = "Plain prose with no markers in it at all.\n" * lines
        searches = 0
        inserted = described_class.insert(markdown: markdown, marker_id: "r1",
                                           start_offset: markdown.length - 60, end_offset: markdown.length - 20,
                                           anchor_kind: "range")

        expect(inserted.selected_markdown).to eq(markdown[-60...-20])
        searches
      end
      expect(large).to be <= small
    end
  end
end
