require "rails_helper"

# Active Storage's own upload entry points save the database row first and
# upload second: attach(io:) and attach(uploaded_file) upload in an
# after-commit callback, and Blob.create_and_upload! saves the blob row before
# uploading. A storage outage then leaves rows pointing at files that never
# arrived, which is how visual-review screenshots were lost in production.
# Every upload goes through StoredUpload, which uploads before recording.
RSpec.describe "uploads store their bytes before recording them" do
  RECORD_FIRST = [
    /\.attach\(\s*io:/,
    /\bcreate_and_upload!/,
    /\.attach\((?:file|upload|uploaded_file)\s*\)/,
    /\.attach\(params\b/
  ].freeze

  it "never records an attachment or blob ahead of its upload" do
    offenders = Dir.glob(Rails.root.join("{app,lib,plugins/*/app,plugins/*/lib}/**/*.rb")).filter_map do |file|
      relative = Pathname(file).relative_path_from(Rails.root).to_s
      next if relative == "app/services/stored_upload.rb"

      source = File.read(file)
      RECORD_FIRST.filter_map do |pattern|
        source.to_enum(:scan, pattern).map do
          line = source[0, Regexp.last_match.begin(0)].count("\n") + 1
          "#{relative}:#{line}"
        end.presence
      end.flatten.presence
    end.flatten

    expect(offenders).to be_empty, "Upload through StoredUpload.blob! / from_upload! instead:\n#{offenders.join("\n")}"
  end
end
