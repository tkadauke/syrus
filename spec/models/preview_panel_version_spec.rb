require "rails_helper"

RSpec.describe PreviewPanelVersion, type: :model do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }
  let_it_be(:chat_session) { ChatSession.create!(user: user, repository: repository) }
  let_it_be(:panel) { PreviewPanel.create!(chat_session: chat_session, title: "Widget preview") }

  describe "#file_for" do
    it "attaches files by relative filename" do
      version = panel.create_version!("index.html" => "<h1>hi</h1>", "css/app.css" => "body { color: red; }")

      expect(version.file_for("index.html").blob.metadata["relative_path"]).to eq("index.html")
      expect(version.file_for("css/app.css").blob.metadata["relative_path"]).to eq("css/app.css")
    end

    it "resolves a blank or root path to index.html" do
      version = panel.create_version!("index.html" => "<h1>hi</h1>")

      expect(version.file_for("/").blob.metadata["relative_path"]).to eq("index.html")
      expect(version.file_for("").blob.metadata["relative_path"]).to eq("index.html")
    end

    it "resolves a blank or root path to the stored entry file" do
      version = panel.create_version!({ "notes.md" => "# Notes", "index.html" => "<h1>hi</h1>" }, entry_file: "notes.md")

      expect(version.file_for("/").blob.metadata["relative_path"]).to eq("notes.md")
      expect(version.file_for("").blob.metadata["relative_path"]).to eq("notes.md")
    end

    it "returns nil for a path with no matching attachment" do
      version = panel.create_version!("index.html" => "<h1>hi</h1>")

      expect(version.file_for("missing.js")).to be_nil
    end
  end

  it "defaults the entry file to index.html" do
    version = panel.create_version!("index.html" => "<h1>hi</h1>")

    expect(version.entry_file).to eq("index.html")
    expect(version.entry_viewer_kind).to eq("html")
  end

  it "infers native viewer metadata from the entry file" do
    version = panel.create_version!({ "diagram.svg" => "<svg></svg>" }, entry_file: "diagram.svg")

    expect(version.entry_content_type).to eq("image/svg+xml")
    expect(version.entry_viewer_kind).to eq("image")
  end

  it "derives summary defaults for versions created outside the panel helper" do
    version = panel.preview_panel_versions.create!(entry_file: "notes.md", file_count: nil, entry_viewer_kind: nil)

    expect(version.file_count).to eq(0)
    expect(version.entry_viewer_kind).to eq("markdown")
  end

  describe "ordering" do
    it "orders newest-first by default" do
      first_version = panel.preview_panel_versions.create!(created_at: 2.hours.ago)
      second_version = panel.preview_panel_versions.create!(created_at: 1.hour.ago)

      expect(panel.preview_panel_versions.reload.to_a).to eq([ second_version, first_version ])
    end
  end

  it "is destroyed with its preview panel" do
    version = panel.create_version!("index.html" => "<h1>hi</h1>")

    expect { panel.destroy }.to change { described_class.where(id: version.id).count }.by(-1)
  end
end
