require "rails_helper"
require_relative "../../support/timeline_factories"

RSpec.describe WorkerTimeline::MacroQueryFilter do
  include TimelineFactories

  # The subject is contributed by the plugin, so it exists only while the
  # plugin is enabled.
  before { PluginRecord.find_by!(name: "worker_timeline").update!(enabled: true) }

  def encode(tree) = Filters::QueryParam.encode(tree)

  def filter_from_chips(chips)
    described_class.from_params(ActionController::Parameters.new(q: encode("and" => chips)))
  end

  describe ".schema" do
    it "accepts every field and operator offered by the FilterBar" do
      described_class.schema.each do |field|
        name = field.fetch("field")
        sample = field.dig("values", 0, "value") || (name == "hostname" ? "worker-x" : 1)
        values = {
          "is_one_of" => [ sample ],
          "within_last" => { "n" => 1, "unit" => "hours" },
          "between" => [ 2.hours.ago.iso8601, 1.hour.ago.iso8601 ]
        }

        field.fetch("operators").each do |op|
          chip = { "field" => name, "op" => op, "value" => values.fetch(op, sample) }
          expect(filter_from_chips([ chip ]).to_h).to eq("and" => [ chip ])
        end
      end
    end

    it "describes repository_id/epic_id/hostname as fk fields, job_type/status as multi-select enums, and window as a date bucket" do
      fields = described_class.schema.index_by { |field| field.fetch("field") }

      expect(fields.keys).to include(*Filters::Registry.fields(subject: :worker_timeline))
      expect(fields.fetch("repository_id")).to include("bucket" => "fk", "operators" => include("is"), "typeahead" => true)
      expect(fields.fetch("epic_id")).to include("bucket" => "fk", "operators" => include("is"), "typeahead" => true)
      expect(fields.fetch("hostname")).to include("bucket" => "fk", "operators" => include("is"), "typeahead" => true)
      expect(fields.fetch("job_type")).to include("bucket" => "enum", "operators" => include("is_one_of"))
      expect(fields.fetch("job_type").fetch("values")).to include(
        a_hash_including("value" => "user", "label" => "User"),
        a_hash_including("value" => "system", "label" => "Infrastructure")
      )
      expect(fields.fetch("status")).to include("bucket" => "enum", "operators" => include("is_one_of"))
      expect(fields.fetch("status").fetch("values")).to include(
        a_hash_including("value" => "queued", "label" => "Queued"),
        a_hash_including("value" => "running", "label" => "Running"),
        a_hash_including("value" => "succeeded", "label" => "Succeeded"),
        a_hash_including("value" => "failed", "label" => "Failed"),
        a_hash_including("value" => "cancelled", "label" => "Cancelled")
      )
      expect(fields.fetch("window")).to include("bucket" => "date", "operators" => include("within_last", "between"))
    end
  end

  describe "#from / #to" do
    it "defaults to the last 3 hours with no window chip" do
      filter = described_class.new(nil)

      expect(filter.to - filter.from).to be_within(1).of(3.hours)
    end

    it "computes an absolute range from a within_last chip" do
      filter = described_class.new({ "and" => [ { "field" => "window", "op" => "within_last", "value" => { "n" => 30, "unit" => "minutes" } } ] })

      expect(filter.to - filter.from).to be_within(1).of(30.minutes)
    end

    it "computes an absolute range from a between chip" do
      filter = described_class.new({ "and" => [ { "field" => "window", "op" => "between", "value" => [ "2026-01-01", "2026-01-02" ] } ] })

      expect(filter.from).to eq(Time.zone.parse("2026-01-01"))
      expect(filter.to).to eq(Time.zone.parse("2026-01-02"))
    end

    it "rejects a within_last chip with an unsupported unit" do
      expect {
        described_class.new({ "and" => [ { "field" => "window", "op" => "within_last", "value" => { "n" => 30, "unit" => "fortnights" } } ] })
      }.to raise_error(ArgumentError)
    end

    it "rejects a between chip with an unparsable bound" do
      expect {
        described_class.new({ "and" => [ { "field" => "window", "op" => "between", "value" => [ "not-a-date", "2026-01-02" ] } ] })
      }.to raise_error(ArgumentError)
    end

    it "clamps a between chip's end bound to now when it names a future time" do
      freeze_time
      future = 2.days.from_now
      filter = described_class.new({ "and" => [ { "field" => "window", "op" => "between", "value" => [ "2026-01-01", future.iso8601 ] } ] })

      expect(filter.to).to eq(Time.current)
    end

    it "leaves a between chip's end bound alone when it is in the past" do
      filter = described_class.new({ "and" => [ { "field" => "window", "op" => "between", "value" => [ "2026-01-01", "2026-01-02" ] } ] })

      expect(filter.to).to eq(Time.zone.parse("2026-01-02"))
    end

    it "keeps the default display range for a negated window" do
      filter = described_class.new({ "not" => { "field" => "window", "op" => "within_last", "value" => { "n" => 30, "unit" => "minutes" } } })

      expect(filter.to - filter.from).to be_within(1).of(3.hours)
    end
  end

  describe "expression evaluation" do
    let(:epic) { Factories.epic }
    let(:job) { Factories.job_record(repository: epic.repository, epic:, state: "running") }
    let(:workflow) { timeline_workflow(job:, started_at: 20.minutes.ago, created_at: 30.minutes.ago) }

    it "requires all workflow, host and time predicates to match" do
      chips = [
        { "field" => "repository_id", "op" => "is", "value" => job.repository_id },
        { "field" => "epic_id", "op" => "is", "value" => epic.id },
        { "field" => "hostname", "op" => "is", "value" => "worker-x" },
        { "field" => "status", "op" => "is_one_of", "value" => %w[ running queued ] },
        { "field" => "job_type", "op" => "is_one_of", "value" => %w[ user ] },
        { "field" => "window", "op" => "within_last", "value" => { "n" => 1, "unit" => "hours" } }
      ]
      filter = filter_from_chips(chips)
      context = { source: :span, attribution: { hostname: "worker-x" } }
      expect(filter.matches_workflow?(workflow, **context)).to be(true)

      mismatches = {
        "repository_id" => job.repository_id + 1, "epic_id" => epic.id + 1, "hostname" => "worker-y",
        "status" => [ "failed" ], "job_type" => [ "system" ], "window" => [ 2.hours.ago.iso8601, 1.hour.ago.iso8601 ]
      }
      chips.each_with_index do |chip, index|
        field = chip.fetch("field")
        mismatch = chip.merge("value" => mismatches.fetch(field))
        mismatch["op"] = "between" if field == "window"
        variant = chips.dup
        variant[index] = mismatch
        expect(filter_from_chips(variant).matches_workflow?(workflow, **context)).to be(false),
          "A mismatched #{field} predicate should exclude this workflow"
      end
    end

    it "composes nested AND, OR, and NOT groups" do
      tree = {
        "and" => [
          { "or" => [ { "field" => "repository_id", "op" => "is", "value" => job.repository_id + 1 }, { "field" => "repository_id", "op" => "is", "value" => job.repository_id } ] },
          { "not" => { "field" => "hostname", "op" => "is", "value" => "worker-y" } }
        ]
      }
      filter = described_class.new(tree)

      expect(filter.matches_workflow?(workflow, source: :span, attribution: { hostname: "worker-x" })).to be(true)
      expect(filter.matches_workflow?(workflow, source: :span, attribution: { hostname: "worker-y" })).to be(false)
    end

    it "evaluates pending workflows and idle instances with explicit source semantics" do
      status_filter = described_class.new({ "and" => [ { "field" => "status", "op" => "is_one_of", "value" => [ "running" ] } ] })
      hostname_filter = described_class.new({ "and" => [ { "field" => "hostname", "op" => "is", "value" => "worker-x" } ] })
      instance = timeline_instance(hostname: "worker-x")

      expect(status_filter.matches_workflow?(workflow, source: :pending)).to be(true)
      expect(status_filter.matches_instance?(instance)).to be(false)
      expect(hostname_filter.matches_instance?(instance)).to be(true)
    end

    it "rejects unknown fields and unsupported operators" do
      expect { described_class.new({ "field" => "secret", "op" => "is", "value" => true }) }.to raise_error(Filters::UnknownFilterField)
      expect { described_class.new({ "field" => "hostname", "op" => "contains", "value" => "x" }) }.to raise_error(ArgumentError)
    end
  end

  describe "#to_h" do
    it "round-trips the decoded q param's top-level chips" do
      tree = { "and" => [ { "field" => "hostname", "op" => "is", "value" => "worker-x" } ] }
      filter = described_class.from_params(ActionController::Parameters.new(q: encode(tree)))

      expect(filter.to_h).to eq(tree)
    end

    it "serializes to an empty AND when no q param is given" do
      filter = described_class.from_params(ActionController::Parameters.new)

      expect(filter.to_h).to eq({ "and" => [] })
    end
  end
end
