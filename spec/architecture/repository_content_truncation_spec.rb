require "rails_helper"
require "ripper"

# A RepositoryContent::Truncated partial is display-only. Decision callers
# must let the error propagate (or treat it as unavailable), never consume the
# fragment as though it were the complete repository answer.
RSpec.describe "repository content truncation" do
  DISPLAY_PARTIAL_READERS = %w[
    app/services/app/job_source_diff_payload.rb
    app/services/app/job_source_payload.rb
    app/services/mcp/tools/list_repository_files_tool.rb
    plugins/coworkers/app/services/coworkers/workspace_browser.rb
  ].freeze

  it "allows only explicit display callers to read a partial answer" do
    files = Dir.glob(Rails.root.join("{app,plugins/*/app,plugins/*/lib}/**/*.rb"))
    offenders = files.filter_map do |file|
      relative = Pathname(file).relative_path_from(Rails.root).to_s
      next if DISPLAY_PARTIAL_READERS.include?(relative)

      source = File.read(file)
      # A `.partial` call needs the word in the file; lexing the other few
      # thousand files decided nothing and was nearly all of this spec's time.
      next unless source.include?("partial")

      calls = Ripper.lex(source).each_cons(2).filter_map do |left, right|
        next unless left[2] == "." && right[2] == "partial"

        "#{relative}:#{right[0][0]}"
      end
      calls.presence
    end.flatten

    expect(offenders).to be_empty, <<~MSG
      RepositoryContent truncated partials are display-only. Either let the
      error propagate for a decision or explicitly classify a display caller:
        #{offenders.join("\n  ")}
    MSG
  end
end
