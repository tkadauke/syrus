require "rails_helper"

RSpec.describe ChatFilePreview, ".viewer_kind for HTML" do
  it "flags .html and .htm text files as previewable without making them a rendered default" do
    expect(described_class.viewer_kind("<p>x</p>", path: "site/index.html", binary: false)).to eq("html")
    expect(described_class.viewer_kind("<p>x</p>", path: "a/b.HTM", binary: false)).to eq("html")
  end

  it "ignores binary content and other extensions" do
    expect(described_class.viewer_kind("\x00", path: "index.html", binary: true)).to be_nil
    expect(described_class.viewer_kind("x", path: "index.txt", binary: false)).to be_nil
  end

  it "does not let HTML through the binary inline-preview allowlist" do
    expect(described_class.inspect("<script>alert(1)</script>", path: "index.html")).to be_nil
  end
end
