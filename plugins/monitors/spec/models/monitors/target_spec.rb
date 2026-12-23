require "rails_helper"
require_relative "../../support/monitor_definitions"

RSpec.describe Monitors::Target, :monitors do
  it "accepts a target with credentials and a revision source" do
    target = build_target(revision_source: { "method" => "GET", "path" => "/version", "json_path" => "$.revision", "credential" => "api" })

    expect(target).to be_valid
    expect(target.credential_ref_names).to eq([ "api" ])
    expect(target.credential_name_for("api")).to eq("staging-api-token")
    expect(target.credential_name_for("other")).to be_nil
  end

  it "always allows the base URL's host and normalizes the allow-list" do
    target = build_target(base_url: "https://Staging.Example.com:8443/", allowed_hosts: [ "API.example.com", "api.example.com", " " ])
    target.valid?

    expect(target.allowed_hosts).to eq([ "staging.example.com:8443", "api.example.com" ])
    expect(target.base_url).to eq("https://Staging.Example.com:8443")
    expect(target.host_allowed?("API.example.com")).to be(true)
    expect(target.host_allowed?("evil.example.net")).to be(false)
  end

  it "requires a unique name" do
    create_target
    duplicate = build_target

    expect(duplicate).not_to be_valid
    expect(duplicate.errors.of_kind?(:name, :taken)).to be(true)
    expect(build_target(name: "")).not_to be_valid
  end

  it "requires an http or https base URL without embedded credentials" do
    ["ftp://example.com", "example.com", "https://user:secret@example.com", ""].each do |url|
      target = build_target(base_url: url)

      expect(target).not_to be_valid, "expected #{url.inspect} to be refused"
      expect(target.errors.of_kind?(:base_url, :not_http_url)).to be(true)
    end
  end

  it "refuses a malformed host in the allow-list" do
    target = build_target(allowed_hosts: [ "not a host" ])

    expect(target).not_to be_valid
    expect(target.errors.of_kind?(:allowed_hosts, :host_invalid)).to be(true)
  end

  describe "credential references" do
    it "refuses duplicate names, bad names and references without a credential" do
      expect(build_target(credential_refs: [ { "name" => "a", "credential" => "x" }, { "name" => "a", "credential" => "y" } ]).tap(&:valid?).errors.of_kind?(:credential_refs, :reference_name_duplicate)).to be(true)
      expect(build_target(credential_refs: [ { "name" => "Bad Name", "credential" => "x" } ]).tap(&:valid?).errors.of_kind?(:credential_refs, :reference_name_invalid)).to be(true)
      expect(build_target(credential_refs: [ { "name" => "a", "credential" => " " } ]).tap(&:valid?).errors.of_kind?(:credential_refs, :credential_missing)).to be(true)
      expect(build_target(credential_refs: [ "api" ]).tap(&:valid?).errors.of_kind?(:credential_refs, :not_a_list_of_references)).to be(true)
    end

    it "accepts no references at all" do
      expect(build_target(credential_refs: [])).to be_valid
    end
  end

  describe "revision source" do
    let(:valid_source) { { "method" => "GET", "path" => "/version", "json_path" => "$.revision" } }

    it "is optional" do
      expect(build_target(revision_source: nil)).to be_valid
    end

    it "needs a method, a path starting with a slash and a JSON path starting with $" do
      expect(build_target(revision_source: valid_source.merge("method" => "TRACE")).tap(&:valid?).errors.of_kind?(:revision_source, :method_invalid)).to be(true)
      expect(build_target(revision_source: valid_source.merge("path" => "version")).tap(&:valid?).errors.of_kind?(:revision_source, :path_invalid)).to be(true)
      expect(build_target(revision_source: valid_source.merge("json_path" => "revision")).tap(&:valid?).errors.of_kind?(:revision_source, :json_path_invalid)).to be(true)
    end

    it "refuses unknown keys and a credential the target does not have" do
      expect(build_target(revision_source: valid_source.merge("regex" => "x")).tap(&:valid?).errors.of_kind?(:revision_source, :key_unknown)).to be(true)
      expect(build_target(revision_source: valid_source.merge("credential" => "missing")).tap(&:valid?).errors.of_kind?(:revision_source, :credential_not_on_target)).to be(true)
    end
  end

  it "cannot be deleted while a monitor uses it" do
    target = create_target
    target.monitors.create!(name: "m")

    expect(target.destroy).to be(false)
    expect(target.errors).not_to be_empty
  end
end
