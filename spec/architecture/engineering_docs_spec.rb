# frozen_string_literal: true

RSpec.describe "engineering documentation hierarchy" do
  let(:root) { Pathname.new(File.expand_path("../..", __dir__)) }
  let(:engineering_root) { root.join("docs/engineering") }
  let(:sections) { %w[architecture conventions decisions operations maps pitfalls] }
  let(:convention_guides) do
    %w[
      rails-and-services background-jobs-and-queues state-machines
      database-and-migrations testing frontend localization plugins
      prompts-and-tools cli-and-desktop documentation-policy deployment
    ]
  end
  let(:focused_guides) do
    {
      architecture: %w[
        domain-model-and-work-engine workflow-execution workspace-lifecycle
        scheduling-and-polling runtime-services-and-ui repository-content
        chat-and-sidecars plugins frontend system-reference runtime-reference
        work-unit-path-ownership
      ],
      operations: %w[deployment production-debugging workflow-recovery deployed-reference],
      maps: %w[
        core-domain-and-workflows repositories-and-integrations
        frontend-and-plugins tests queues-and-databases key-files-reference
      ],
      pitfalls: %w[
        workspace-and-execution queues-databases-and-polling
        documentation-and-plugin-boundaries
      ]
    }
  end

  it "provides an index for every engineering knowledge category" do
    expect(engineering_root.join("README.md")).to exist
    expect(sections).to all(satisfy { |section| engineering_root.join(section, "README.md").exist? })
  end

  it "routes every category from the top-level index" do
    index = engineering_root.join("README.md").read(encoding: "UTF-8")

    sections.each do |section|
      expect(index).to include("(#{section}/README.md)")
    end
  end

  it "routes every focused convention guide from the conventions index" do
    index = engineering_root.join("conventions/README.md").read(encoding: "UTF-8")

    convention_guides.each do |guide|
      expect(index).to include("(#{guide}.md)")
    end
  end

  it "routes every focused architecture, operations, map, and pitfall guide" do
    focused_guides.each do |section, guides|
      index = engineering_root.join(section.to_s, "README.md").read(encoding: "UTF-8")

      guides.each do |guide|
        expect(engineering_root.join(section.to_s, "#{guide}.md")).to exist
        expect(index).to include("(#{guide}.md)")
      end
    end
  end

  it "keeps ARCHITECTURE.md as the system overview and focused-doc router" do
    overview = root.join("ARCHITECTURE.md").read(encoding: "UTF-8").gsub(/\s+/, " ")

    expect(overview).to include("canonical system-wide overview")
    expect(overview).to include("Capability families group related extension points")
    expect(overview).to include("External plugins cross a separate supply-chain boundary")
    expect(overview).to include("Plugins consume core only through declared `Syrus::Host` APIs")
    expect(overview).to include("Coworker-authored execution environments form a separate runtime-image")
    expect(overview).to include("Short-lived control leases serialize input separately from build and lifecycle mutations")
    expect(overview).to include("Persisted chat loops repeat one focused prompt")
    expect(overview).to include("Sign-in providers are plugin contributions behind a host-owned authentication")
    expect(overview).to include("plugin models, mirrors, fixtures, and coverage live with their owning plugin")
    expect(overview).to include("a shared oracle protocol supports committed finite or sampled fixtures")
    expect(overview).to include("native iOS app")
    expect(overview).to include("Lean 4 packages specify selected WorkIntent")
    expect(overview).to include("`PollAllInputSourcesJob` fans out across")
    expect(overview).to include("policy-enforcing broker")
    expect(overview).to include("top-level API version is one cross-client contract")
    expect(overview).to include("Concurrent-writer models additionally bind to executable interleaving specs")
    expect(overview).to include("The optional Monitors plugin is a separate execution plane")
    expect(overview).to include("monitor runs do not create core Jobs, Workflows, Steps, or Runs")
    expect(overview).to include("plugins/monitors/docs/syrus_docs/monitors.md")
    focused_guides.keys.each do |section|
      expect(overview).to include("docs/engineering/#{section}/")
    end
  end

  it "keeps local Markdown links and anchors throughout engineering documentation resolvable" do
    documents = engineering_root.glob("**/*.md") +
      [root.join("ARCHITECTURE.md"), root.join("SECURITY.md")]

    failures = documents.flat_map do |document|
      markdown_links(document.read(encoding: "UTF-8")).filter_map do |target|
        next if target.match?(%r{\A[a-z][a-z0-9+.-]*:}i)

        path, fragment = target.split("#", 2)
        destination = path.empty? ? document : document.dirname.join(path)
        if !destination.exist?
          "#{document.relative_path_from(root)} -> #{target} (missing target)"
        elsif fragment && destination.extname == ".md" &&
            !markdown_anchors(destination.read(encoding: "UTF-8")).include?(fragment)
          "#{document.relative_path_from(root)} -> #{target} (missing anchor)"
        end
      end
    end

    expect(failures).to be_empty, "Missing local Markdown targets:\n#{failures.join("\n")}"
  end

  it "preserves the routed architecture topics that previously lived in deep references" do
    topics = {
      "architecture/domain-model-and-work-engine.md" => %w[WorkIntent WorkUnit access security],
      "architecture/workflow-execution.md" => %w[pipeline feedback rebase landing],
      "architecture/scheduling-and-polling.md" => %w[PollAllInputSourcesJob scheduled external stale],
      "architecture/runtime-services-and-ui.md" => %w[Terminal preview live Browser],
      "architecture/chat-and-sidecars.md" => %w[chat MCP sidecar external],
      "operations/deployment.md" => %w[deploy migration worker rollout],
      "operations/production-debugging.md" => %w[kubectl queue logs worker],
      "operations/workflow-recovery.md" => %w[retry resume Reconciler workspace]
    }

    topics.each do |relative_path, expected_topics|
      content = engineering_root.join(relative_path).read(encoding: "UTF-8")
      expected_topics.each { |topic| expect(content).to include(topic) }
    end
  end

  it "retains the complete deep-reference inventories behind hierarchy links" do
    inventories = {
      "architecture/system-reference.md" => ["## Domain model", "## Access control", "## Work engine", "## Failure recovery", "## Per-poller flow", "## Deployment topology"],
      "architecture/runtime-reference.md" => ["### Per-Workflow pipeline", "### Terminal feature", "### Scheduled tasks", "### Trigger kinds", "### Live UI"],
      "operations/deployed-reference.md" => ["## Testing on the deployed instance", "## Workflows", "## Debugging deployed environments via kubectl", "## Deploy target"],
      "maps/key-files-reference.md" => ["## Things that bit us", "## Key files at a glance"]
    }

    inventories.each do |relative_path, headings|
      content = engineering_root.join(relative_path).read(encoding: "UTF-8")
      headings.each do |heading|
        level = heading.split.first
        section = content.split(/^(?=#{level} )/).find { |text| text.start_with?(heading) }
        body = section.to_s.lines.drop(1).reject { |line| line.start_with?("#") }.join.strip
        expect(body).not_to be_empty, "#{relative_path} must document #{heading}"
      end
    end
  end

  it "keeps the legacy conventions reference as a concise compatibility pointer" do
    legacy = root.join(".claude/reference/conventions.md").read(encoding: "UTF-8")

    expect(legacy).to include("../../docs/engineering/conventions/README.md")
    expect(legacy.lines.length).to be <= 12
  end

  it "keeps superseded deep references as concise compatibility pointers" do
    pointers = {
      "architecture-details.md" => "../../docs/engineering/architecture/README.md",
      "deployed-operations.md" => "../../docs/engineering/operations/README.md",
      "gotchas-and-key-files.md" => "../../docs/engineering/maps/README.md"
    }

    pointers.each do |filename, target|
      legacy = root.join(".claude/reference", filename).read(encoding: "UTF-8")
      expect(legacy).to include(target)
      expect(legacy.lines.length).to be <= 12
    end
  end

  it "labels known historical sources and adapter-specific schema authority" do
    expect(root.join("docs/job-state-audit.md").read(encoding: "UTF-8")).to include("Historical snapshot")
    expect(root.join("docs/plans/complete/landing-merge-train.md").read(encoding: "UTF-8"))
      .to include("feature toggle described by this historical\nplan was removed")
    expect(root.join("db/schema.rb").read(encoding: "UTF-8"))
      .to include("MySQL schema authority is the migration history")
  end

  it "keeps repaired contracts aligned with their current authority" do
    runtime = engineering_root.join("architecture/runtime-reference.md").read(encoding: "UTF-8")
    workspace = engineering_root.join("architecture/workspace-lifecycle.md").read(encoding: "UTF-8")
    queues = engineering_root.join("conventions/background-jobs-and-queues.md").read(encoding: "UTF-8")
    migrations = engineering_root.join("conventions/database-and-migrations.md").read(encoding: "UTF-8")

    expect(runtime).not_to include("AppSetting.merge_train_enabled")
    expect(workspace).to include("OS-only placement requirement")
    expect(workspace).to include("separate capability contract")
    expect(workspace).to include("Do not put grader-target capability dimensions")
    expect(workspace).not_to include("Supported capability dimensions are `os`, `arch`")
    expect(queues).to include("deliberate inheritance from `ApplicationJob`")
    expect(migrations).to include("Historical migrations can contain `add_foreign_key`")
    expect(root.join("CLAUDE.md").read(encoding: "UTF-8").gsub(/\s+/, " ")).to include("separate capability contract")
  end

  def markdown_links(markdown)
    markdown.scan(/\[[^\]]+\]\(([^)]+)\)/).flatten
  end

  def markdown_anchors(markdown)
    counts = Hash.new(0)

    markdown.lines.filter_map do |line|
      heading = line[/\A\s{0,3}\#{1,6}\s+(.+?)\s*#*\s*\z/, 1]
      next unless heading

      slug = heading
        .gsub(/\[([^\]]+)\]\([^)]+\)/, "\\1")
        .gsub(/<[^>]+>/, "")
        .delete("`*_~")
        .downcase
        .gsub(/[^\p{Alnum}\p{Space}-]/, "")
        .strip
        .gsub(/\s+/, "-")
      duplicate = counts[slug]
      counts[slug] += 1
      duplicate.zero? ? slug : "#{slug}-#{duplicate}"
    end
  end
end
