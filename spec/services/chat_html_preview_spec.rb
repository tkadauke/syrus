require "rails_helper"

RSpec.describe ChatHtmlPreview do
  let_it_be(:user) { Factories.user }
  let_it_be(:chat) { ChatSession.create!(user: user) }

  def payload(files = { "index.html" => "<h1>hi</h1>", "app.css" => "h1{}" }, **extra)
    { "entry" => "index.html", "root" => "site", "revision" => "abc123", "skipped" => [], "truncated" => false,
      "files" => files.transform_values { |body| Base64.strict_encode64(body) } }.merge(extra.stringify_keys)
  end

  def publish(body = payload, path: "site/index.html")
    described_class.publish!(chat_session: chat, path: path, payload: body)
  end

  it "publishes a private repository_file panel bound to the revision without listing it as a mockup" do
    result = publish

    expect(result.panel).to have_attributes(source_kind: "repository_file", source_path: "site/index.html", visibility: "private", title: "index.html")
    expect(result.version).to have_attributes(source_revision: "abc123", entry_file: "index.html", file_count: 2)
    expect(result.version.file_for("app.css").download).to eq("h1{}")
    expect(chat.preview_panels.mockups).to be_empty
  end

  it "reuses the version for the same revision and replaces it when the revision moves" do
    first = publish
    again = publish
    moved = publish(payload({ "index.html" => "v2" }, revision: "def456"))

    expect(again.version.id).to eq(first.version.id)
    expect(moved.version.id).not_to eq(first.version.id)
    expect(moved.panel.id).to eq(first.panel.id)
    expect(moved.panel.current_version.file_for("index.html").download).to eq("v2")
  end

  it "keeps only the most recent versions" do
    5.times { |index| publish(payload({ "index.html" => "v#{index}" }, revision: "rev#{index}")) }

    expect(chat.preview_panels.find_by!(source_path: "site/index.html").preview_panel_versions.count).to eq(described_class::MAX_VERSIONS)
  end

  it "never makes a repository panel public" do
    panel = publish.panel

    expect(panel.update(visibility: "public")).to be(false)
    expect(panel.errors[:visibility]).to be_present
  end

  it "requires an explicit mode before a token can be minted" do
    expect(publish.panel.explicit_mode_required?).to be(true)
    expect(PreviewPanel.new(source_kind: "mockup").explicit_mode_required?).to be(false)
  end

  it "rejects traversal, absolute and oddly normalized bundle paths" do
    [ "../x.html", "/etc/passwd", "a/../b.html", "a//b.html", "a\\b.html", "./index.html" ].each do |name|
      expect { publish(payload({ "index.html" => "x", name => "y" })) }.to raise_error(described_class::Rejected), name
    end
  end

  it "re-checks the relay's limits" do
    expect(publish.version.file_count).to eq(2)
    stub_const("ChatWorkspace::PREVIEW_MAX_FILES", 1)
    expect { publish }.to raise_error(described_class::Rejected)

    stub_const("ChatWorkspace::PREVIEW_MAX_FILES", 10)
    stub_const("ChatWorkspace::PREVIEW_MAX_FILE_BYTES", 3)
    expect { publish }.to raise_error(described_class::Rejected)

    stub_const("ChatWorkspace::PREVIEW_MAX_FILE_BYTES", 100)
    stub_const("ChatWorkspace::PREVIEW_MAX_TOTAL_BYTES", 12)
    expect { publish }.to raise_error(described_class::Rejected)
  end

  it "rejects missing entries, empty bundles and bad encoding" do
    expect { publish(payload(entry: "nope.html")) }.to raise_error(described_class::Rejected)
    expect { publish(payload({})) }.to raise_error(described_class::Rejected)
    expect { publish(payload.merge("files" => { "index.html" => "!!not base64" })) }.to raise_error(described_class::Rejected) do |error|
      expect(error.cause).to be_a(ArgumentError)
    end
    expect(chat.preview_panels).to be_empty
  end

  it "serves files through the shared engine's jailed content source" do
    version = publish.version
    session = PreviewSession::ForPanel.build(version.preview_panel, version: version, mode: "static", session_id: "0123456789abcdef")

    expect(session.resolve("/").body).to eq("<h1>hi</h1>")
    expect(session.resolve("/app.css").content_type).to eq("text/css")
    expect(session.resolve("/missing.js")).to be_nil
    expect { session.resolve("/../secret") }.to raise_error(PreviewSession::Forbidden)
    expect(session.policy.brokers_capabilities?).to be(false)
  end
end
