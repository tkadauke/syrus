require "rails_helper"

RSpec.describe PreviewPanel::ZipExporter do
  it "caches the immutable archive by version id" do
    user = Factories.user
    chat = ChatSession.create!(user: user)
    panel = PreviewPanel::Service.open!(chat_session: chat, title: "Cached", files: { "index.html" => "first" })
    exporter = described_class.new(panel.current_version)
    cache = ActiveSupport::Cache::MemoryStore.new
    allow(Rails).to receive(:cache).and_return(cache)

    archive = exporter.call
    # A fresh exporter can still serve this version during a storage outage.
    allow(ActiveStorage::Blob.service).to receive(:download).and_raise(ActiveStorage::FileNotFoundError)
    expect(described_class.new(panel.current_version.reload).call).to eq(archive)
    cache.clear
    expect { exporter.call }.to raise_error(ActiveStorage::FileNotFoundError)
  end

  it "does not retain oversized archives in the shared cache" do
    panel = PreviewPanel::Service.open!(chat_session:, title: "Large", files: { "index.html" => "large" })
    cache = ActiveSupport::Cache::MemoryStore.new
    allow(Rails).to receive(:cache).and_return(cache)
    stub_const("PreviewPanel::ZipExporter::MAX_CACHE_BYTES", 3)

    archive = described_class.new(panel.current_version).call

    expect(archive.bytesize).to be > described_class::MAX_CACHE_BYTES
    allow(ActiveStorage::Blob.service).to receive(:download).and_raise(ActiveStorage::FileNotFoundError)
    expect { described_class.new(panel.current_version.reload).call }.to raise_error(ActiveStorage::FileNotFoundError)
  end

  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }
  let_it_be(:chat_session) { ChatSession.create!(user: user, repository: repository) }

  it "zips every attached file under its relative path" do
    panel = PreviewPanel::Service.open!(
      chat_session: chat_session,
      title: "Widget preview",
      files: { "index.html" => "<h1>hi</h1>", "css/app.css" => "body { color: red; }" }
    )

    zip_bytes = described_class.new(panel.current_version).call

    Zip::File.open_buffer(zip_bytes) do |zip|
      expect(zip.map(&:name)).to contain_exactly("index.html", "css/app.css")
      expect(zip.read("index.html")).to eq("<h1>hi</h1>")
      expect(zip.read("css/app.css")).to eq("body { color: red; }")
    end
  end

  it "produces an empty archive for a version with no files" do
    panel = PreviewPanel::Service.open!(chat_session: chat_session, title: "Widget preview", files: {})

    zip_bytes = described_class.new(panel.current_version).call

    Zip::File.open_buffer(zip_bytes) do |zip|
      expect(zip.to_a).to be_empty
    end
  end
end
