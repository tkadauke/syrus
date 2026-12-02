require "rails_helper"

RSpec.describe Syrus::MemoryBackup do
  let(:record) do
    {
      "portable_id" => SecureRandom.uuid, "kind" => "decision", "scope" => "global",
      "repository" => nil, "content" => "Use the portable contract", "visibility" => "private",
      "confidence" => 0.9, "created_at" => Time.current.iso8601(6), "updated_at" => Time.current.iso8601(6),
      "provenance" => { "provider" => "example" },
      "provider_metadata" => { "com.example.memory" => { "lossless" => true } }
    }
  end

  it "round-trips a checksummed record stream without buffering it in the envelope" do
    output = StringIO.new
    written = described_class::Writer.new(output).write([ record ])
    reader = described_class::Reader.new(StringIO.new(output.string))

    validated = reader.validate

    expect(validated).to be_valid
    expect(validated.checksum).to eq(written.checksum)
    expect(reader.each_record.to_a).to eq([ record ])
  ensure
    reader&.close
  end

  it "rejects an unsupported version before exposing records" do
    source = StringIO.new(%({"format":"syrus.memory-backup","version":2,"created_at":"2026-01-01T00:00:00Z"}\n))
    reader = described_class::Reader.new(source)

    expect { reader.validate }.to raise_error(described_class::UnsupportedVersion)
    expect(reader.records).to be_nil
  end

  it "rejects checksum changes and record-count limits" do
    output = StringIO.new
    described_class::Writer.new(output).write([ record ])
    tampered = output.string.sub("portable contract", "altered contract")

    expect { described_class::Reader.new(StringIO.new(tampered)).validate }
      .to raise_error(described_class::InvalidBackup, /checksum/)
    expect { described_class::Reader.new(StringIO.new(output.string), max_records: 0).validate }
      .to raise_error(described_class::LimitExceeded)
  end
end
