require "rails_helper"

RSpec.describe Filters::Schema do
  it "exposes built-in smart folders as named preset values" do
    preset = described_class.for(subject: :epic).find { |field| field.fetch("field") == "smart_folder_preset" }

    expect(preset).to include("label" => "Preset", "bucket" => "preset", "operators" => [ "is" ])
    expect(preset.fetch("values")).to include("value" => "epics_archived", "label" => "Archived")
  end

  describe ".for" do
    it "returns the job subject schema by default" do
      fields = described_class.for.map { |chip| chip["field"] }

      expect(fields).to start_with(*Filters::Registry::CHIPS.keys)
    end

    it "rejects unknown subjects" do
      expect {
        described_class.for(subject: :made_up)
      }.to raise_error(ArgumentError)
    end
  end

  describe ".chip_for" do
    # Regression: class instance variables in Ruby do NOT inherit
    # through `<`. Before the fix, AgentProvider (EnumColumn subclass)
    # reported bucket="" and operators=[] — the chip-bar UI fell back
    # to free-text input instead of an enum dropdown.
    it "inherits bucket from a bucket base class (EnumColumn)" do
      schema = described_class.chip_for("agent_provider")
      expect(schema["bucket"]).to eq("enum")
      expect(schema["operators"]).to include("is", "is_one_of", "is_set")
      # Values are plugin-registry driven (User.agent_providers), so the
      # exact set grows as bundled agent-provider plugins are added; assert
      # the humanized shape and known defaults rather than a closed list.
      expect(schema["values"]).to include(
        { "value" => "claude", "label" => "Claude" },
        { "value" => "codex",  "label" => "Codex" }
      )
      expect(schema["values"].map { |v| v["value"] }).to match_array(User.agent_providers)
    end

    it "inherits string operators from StringColumn base" do
      schema = described_class.chip_for("title")
      expect(schema["bucket"]).to eq("string")
      expect(schema["operators"]).to include(
        "matches", "contains", "does_not_contain",
        "starts_with", "ends_with",
        "equals", "is_set"
      )
      expect(schema["full_text_suggestions"]).to eq(true)
    end

    it "inherits date operators from DateColumn base" do
      schema = described_class.chip_for("created_at")
      expect(schema["bucket"]).to eq("date")
      expect(schema["operators"]).to be_present
      expect(schema["date_precision"]).to eq("datetime")
    end

    it "inherits number operators from NumberColumn base" do
      schema = described_class.chip_for("issue_number")
      expect(schema["bucket"]).to eq("number")
      expect(schema["operators"]).to be_present
    end

    it "still respects per-chip overrides for bucket and values" do
      schema = described_class.chip_for("priority")
      expect(schema["bucket"]).to eq("enum")
      expect(schema["values"].map { |v| v["value"] }).to eq(Job::PRIORITIES)
    end

    it "embeds preset expansions on chips that declare them" do
      schema = described_class.chip_for("attention")
      expect(schema["expansions"]).to be_a(Hash)
      expect(schema["expansions"].keys).to include("stale", "blocked", "pinned")
      expect(schema["expansions"]["pinned"]).to eq(
        "field" => "pinned_by_me", "op" => "is_true", "value" => nil
      )
    end

    it "omits the expansions key for chips that don't declare them" do
      schema = described_class.chip_for("priority")
      expect(schema).not_to have_key("expansions")
    end

    it "populates values for triaging_reason from the Job constant" do
      schema = described_class.chip_for("triaging_reason")
      expect(schema["values"].map { |v| v["value"] }).to match_array(Job::TRIAGING_REASONS)
    end

    it "populates values for age from CUTOFFS" do
      schema = described_class.chip_for("age")
      expect(schema["values"].map { |v| v["value"] }).to eq(Filters::Chips::Jobs::Age::CUTOFFS.keys)
    end

    it "humanizes enum value labels (acronyms, sentence-case)" do
      labels = described_class.chip_for("closure_reason")["values"].to_h { |v| [ v["value"], v["label"] ] }
      # Closure reasons are labeled with their category prefix.
      expect(labels["pr_merged"]).to eq("Delivered — PR merged")
      expect(labels["external_pr_merged"]).to eq("Delivered — External PR merged")
      expect(labels["emergency_landed"]).to eq("Delivered — Emergency landed")
      expect(labels["issue_closed"]).to eq("External — Issue closed")
      expect(labels["too_many_failures"]).to eq("Gave up — Too many failures")
    end

    it "exposes both composite and individual AASM state values for the state chip" do
      labels = described_class.chip_for("state")["values"].to_h { |v| [ v["value"], v["label"] ] }
      # Composites get explicit labels that disambiguate from
      # individual AASM state names they collide with.
      expect(labels["open"]).to eq("Any open")
      expect(labels["closed"]).to eq("Closed or merged")
      # Individual AASM states pass through humanize_value.
      expect(labels["backlog"]).to eq("Backlog")
      expect(labels["triaging"]).to eq("Triaging")
      expect(labels["blocked_by_epic"]).to eq("Blocked by epic")
      expect(labels["queued"]).to eq("Queued")
      expect(labels["running"]).to eq("Running")
      expect(labels["implemented"]).to eq("Implemented")
      expect(labels["failed"]).to eq("Failed")
      expect(labels["approved"]).to eq("Approved")
      expect(labels["landing"]).to eq("Landing")
    end

    it "renders pr_mergeable as a boolean tri-state chip" do
      schema = described_class.chip_for("pr_mergeable")
      expect(schema["operators"]).to eq(Filters::Registry.find("pr_mergeable").operators.map(&:to_s))
      expect(schema["bucket"]).to eq("boolean")
      expect(schema["operators"]).to include(*%w[is_true is_false is_set is_unset])
      expect(schema["values"]).to eq([])
    end

    it "strips is_set / is_unset from non-nullable date columns" do
      schema = described_class.chip_for("created_at")
      expect(schema["operators"]).to eq(Filters::Registry.find("created_at").operators.map(&:to_s))
      expect(schema["operators"]).to include(*%w[before after between within_last more_than_ago])
      expect(schema["operators"]).not_to include("is_set", "is_unset")
    end

    it "keeps is_set / is_unset on nullable date columns" do
      schema = described_class.chip_for("finished_at")
      expect(schema["operators"]).to include("is_set", "is_unset")
    end

    it "renders Epic-subject metadata from the Epic chip set" do
      schema = described_class.for(subject: :epic)
      fields = schema.map { |chip| chip["field"] }

      expect(fields).to match_array([ "smart_folder_preset", *Filters::SUBJECTS.fetch(:epic).fields ])
      expect(schema.find { |chip| chip["field"] == "state" }["values"].map { |v| v["value"] }).to eq(Epic::STATES)
      expect(schema.find { |chip| chip["field"] == "attention" }["values"].map { |v| v["value"] }).to include("ready_to_start", "recently_done")
    end

    it "marks typeahead chips without embedding inline values" do
      user = Factories.user
      repo = Factories.repository(user: user, owner: "acme", name: "widgets")
      Factories.job_record(user: user, repository: repo, issue_number: 42, issue_title: "Add greeting")

      schema = described_class.chip_for("job_id", user: user, subject: :workflow)

      expect(schema["typeahead"]).to eq(true)
      expect(schema).not_to have_key("values")
    end

    it "marks FK chips as typeahead instead of embedding inline values" do
      user = Factories.user
      Factories.repository(user: user, owner: "acme", name: "widgets")

      schema = described_class.chip_for("repository_id", user: user)

      expect(schema["bucket"]).to eq("fk")
      expect(schema["typeahead"]).to eq(true)
      expect(schema).not_to have_key("values")
    end

    it "flags the Admin Plugins search chip as the subject's pinned free-text search field" do
      schema = described_class.chip_for("search", subject: :admin_plugins)

      expect(schema["free_text_search"]).to eq(true)
    end

    it "omits the free_text_search key for chips that don't declare it" do
      schema = described_class.chip_for("enabled", subject: :admin_plugins)

      expect(schema).not_to have_key("free_text_search")
    end

    it "renders admin plugin experimental chip metadata" do
      schema = described_class.chip_for("experimental", subject: :admin_plugins)

      expect(schema["values"]).to include({ "value" => "experimental", "label" => "Experimental" })
    end
  end
end
