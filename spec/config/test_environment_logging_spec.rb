require "rails_helper"

# Debug logging formats and writes every SQL statement the suite runs, and no
# spec reads log/test.log: the test environment logs at info unless a run asks
# for more with RAILS_LOG_LEVEL.
RSpec.describe "test environment logging" do
  it "logs at info unless RAILS_LOG_LEVEL asks for another level" do
    expected = ENV.fetch("RAILS_LOG_LEVEL", "info")

    expect(Rails.application.config.log_level.to_s).to eq(expected)
    expect(Rails.logger.level).to eq(ActiveSupport::Logger.const_get(expected.upcase))
  end

  it "keeps SQL statements out of the log at the default level" do
    skip "RAILS_LOG_LEVEL asks for another level" if ENV.key?("RAILS_LOG_LEVEL")

    expect(ActiveRecord::Base.logger.debug?).to be(false)
  end
end
