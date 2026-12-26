require "rails_helper"

RSpec.describe Monitors::Comparison do
  def cmp(operator, value = nil) = described_class.build(operator, value)

  def relaxed?(before, after) = described_class.relaxed?(before, after)

  it "has no regular-expression operator" do
    expect(described_class::OPERATORS.keys.grep(/regex|match|pattern/)).to be_empty
    described_class::REGEX_OPERATORS.each { |operator| expect(described_class.known_operator?(operator)).to be(false) }
  end

  describe "relaxed?" do
    it "is false for an identical comparison" do
      %w[exists missing].each { |operator| expect(relaxed?(cmp(operator), cmp(operator))).to be(false) }
      expect(relaxed?(cmp("equals", "ok"), cmp("equals", "ok"))).to be(false)
      expect(relaxed?(cmp("number_at_least", 3), cmp("number_at_least", 3))).to be(false)
    end

    it "treats a lower minimum as relaxed and a higher one as tightened" do
      expect(relaxed?(cmp("number_at_least", 5), cmp("number_at_least", 1))).to be(true)
      expect(relaxed?(cmp("number_at_least", 5), cmp("number_at_least", 9))).to be(false)
      expect(relaxed?(cmp("length_at_least", 3), cmp("length_at_least", 1))).to be(true)
      expect(relaxed?(cmp("length_at_least", 3), cmp("length_at_least", 4))).to be(false)
    end

    it "treats a higher maximum as relaxed and a lower one as tightened" do
      expect(relaxed?(cmp("number_at_most", 5), cmp("number_at_most", 50))).to be(true)
      expect(relaxed?(cmp("number_at_most", 5), cmp("number_at_most", 2))).to be(false)
      expect(relaxed?(cmp("length_less_than", 5), cmp("length_less_than", 6))).to be(true)
    end

    it "distinguishes inclusive from exclusive bounds" do
      expect(relaxed?(cmp("number_greater_than", 5), cmp("number_at_least", 5))).to be(true)
      expect(relaxed?(cmp("number_at_least", 5), cmp("number_greater_than", 5))).to be(false)
      expect(relaxed?(cmp("number_less_than", 5), cmp("number_at_most", 5))).to be(true)
    end

    it "treats a wider range as relaxed and a narrower one as tightened" do
      expect(relaxed?(cmp("in_range", [ 200, 299 ]), cmp("in_range", [ 200, 399 ]))).to be(true)
      expect(relaxed?(cmp("in_range", [ 200, 399 ]), cmp("in_range", [ 200, 299 ]))).to be(false)
    end

    it "treats an equality widened to a range as relaxed, and the reverse as tightened" do
      expect(relaxed?(cmp("number_equals", 200), cmp("in_range", [ 200, 299 ]))).to be(true)
      expect(relaxed?(cmp("in_range", [ 200, 299 ]), cmp("number_equals", 200))).to be(false)
    end

    it "does not compare a length with a value" do
      expect(relaxed?(cmp("number_at_least", 3), cmp("length_at_least", 3))).to be(true)
    end

    it "treats a changed expected value as relaxed" do
      expect(relaxed?(cmp("equals", "ok"), cmp("equals", "failed"))).to be(true)
      expect(relaxed?(cmp("not_equals", "bad"), cmp("not_equals", "worse"))).to be(true)
    end

    it "treats a path that must exist as stricter than one that need not" do
      expect(relaxed?(cmp("equals", "ok"), cmp("exists"))).to be(true)
      expect(relaxed?(cmp("exists"), cmp("equals", "ok"))).to be(false)
      expect(relaxed?(cmp("exists"), cmp("not_equals", "ok"))).to be(true)
      expect(relaxed?(cmp("exists"), cmp("number_at_least", 1))).to be(false)
      expect(relaxed?(cmp("number_at_least", 1), cmp("exists"))).to be(true)
    end

    it "treats flipping exists and missing as relaxed in both directions" do
      expect(relaxed?(cmp("exists"), cmp("missing"))).to be(true)
      expect(relaxed?(cmp("missing"), cmp("exists"))).to be(true)
    end

    it "treats a longer required substring as tightened and a shorter one as relaxed" do
      expect(relaxed?(cmp("contains", "ok"), cmp("contains", "okay"))).to be(false)
      expect(relaxed?(cmp("contains", "okay"), cmp("contains", "ok"))).to be(true)
      expect(relaxed?(cmp("contains", "json"), cmp("equals", "application/json"))).to be(false)
      expect(relaxed?(cmp("equals", "application/json"), cmp("contains", "json"))).to be(true)
    end

    it "treats not-equals narrowed to an equality on another value as tightened" do
      expect(relaxed?(cmp("not_equals", "bad"), cmp("equals", "good"))).to be(false)
      expect(relaxed?(cmp("not_equals", "bad"), cmp("equals", "bad"))).to be(true)
    end
  end

  describe "value_valid?" do
    it "accepts a value that fits the operator and refuses one that does not" do
      expect(described_class.value_valid?("exists", nil)).to be(true)
      expect(described_class.value_valid?("exists", 1)).to be(false)
      expect(described_class.value_valid?("number_at_least", 1.5)).to be(true)
      expect(described_class.value_valid?("number_at_least", "1")).to be(false)
      expect(described_class.value_valid?("length_at_least", -1)).to be(false)
      expect(described_class.value_valid?("length_at_least", 2.5)).to be(false)
      expect(described_class.value_valid?("in_range", [ 1, 2 ])).to be(true)
      expect(described_class.value_valid?("in_range", [ 3, 2 ])).to be(false)
      expect(described_class.value_valid?("contains", nil)).to be(false)
      expect(described_class.value_valid?("contains", "x")).to be(true)
      expect(described_class.value_valid?("equals", { "a" => 1 })).to be(true)
    end
  end
end
