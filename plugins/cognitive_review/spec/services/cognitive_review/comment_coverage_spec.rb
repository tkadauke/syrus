require "rails_helper"

RSpec.describe CognitiveReview::CommentCoverage do
  describe ".line_unmoved?" do
    # Lines 4..10 shown, line 7 replaced by two lines; context around it.
    let(:patch) do
      <<~PATCH
        @@ -4,7 +4,8 @@ class Job
         four
         five
         six
        -seven
        +seven a
        +seven b
         eight
         nine
         ten
      PATCH
    end

    it "keeps lines above the change" do
      expect([ 1, 4, 6 ].map { |line| described_class.line_unmoved?(patch, line) }).to all(be(true))
    end

    it "moves the changed line and every line below it" do
      expect([ 7, 8, 10, 40 ].map { |line| described_class.line_unmoved?(patch, line) }).to all(be(false))
    end

    it "keeps lines below a change that adds and removes the same number of lines" do
      same = "@@ -7 +7 @@\n-seven\n+SEVEN\n"

      expect(described_class.line_unmoved?(same, 7)).to be(false)
      expect(described_class.line_unmoved?(same, 8)).to be(true)
    end

    it "moves lines below a pure insertion" do
      insertion = "@@ -3,0 +4,2 @@\n+a\n+b\n"

      expect(described_class.line_unmoved?(insertion, 3)).to be(true)
      expect(described_class.line_unmoved?(insertion, 4)).to be(false)
    end
  end
end
