require "rails_helper"

RSpec.describe TransientDatabaseError do
  def wrap(cause)
    raise cause
  rescue StandardError
    begin
      raise ActiveRecord::StatementInvalid, "wrapped"
    rescue ActiveRecord::StatementInvalid => e
      e
    end
  end

  it "recognises lock waits, deadlocks and SQLite busy errors by class, including as a cause" do
    expect(described_class.lock_contention?(ActiveRecord::LockWaitTimeout.new("x"))).to be(true)
    expect(described_class.lock_contention?(ActiveRecord::Deadlocked.new("x"))).to be(true)
    expect(described_class.lock_contention?(wrap(SQLite3::BusyException.new("busy")))).to be(true)
  end

  it "ignores text that merely names a lock" do
    error = ActiveRecord::StatementInvalid.new("Lock wait timeout exceeded; Deadlock found; database is locked")

    expect(described_class.lock_contention?(error)).to be(false)
    expect(described_class.statement_timeout?(error)).to be(false)
  end

  it "recognises a statement timeout by class" do
    expect(described_class.statement_timeout?(ActiveRecord::StatementTimeout.new("x"))).to be(true)
  end

  it "recognises sort memory exhaustion only by MySQL error 1038" do
    expect(described_class.sort_memory_exhausted?(wrap(Mysql2::Error.new("anything", nil, 1038)))).to be(true)
    expect(described_class.sort_memory_exhausted?(wrap(Mysql2::Error.new("Out of sort memory", nil, 1062)))).to be(false)
    expect(described_class.sort_memory_exhausted?(ActiveRecord::StatementInvalid.new("Out of sort memory"))).to be(false)
  end
end
