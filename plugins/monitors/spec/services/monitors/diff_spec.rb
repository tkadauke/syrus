require "rails_helper"
require_relative "../../support/monitor_definitions"

RSpec.describe Monitors::Diff, :monitors do
  let(:target) { build_target(allowed_hosts: [ "api.example.com" ]).tap(&:valid?) }

  # Definitions go through the validator so both sides are normalized the way
  # saved versions are.
  def normalize(definition)
    outcome = Monitors::DefinitionValidator.new(target: target, credential_lookup: found_credentials).call(definition)
    raise "invalid test definition: #{outcome.refusals.map(&:code)}" unless outcome.ok?

    outcome.definition
  end

  def diff(before, after) = described_class.call(normalize(before), normalize(after))

  def step(**overrides) = health_step(**overrides.transform_keys(&:to_s))

  def with_assertions(*assertions, **overrides) = step(assertions: assertions, **overrides)

  # The loosening kinds a change reports, and whether it loosens at all.
  def loosening_kinds(before, after) = diff(before, after).loosening_changes.map(&:kind)

  def loosens?(before, after) = diff(before, after).loosening?

  it "reports nothing for identical definitions" do
    result = diff(definition, definition)

    expect(result.changes).to be_empty
    expect(result).not_to be_loosening
  end

  it "treats the first version, with nothing before it, as loosening nothing" do
    result = described_class.call(nil, normalize(definition))

    expect(result.kinds).to eq([ :step_added ])
    expect(result).not_to be_loosening
  end

  it "serializes each change with its loosening flag" do
    change = diff(definition, definition(step(id: "other"))).changes.first.to_h

    expect(change).to include("kind" => "step_removed", "section" => "steps", "step_id" => "health", "loosening" => true)
  end

  describe "removing an assertion" do
    it "loosens, and adding one does not" do
      full = definition(step)
      fewer = definition(step(assertions: step["assertions"].first(2)))

      expect(loosening_kinds(full, fewer)).to eq([ :assertion_removed ])
      expect(diff(full, fewer).changes.first.assertion_id).to eq("fast")
      expect(loosens?(fewer, full)).to be(false)
      expect(diff(fewer, full).kinds).to eq([ :assertion_added ])
    end

    it "loosens when every assertion is removed" do
      removed = diff(definition(step), definition(step(assertions: []))).loosening_changes
      expect(removed.map(&:kind)).to all(eq(:assertion_removed))
      expect(removed.map(&:assertion_id)).to match_array(step.fetch("assertions").pluck("id"))
    end
  end

  describe "removing a step" do
    let(:two_steps) { definition(step, step(id: "second")) }

    it "loosens, and adding one does not" do
      expect(loosening_kinds(two_steps, definition(step))).to eq([ :step_removed ])
      expect(loosens?(definition(step), two_steps)).to be(false)
      expect(diff(definition(step), two_steps).kinds).to eq([ :step_added ])
    end

    it "loosens when a teardown step is removed, and not when one is added" do
      with_teardown = definition(step, teardown: [ step(id: "cleanup") ])

      expect(loosening_kinds(with_teardown, definition(step))).to eq([ :step_removed ])
      expect(diff(with_teardown, definition(step)).changes.first.section).to eq("teardown")
      expect(loosens?(definition(step), with_teardown)).to be(false)
    end

    it "loosens when a step becomes a different type, since the old check is gone" do
      replaced = step("type" => "wait", "config" => { "duration_ms" => 10 }, "assertions" => [])

      expect(loosening_kinds(definition(step), definition(replaced))).to eq([ :step_removed ])
    end

    it "loosens when a step moves out of the steps into teardown" do
      expect(loosens?(definition(step, step(id: "second")), definition(step, teardown: [ step(id: "second") ]))).to be(true)
    end

    it "does not loosen when steps are reordered" do
      expect(loosens?(two_steps, definition(step(id: "second"), step))).to be(false)
    end
  end

  describe "widening a deadline" do
    def http(timeout) = step("config" => { "method" => "GET", "path" => "/health", "timeout_ms" => timeout })

    it "loosens when a timeout grows, and not when it shrinks" do
      expect(loosening_kinds(definition(http(5_000)), definition(http(20_000)))).to eq([ :deadline_widened ])
      expect(loosens?(definition(http(5_000)), definition(http(2_000)))).to be(false)
      expect(loosens?(definition(http(5_000)), definition(http(5_000)))).to be(false)
    end

    it "records the key and both values" do
      change = diff(definition(http(5_000)), definition(http(20_000))).loosening_changes.first

      expect(change.before).to eq("timeout_ms" => 5_000)
      expect(change.after).to eq("timeout_ms" => 20_000)
    end

    it "loosens when a poll deadline grows, and not when it shrinks" do
      poll = ->(deadline) { { "id" => "job", "type" => "poll", "config" => { "step" => { "type" => "http", "config" => { "method" => "GET", "path" => "/job" } }, "deadline_ms" => deadline } } }

      expect(loosening_kinds(definition(poll.call(30_000)), definition(poll.call(60_000)))).to eq([ :deadline_widened ])
      expect(loosens?(definition(poll.call(30_000)), definition(poll.call(10_000)))).to be(false)
    end

    it "loosens when the step inside a poll gets a longer timeout" do
      poll = ->(timeout) { { "id" => "job", "type" => "poll", "config" => { "step" => { "type" => "http", "config" => { "method" => "GET", "path" => "/job", "timeout_ms" => timeout } } } } }

      expect(loosening_kinds(definition(poll.call(1_000)), definition(poll.call(9_000)))).to eq([ :deadline_widened ])
      expect(loosens?(definition(poll.call(9_000)), definition(poll.call(1_000)))).to be(false)
    end

    it "does not treat a longer wait, an interval or another config change as a deadline" do
      wait = ->(ms) { { "id" => "pause", "type" => "wait", "config" => { "duration_ms" => ms } } }
      poll = ->(interval) { { "id" => "job", "type" => "poll", "config" => { "step" => { "type" => "http", "config" => { "method" => "GET", "path" => "/job" } }, "interval_ms" => interval } } }

      expect(loosens?(definition(wait.call(100)), definition(wait.call(9_000)))).to be(false)
      expect(loosens?(definition(poll.call(1_000)), definition(poll.call(9_000)))).to be(false)
      expect(diff(definition(http(5_000)), definition(step("config" => { "method" => "GET", "path" => "/other", "timeout_ms" => 5_000 }))).kinds).to eq([ :step_config_changed ])
    end

    it "loosens a script timeout" do
      script = ->(ms) { { "id" => "s", "type" => "script", "config" => { "source" => "export default () => {}", "timeout_ms" => ms } } }

      expect(loosens?(definition(script.call(1_000)), definition(script.call(9_000)))).to be(true)
      expect(loosens?(definition(script.call(9_000)), definition(script.call(1_000)))).to be(false)
    end
  end

  describe "widening a latency budget" do
    def budget(ms) = with_assertions({ "id" => "fast", "type" => "latency", "max_ms" => ms })

    it "loosens when the budget grows, and not when it shrinks" do
      expect(loosening_kinds(definition(budget(800)), definition(budget(1_500)))).to eq([ :latency_widened ])
      expect(loosens?(definition(budget(800)), definition(budget(300)))).to be(false)
      expect(diff(definition(budget(800)), definition(budget(300))).kinds).to eq([ :assertion_changed ])
    end
  end

  describe "relaxing a comparison" do
    def json(operator, value, path: "$.items") = with_assertions({ "id" => "a", "type" => "json", "path" => path, "op" => operator, "value" => value }.compact)

    it "loosens a lower minimum length, and not a higher one" do
      expect(loosening_kinds(definition(json("length_at_least", 3)), definition(json("length_at_least", 1)))).to eq([ :assertion_relaxed ])
      expect(loosens?(definition(json("length_at_least", 3)), definition(json("length_at_least", 5)))).to be(false)
    end

    it "loosens a higher maximum, and not a lower one" do
      expect(loosens?(definition(json("number_at_most", 10)), definition(json("number_at_most", 99)))).to be(true)
      expect(loosens?(definition(json("number_at_most", 10)), definition(json("number_at_most", 5)))).to be(false)
    end

    it "loosens a different expected value, an equality made an existence check and an exists made missing" do
      expect(loosens?(definition(json("equals", "ok", path: "$.state")), definition(json("equals", "failed", path: "$.state")))).to be(true)
      expect(loosens?(definition(json("equals", "ok", path: "$.state")), definition(json("exists", nil, path: "$.state")))).to be(true)
      expect(loosens?(definition(json("exists", nil, path: "$.state")), definition(json("missing", nil, path: "$.state")))).to be(true)
    end

    it "does not loosen an existence check made an equality or a shorter substring made longer" do
      expect(loosens?(definition(json("exists", nil, path: "$.state")), definition(json("equals", "ok", path: "$.state")))).to be(false)
      expect(loosens?(definition(json("contains", "ok", path: "$.state")), definition(json("contains", "okay", path: "$.state")))).to be(false)
      expect(loosens?(definition(json("contains", "okay", path: "$.state")), definition(json("contains", "ok", path: "$.state")))).to be(true)
    end

    it "loosens when the assertion looks at a different path or becomes a different type" do
      expect(loosens?(definition(json("exists", nil, path: "$.a")), definition(json("exists", nil, path: "$.b")))).to be(true)
      expect(loosens?(definition(json("exists", nil)), definition(with_assertions({ "id" => "a", "type" => "body_contains", "value" => "x" })))).to be(true)
    end

    it "loosens a status equality widened to a range, and not a range narrowed to an equality" do
      equals = with_assertions({ "id" => "a", "type" => "status", "op" => "equals", "value" => 200 })
      range = with_assertions({ "id" => "a", "type" => "status", "op" => "in_range", "value" => [ 200, 299 ] })

      expect(loosening_kinds(definition(equals), definition(range))).to eq([ :assertion_relaxed ])
      expect(loosens?(definition(range), definition(equals))).to be(false)
    end

    it "loosens a header contains made an existence check, and not the reverse" do
      contains = with_assertions({ "id" => "a", "type" => "header", "name" => "Content-Type", "op" => "contains", "value" => "json" })
      exists = with_assertions({ "id" => "a", "type" => "header", "name" => "content-type", "op" => "exists" })

      expect(loosens?(definition(contains), definition(exists))).to be(true)
      expect(loosens?(definition(exists), definition(contains))).to be(false)
    end

    it "loosens a lower minimum certificate lifetime, and not a higher one" do
      tls = ->(days) { { "id" => "t", "type" => "tls", "config" => { "host" => "api.example.com" }, "assertions" => [ { "id" => "c", "type" => "cert_expiry", "min_days" => days } ] } }

      expect(loosens?(definition(tls.call(14)), definition(tls.call(3)))).to be(true)
      expect(loosens?(definition(tls.call(14)), definition(tls.call(30)))).to be(false)
    end

    it "loosens a browser element made less strict, and not the reverse" do
      browser = lambda do |assertion|
        { "id" => "b", "type" => "browser", "config" => { "actions" => [ { "action" => "visit", "path" => "/" } ] }, "assertions" => [ { "id" => "e", "type" => "element", "selector" => "li" }.merge(assertion) ] }
      end
      many = { "check" => "count", "op" => "number_at_least", "value" => 5 }
      few = { "check" => "count", "op" => "number_at_least", "value" => 1 }

      expect(loosens?(definition(browser.call(many)), definition(browser.call(few)))).to be(true)
      expect(loosens?(definition(browser.call(few)), definition(browser.call(many)))).to be(false)
      expect(loosens?(definition(browser.call({ "check" => "visible" })), definition(browser.call({ "check" => "hidden" })))).to be(true)
    end

    it "treats any change to an opaque assertion as loosening, and an unchanged one as nothing" do
      script = ->(source) { with_assertions({ "id" => "s", "type" => "script", "source" => source }) }
      schema = ->(type) { with_assertions({ "id" => "j", "type" => "json_schema", "schema" => { "type" => type } }) }

      expect(loosens?(definition(script.call("a")), definition(script.call("b")))).to be(true)
      expect(diff(definition(script.call("a")), definition(script.call("a"))).changes).to be_empty
      expect(loosens?(definition(schema.call("object")), definition(schema.call("array")))).to be(true)
    end
  end

  describe "disabling a step" do
    def disabled(**attributes) = step(**{ "enabled" => false, "disabled_reason" => "flaky" }.merge(attributes.transform_keys(&:to_s)).symbolize_keys)

    it "loosens with or without an expiry" do
      expect(loosening_kinds(definition(step), definition(disabled))).to eq([ :step_disabled ])
      expect(loosening_kinds(definition(step), definition(disabled("disabled_until" => "2030-01-01T00:00:00Z")))).to eq([ :step_disabled ])
    end

    it "loosens when an expiry is dropped or extended" do
      with_expiry = definition(disabled("disabled_until" => "2030-01-01T00:00:00Z"))

      expect(loosens?(with_expiry, definition(disabled))).to be(true)
      expect(loosening_kinds(with_expiry, definition(disabled("disabled_until" => "2031-01-01T00:00:00Z")))).to eq([ :step_disable_extended ])
      expect(loosens?(with_expiry, definition(disabled("disabled_until" => "2029-01-01T00:00:00Z")))).to be(false)
    end

    it "does not loosen enabling a step or changing the reason of a disable that was already open-ended" do
      expect(loosens?(definition(disabled), definition(step))).to be(false)
      expect(diff(definition(disabled), definition(step)).kinds).to eq([ :step_enabled ])
      expect(loosens?(definition(disabled), definition(disabled("disabled_reason" => "still flaky")))).to be(false)
    end

    it "loosens disabling a teardown step without an expiry" do
      expect(loosens?(definition(step, teardown: [ step(id: "cleanup") ]), definition(step, teardown: [ disabled(id: "cleanup") ]))).to be(true)
    end
  end

  describe "other changes" do
    it "do not loosen extracts, variables or module references" do
      extract = step(extracts: [ { "name" => "revision", "source" => "json", "path" => "$.revision" } ])

      expect(diff(definition(step), definition(extract)).kinds).to eq([ :extracts_changed ])
      expect(loosens?(definition(step), definition(step, variables: { "a" => "b" }))).to be(false)
      expect(diff(definition(step), definition(step, variables: { "a" => "b" })).kinds).to eq([ :variables_changed ])
    end

    it "reports every loosening in a change that has several" do
      before = definition(step, step(id: "second"))
      after = definition(step(assertions: [], config: { "method" => "GET", "path" => "/health", "timeout_ms" => 50_000 }))

      expect(loosening_kinds(before, after)).to include(:step_removed, :assertion_removed, :deadline_widened)
    end
  end
end

RSpec.describe Monitors::DisableExpiry, :monitors do
  it "classifies extensions consistently for normalized strings and times" do
    earlier = Time.iso8601("2030-01-01T00:00:00Z")
    later = Time.iso8601("2031-01-01T00:00:00Z")

    expect(described_class.extended?(earlier, later)).to be(true)
    expect(described_class.extended?(earlier.iso8601, later.iso8601)).to be(true)
    expect(described_class.extended?(later, earlier)).to be(false)
    expect(described_class.extended?(earlier, nil)).to be(true)
    expect(described_class.extended?(nil, later)).to be(false)
  end
end
