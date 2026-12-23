require "rails_helper"

RSpec.describe FailureProblems::Database do
  # A cause is only set when the driver error is the one being handled.
  def wrapped(number:, message: "driver says no")
    driver = Class.new(StandardError) { define_method(:error_number) { number } }
    begin
      begin
        raise driver, message
      rescue StandardError
        raise ActiveRecord::StatementInvalid, message
      end
    rescue ActiveRecord::StatementInvalid => error
      error
    end
  end

  it "declares schema_version_skew from the vendor error numbers for a missing table or column" do
    [ 1146, 1054 ].each do |number|
      problem = described_class.for(wrapped(number: number))

      expect(problem.code).to eq("schema_version_skew")
      expect(problem).to be_retryable
    end
  end

  it "declares database_capacity from the record-file-full error number" do
    expect(described_class.for(wrapped(number: 1114)).code).to eq("database_capacity")
  end

  it "makes no claim from message text that only looks like those errors" do
    error = wrapped(number: 9999, message: "no such table: widgets / Unknown column 'x' in / record file full")

    expect(described_class.for(error)).to be_nil
  end

  it "makes no claim when the cause carries no vendor error number" do
    error = begin
      begin
        raise "SQLite3::SQLException: no such table: widgets"
      rescue StandardError
        raise ActiveRecord::StatementInvalid, "no such table: widgets"
      end
    rescue ActiveRecord::StatementInvalid => e
      e
    end

    expect(described_class.for(error)).to be_nil
  end

  it "is what FailureProblems.for_exception returns for a StatementInvalid" do
    expect(FailureProblems.for_exception(wrapped(number: 1146)).code).to eq("schema_version_skew")
  end

  it "declares from the vendor error number, so the Problem is structured" do
    expect(described_class.for(wrapped(number: 1146)).provenance).to eq("structured")
    expect(described_class.for(wrapped(number: 1114)).provenance).to eq("structured")
  end
end
