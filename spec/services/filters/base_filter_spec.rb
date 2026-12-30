require "rails_helper"

RSpec.describe Filters::BaseFilter do
  # Minimal concrete class to exercise the shared behaviour without
  # coupling the spec to any subject-specific filter (Jobs, Epics, …).
  let(:concrete_filter_class) do
    Class.new do
      include Filters::BaseFilter

      def self.build_tree_from_url_params(params)
        return { "and" => [ chip("published", "is_true", nil) ] } if params[:published]
        return nil unless params[:state].present?

        { "and" => [ chip("state", "is", params[:state]) ] }
      end

      def initialize(tree, user: nil)
        @ast = Filters::Ast.parse(tree)
        @user = user
      end

      def apply(scope)
        scope
      end
    end
  end

  def filter_for(tree)
    concrete_filter_class.new(tree)
  end

  def chip(field, op, value)
    { "field" => field, "op" => op, "value" => value }
  end

  describe ".from_tree" do
    it "constructs a filter from a raw hash tree" do
      tree = { "and" => [ chip("state", "is", "open") ] }
      f = concrete_filter_class.from_tree(tree)
      expect(f.to_h).to eq(tree)
    end

    it "accepts user: kwarg" do
      user = Factories.user
      tree = { "and" => [ chip("state", "is", "open") ] }
      f = concrete_filter_class.from_tree(tree, user: user)
      expect(f.to_h).to eq(tree)
    end
  end

  describe "#to_h" do
    it "round-trips an AST tree through Filters::Ast" do
      tree = { "and" => [ chip("state", "is", "open"), chip("kind", "is", "issue") ] }
      expect(filter_for(tree).to_h).to eq(tree)
    end
  end

  describe "#to_query_param" do
    it "produces a base64-encoded representation that Filters::QueryParam can decode" do
      tree = { "and" => [ chip("state", "is", "open") ] }
      f = filter_for(tree)
      decoded = Filters::QueryParam.decode(f.to_query_param)
      expect(decoded).to eq(tree)
    end
  end

  describe "#active?" do
    it "returns false for an empty tree" do
      empty = Filters::Ast.serialize(Filters::Ast::EMPTY)
      expect(filter_for(empty).active?).to be false
    end

    it "returns true when the tree contains at least one chip" do
      tree = { "and" => [ chip("state", "is", "open") ] }
      expect(filter_for(tree).active?).to be true
    end

    it "returns true for chips nested inside OR nodes" do
      tree = { "or" => [ chip("state", "is", "open"), chip("state", "is", "closed") ] }
      expect(filter_for(tree).active?).to be true
    end

    it "returns true for chips nested inside NOT nodes" do
      tree = { "not" => chip("state", "is", "closed") }
      expect(filter_for(tree).active?).to be true
    end
  end

  describe ".capped_count" do
    def matching_jobs(count)
      Job.where(id: Array.new(count) { Factories.job_record.id })
    end

    def rows_read(scope, **options)
      rows = []
      track = lambda do |*, payload|
        rows << payload[:row_count] if payload[:name] != "SCHEMA" && payload[:sql].match?(/\bFROM [`"]?jobs\b/i)
      end
      ActiveSupport::Notifications.subscribed(track, "sql.active_record") do
        Filters::BaseFilter.capped_count(scope, **options)
      end
      rows.sum
    end

    it "stops scanning at limit + 1 rows regardless of true match count" do
      expect(rows_read(matching_jobs(5), limit: 2)).to eq(3)
    end

    it "defaults the scan window to SmartFolder::COUNT_CAP + 1" do
      stub_const("SmartFolder::COUNT_CAP", 3)
      expect(rows_read(matching_jobs(6))).to eq(SmartFolder::COUNT_CAP + 1)
    end

    it "returns the exact count when it is below the limit" do
      scope = matching_jobs(2)

      expect(Filters::BaseFilter.capped_count(scope, limit: 5)).to eq(2)
    end

    it "clamps the result at the limit when the true count meets it" do
      scope = matching_jobs(2)

      expect(Filters::BaseFilter.capped_count(scope, limit: 2)).to eq(2)
    end

    it "clamps the result at the limit when the true count exceeds it" do
      scope = matching_jobs(3)

      expect(Filters::BaseFilter.capped_count(scope, limit: 2)).to eq(2)
    end

    it "is usable as an instance method by any including class" do
      Factories.job_record(issue_number: 1)
      Factories.job_record(issue_number: 2)

      expect(filter_for({ "and" => [] }).capped_count(Job.all, limit: 1)).to eq(1)
    end
  end

  describe ".from_params with a smart folder and query" do
    it "combines two flat trees into a single AND node" do
      left  = { "and" => [ chip("state", "is", "open") ] }
      right = { "and" => [ chip("kind", "is", "issue") ] }
      result = concrete_filter_class.from_params({ q: Filters::QueryParam.encode(right) }, smart_folder: SmartFolder.new(filter: left)).to_h
      expect(result.fetch("and")).to match_array(left.fetch("and") + right.fetch("and"))
    end

    it "flattens nested AND-of-AND into a single level" do
      left  = { "and" => [ chip("state", "is", "open"), chip("kind", "is", "issue") ] }
      right = { "and" => [ chip("repository_id", "is", "42") ] }
      result = concrete_filter_class.from_params({ q: Filters::QueryParam.encode(right) }, smart_folder: SmartFolder.new(filter: left)).to_h
      expect(result.fetch("and")).to match_array(left.fetch("and") + right.fetch("and"))
    end

    it "wraps a non-AND left node in the children array" do
      left  = chip("state", "is", "open")
      right = { "and" => [ chip("kind", "is", "issue") ] }
      result = concrete_filter_class.from_params({ q: Filters::QueryParam.encode(right) }, smart_folder: SmartFolder.new(filter: left)).to_h
      expect(result["and"]).to include(left, chip("kind", "is", "issue"))
    end
  end

  describe ".smart_folder_floor" do
    let(:smart_folder) { Struct.new(:filter).new({ "and" => [ chip("state", "is", "open") ] }) }

    it "returns nil when there is no smart folder to guard" do
      result = concrete_filter_class.smart_folder_floor({}, nil)
      expect(result).to be_nil
    end

    it "keeps the smart folder when the request carries no ad hoc filter at all" do
      result = concrete_filter_class.smart_folder_floor({}, smart_folder)
      expect(result).to eq(smart_folder)
    end

    it "drops the smart folder once legacy URL params make the ad hoc filter active" do
      result = concrete_filter_class.smart_folder_floor({ state: "closed" }, smart_folder)
      expect(result).to be_nil
    end

    it "drops the smart folder when q= carries chips" do
      q = Filters::QueryParam.encode("and" => [ chip("kind", "is", "issue") ])
      result = concrete_filter_class.smart_folder_floor({ q: q }, smart_folder)
      expect(result).to be_nil
    end

    it "drops the smart folder when q= is present but decodes to zero chips" do
      q = Filters::QueryParam.encode("and" => [])
      result = concrete_filter_class.smart_folder_floor({ q: q }, smart_folder)
      expect(result).to be_nil
    end

    it "drops the smart folder when q= is present as a string key" do
      q = Filters::QueryParam.encode("and" => [])
      result = concrete_filter_class.smart_folder_floor({ "q" => q }, smart_folder)
      expect(result).to be_nil
    end
  end

  describe ".build_tree_from_url_params" do
    it "builds a chip hash with field, op, and value" do
      result = concrete_filter_class.build_tree_from_url_params(state: "open").fetch("and").sole
      expect(result).to eq({ "field" => "state", "op" => "is", "value" => "open" })
    end

    it "omits the value key when value is nil" do
      result = concrete_filter_class.build_tree_from_url_params(published: true).fetch("and").sole
      expect(result).to eq({ "field" => "published", "op" => "is_true" })
      expect(result).not_to have_key("value")
    end
  end
end
