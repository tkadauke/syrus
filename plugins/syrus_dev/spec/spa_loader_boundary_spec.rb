require "rails_helper"

RSpec.describe "Syrus Dev SPA loader boundary" do
  it "reads loader diagnostics only through the frontend host SDK" do
    path = "plugins/syrus_dev/app/frontend/routes/AdminSpaLoader.tsx"
    source = Rails.root.join(path).read

    guidance = "#{path} must read loader diagnostics from @app/pluginSdk and avoid core loader modules"
    expect(source).to match(/import\s*\{[^}]*\bspaLoaderDiagnostics\b[^}]*\}\s*from\s*["']@app\/pluginSdk["']/), guidance
    expect(source).not_to match(/chunkWarmup|startupDiagnostics|staleChunkRecovery/), guidance
  end
end
