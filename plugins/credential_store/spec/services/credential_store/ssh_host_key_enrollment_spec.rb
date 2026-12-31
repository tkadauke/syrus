require "rails_helper"

RSpec.describe CredentialStore::SshHostKeyEnrollment do
  let(:key_blob) { [ 11 ].pack("N") + "ssh-ed25519" + [ 32 ].pack("N") + ("k" * 32) }
  let(:key_data) { Base64.strict_encode64(key_blob) }
  let(:result) { CredentialStore::SshRunner::Result.new(stdout: "example.test ssh-ed25519 #{key_data}\n", stderr: "", status: 0) }

  after { described_class.runner = nil }

  it "probes with bounded, option-safe arguments and derives the SHA-256 fingerprint" do
    described_class.runner = lambda do |env:, argv:, timeout:, **|
      expect(env).to be_empty
      expect(argv.first).to eq("ssh-keyscan")
      expect(argv.last(2)).to eq([ "--", "example.test" ])
      expect(argv.fetch(argv.index("-T") + 1)).to eq("5")
      expect(argv.fetch(argv.index("-p") + 1)).to eq("22")
      expect(timeout).to eq(10)
      result
    end

    key = described_class.probe!(host: "example.test", port: 22)

    expect(key.as_json).to include(host: "example.test", port: 22, key_type: "ssh-ed25519", known_host: "example.test ssh-ed25519 #{key_data}")
    expect(key.fingerprint).to start_with("SHA256:")
  end

  it "rejects option injection, invalid ports, mismatched manual lines, and timeouts" do
    expect { described_class.probe!(host: "-oProxyCommand=bad", port: 22) }.to raise_error(CredentialStore::SshExec::InvalidTarget)
    expect { described_class.manual!(host: "example.test", port: 0, known_host: "example.test ssh-ed25519 #{key_data}") }.to raise_error(CredentialStore::SshExec::InvalidTarget)
    expect { described_class.manual!(host: "example.test", port: 22, known_host: "other.test ssh-ed25519 #{key_data}") }.to raise_error(CredentialStore::SshExec::InvalidTarget)

    described_class.runner = ->(**) { CredentialStore::SshRunner::Result.new(stdout: "", stderr: "", status: 124) }
    expect { described_class.probe!(host: "example.test", port: 22) }.to raise_error(described_class::ProbeTimedOut)
  end

  it "requires bracketed host notation for a nonstandard port" do
    key = described_class.manual!(host: "example.test", port: 2222, known_host: "[example.test]:2222 ssh-ed25519 #{key_data}")
    expect(key.port).to eq(2222)
  end

  it "rejects truncated, arbitrary, and declared-type-mismatched SSH key blobs" do
    arbitrary = Base64.strict_encode64("a")
    truncated = Base64.strict_encode64([ 11 ].pack("N") + "ssh-ed25519" + [ 32 ].pack("N") + "short")
    mismatched = Base64.strict_encode64([ 7 ].pack("N") + "ssh-rsa" + [ 1 ].pack("N") + "e" + [ 1 ].pack("N") + "n")

    [ arbitrary, truncated, mismatched ].each do |encoded|
      expect {
        described_class.manual!(host: "example.test", port: 22, known_host: "example.test ssh-ed25519 #{encoded}")
      }.to raise_error(CredentialStore::SshExec::InvalidTarget)
    end
  end
end
