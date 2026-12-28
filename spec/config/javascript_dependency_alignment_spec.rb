require "rails_helper"

RSpec.describe "JavaScript dependency alignment" do
  def dependencies(path)
    JSON.parse(Rails.root.join(path).read).fetch("dependencies")
  end

  it "keeps React Query aligned between the web and desktop applications" do
    expect(dependencies("desktop/package.json").fetch("@tanstack/react-query"))
      .to eq(dependencies("package.json").fetch("@tanstack/react-query"))
  end

  it "keeps the Shiki packages on one version" do
    shiki_versions = dependencies("package.json").values_at(
      "@shikijs/core",
      "@shikijs/engine-oniguruma",
      "@shikijs/langs"
    )

    expect(shiki_versions.uniq).to contain_exactly("^4.8.2")
  end
end
