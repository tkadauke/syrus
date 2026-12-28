# frozen_string_literal: true

require "spec_helper"

RSpec.describe "Gemfile.lock" do
  let(:lockfile) { File.read(File.expand_path("../../Gemfile.lock", __dir__)) }

  # Regression: the precompiled darwin builds of bcrypt_pbkdf only support
  # Ruby < 3.4. With them locked, a frozen bundle install on an arm64 Mac
  # worker failed instead of building the source gem.
  it "locks only the source build of bcrypt_pbkdf" do
    variants = lockfile.scan(/^    bcrypt_pbkdf \(([^)]+)\)$/).flatten

    expect(variants).not_to be_empty
    expect(variants).to all(match(/\A[\d.]+\z/)), "platform-specific bcrypt_pbkdf locked: #{variants.inspect}"
  end

  # Forked RSpec workers inherit prepared database connections. sqlite3 2.11+
  # deliberately discards writable inherited connections, breaking the
  # transactional primary and search database fixtures in those workers.
  it "keeps sqlite3 on a fork-compatible release" do
    versions = lockfile.scan(/^    sqlite3 \(([\d.]+)(?:-[^)]+)?\)$/).flatten

    expect(versions).not_to be_empty
    expect(versions.map { |version| Gem::Version.new(version) }).to all(be < Gem::Version.new("2.11"))
  end

  it "keeps rspec-rails on the multi-database fixture-compatible release" do
    version = lockfile.match(/^    rspec-rails \(([\d.]+)\)$/)&.captures&.first

    expect(version).to eq("8.1.0")
  end
end
