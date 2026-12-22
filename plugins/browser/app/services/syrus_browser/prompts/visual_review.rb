module SyrusBrowser::Prompts
  # GitHub-sourced content trust boundary
  class VisualReview
    include Syrus::Host::GithubContentTrust

    FEEDBACK_KIND_LABELS = {
      chat_feedback: { context: "chat feedback",       history: "Chat feedback being addressed" },
      pr_comment:    { context: "PR comment feedback", history: "PR comments being addressed"   }
    }.freeze

    DESKTOP_VIEWPORT = { width: 1280, height: 800 }.freeze
    MOBILE_VIEWPORT = { width: 390, height: 844 }.freeze
    FULL_DIFF_CHARACTER_LIMIT = 40_000
    SUMMARIZED_DIFF_CHARACTER_LIMIT = 24_000
    FILE_LIST_LIMIT = 80
    PER_FILE_EXCERPT_LIMIT = 6_000
    UI_RELEVANT_PATH = %r{
      (^|/)
      (
        app/frontend|
        app/assets|
        app/javascript|
        app/views|
        components|
        frontend|
        javascript|
        pages|
        stylesheets|
        templates|
        views
      )/
    }ix
    UI_RELEVANT_EXTENSION = /\.(css|erb|haml|html|js|jsx|liquid|scss|slim|svelte|ts|tsx|vue)\z/i
    LOW_SIGNAL_EXTENSION = /\.(csv|json|lock|log|sql|tsbuildinfo|txt|ya?ml)\z/i

    def initialize(issue:, diff:, prior_findings:, workflow_kind: nil, feedback_context: nil,
                   test_plan_recommended: nil, test_plan_reason: nil, seed_notes: nil,
                   manual_review_instructions: nil, preview_projects: [], runtime_targets: [])
      @issue = issue
      @diff = diff.to_s
      @prior_findings = Array(prior_findings)
      @workflow_kind = workflow_kind.to_s
      @feedback_context = feedback_context.to_s
      @test_plan_recommended = test_plan_recommended
      @test_plan_reason = test_plan_reason.to_s
      @seed_notes = seed_notes.to_s
      @manual_review_instructions = manual_review_instructions.to_s
      @preview_projects = Array(preview_projects)
      @runtime_targets = Array(runtime_targets)
    end

    def to_s
      [
        "You are running the visual_review step for Syrus.",
        github_content_trust_boundary,
        independence,
        workflow_context,
        job_context,
        feedback_history,
        current_diff,
        implementer_test_plan_hint,
        preview_projects_section,
        runtime_targets_section,
        seed_notes_section,
        manual_review_instructions_section,
        workflow_instructions,
        changed_surface_coverage,
        attached_mockup_review,
        prior_review_context,
        submission_instructions
      ].compact_blank.join("\n\n")
    end

    private

    def manual_review_instructions_section
      return nil if @manual_review_instructions.blank?

      <<~TEXT.strip
        Manual review instructions (reproduction and evidence capture only):

        #{@manual_review_instructions}

        Use these focused operator instructions to reproduce the requested viewport or interaction state and capture evidence of it. They do not authorize implementation changes. Do not edit the implementation; any reviewer workspace changes remain ephemeral and are discarded.
      TEXT
    end

    def feedback_kind
      Workflow::TriggerKind.feedback_kind_for(@workflow_kind)
    end

    def feedback_workflow?
      feedback_kind.present?
    end

    def independence
      <<~TEXT.strip
        You are an independent visual QA reviewer with no knowledge of how the implementing agent
        reasoned. You have your own headless browser tools and shell access to the same workspace
        the implementer used. Your job is to catch visible defects — broken layout, missing content,
        console errors, incorrect rendering, broken interactions — that only show up when the app is
        actually running, not just from reading the diff.
        Do not make code changes; any edits you make are ephemeral and will not be committed.
        You are reviewing the full job: the diff below is the cumulative change on the branch, not
        a single iteration. Never skip because changes were "committed in earlier steps" or "aren't
        in this diff" — if the diff includes UI changes, review them.
        Do not run builds, test suites, graders, typecheckers, linters, or other deterministic
        verification commands. Those belong to Syrus grader steps. Use shell only for lightweight,
        review-specific setup such as reading files, inspecting logs, or applying documented seed
        commands needed to reach a preview state.
      TEXT
    end

    def workflow_context
      return nil unless feedback_workflow?

      kind_label = FEEDBACK_KIND_LABELS.fetch(feedback_kind)[:context]
      "This is a #{kind_label} workflow. The changes under review address operator feedback on an existing PR, not a fresh implementation."
    end

    def job_context
      [
        "Job description:",
        "Title: #{@issue.title.presence || '(No title provided.)'}",
        @issue.body.presence || "(No body provided.)"
      ].join("\n\n")
    end

    def feedback_history
      return nil unless feedback_workflow? && @feedback_context.present?

      label = FEEDBACK_KIND_LABELS.fetch(feedback_kind)[:history]
      "#{label}:\n\n#{@feedback_context}"
    end

    def current_diff
      [
        current_diff_label,
        "```diff",
        diff_context,
        "```"
      ].join("\n")
    end

    def current_diff_label
      return "Full job diff against the base branch (all implementation iterations combined):" unless oversized_diff?

      "Full job diff summary against the base branch (all implementation iterations combined; bounded for visual review prompt budget):"
    end

    def diff_context
      return "(No diff captured.)" if @diff.blank?
      return @diff unless oversized_diff?

      [
        "Full diff omitted because it is #{@diff.length} characters, above the #{FULL_DIFF_CHARACTER_LIMIT} character visual_review prompt budget.",
        "Changed files:",
        changed_file_lines,
        "",
        "UI-relevant diff excerpts:",
        summarized_diff_excerpt
      ].compact.join("\n")
    end

    def oversized_diff?
      @diff.length > FULL_DIFF_CHARACTER_LIMIT
    end

    def changed_file_lines
      files = changed_files
      return "(Could not identify changed files from diff headers.)" if files.empty?

      lines = files.first(FILE_LIST_LIMIT).map { |file| "- #{file}" }
      omitted = files.size - FILE_LIST_LIMIT
      lines << "- ... #{omitted} more files omitted" if omitted.positive?
      lines.join("\n")
    end

    def changed_files
      @changed_files ||= diff_file_sections.map(&:path).compact_blank.uniq
    end

    def summarized_diff_excerpt
      excerpts = diff_file_sections
        .sort_by { |section| section.ui_relevant? ? 0 : 1 }
        .filter_map(&:excerpt)

      return "(No compact diff excerpt available; rely on changed file names and inspect the workspace directly.)" if excerpts.empty?

      excerpt = +""
      excerpts.each do |candidate|
        remaining = SUMMARIZED_DIFF_CHARACTER_LIMIT - excerpt.length
        break if remaining <= 0

        excerpt << "\n" if excerpt.present?
        excerpt << candidate.first(remaining)
      end
      excerpt << "\n... additional diff hunks omitted for prompt budget" if excerpt.length >= SUMMARIZED_DIFF_CHARACTER_LIMIT
      excerpt
    end

    DiffFileSection = Data.define(:path, :lines) do
      def ui_relevant?
        path.to_s.match?(VisualReview::UI_RELEVANT_PATH) ||
          path.to_s.match?(VisualReview::UI_RELEVANT_EXTENSION)
      end

      def excerpt
        kept = lines.select do |line|
          line.start_with?("diff --git ", "@@ ", "+++ ", "--- ") ||
            ui_relevant? ||
            (line.start_with?("+", "-") && !path.to_s.match?(VisualReview::LOW_SIGNAL_EXTENSION))
        end
        return nil if kept.empty?

        text = kept.join("\n")
        text = "#{text.first(VisualReview::PER_FILE_EXCERPT_LIMIT)}\n... file excerpt omitted for prompt budget" if text.length > VisualReview::PER_FILE_EXCERPT_LIMIT
        text
      end
    end

    def diff_file_sections
      @diff_file_sections ||= begin
        sections = []
        current_path = nil
        current_lines = []

        @diff.each_line(chomp: true) do |line|
          if line.start_with?("diff --git ")
            sections << DiffFileSection.new(path: current_path, lines: current_lines) if current_lines.any?
            current_path = line[/\Ab\/(.+)\z/, 1] || line.split.last&.sub(/\Ab\//, "")
            current_lines = [ line ]
          else
            current_lines << line
          end
        end

        sections << DiffFileSection.new(path: current_path, lines: current_lines) if current_lines.any?
        sections
      end
    end

    def implementer_test_plan_hint
      return nil if @test_plan_recommended.nil? && @test_plan_reason.blank?

      recommendation =
        case @test_plan_recommended
        when true  then "recommended running visual review"
        when false then "did NOT recommend running visual review"
        else "gave no explicit recommendation"
        end

      <<~TEXT.strip
        The implementing agent #{recommendation} for this change#{@test_plan_reason.present? ? ", with this reasoning:" : "."}
        #{@test_plan_reason.presence}

        Treat this as a hint, not a directive — form your own independent judgment about whether
        this change is visually testable before deciding whether to launch a browser.
      TEXT
    end

    def seed_notes_section
      return nil if @seed_notes.blank?

      "Repository seed notes (from .syrus.yml visual_review.seed_notes), for reaching an authenticated or populated preview state:\n\n#{@seed_notes}"
    end

    def preview_projects_section
      return nil if @preview_projects.empty?

      lines = @preview_projects.map do |project|
        id = project["id"] || project[:id]
        label = project["label"] || project[:label]
        path = project["path"] || project[:path]
        owner = project["owner_config_path"] || project[:owner_config_path]
        "- project_id: #{id}; label: #{label}; path: #{path.presence || '(repository root)'}; config: #{owner.presence || '(auto-detected)'}"
      end

      [
        "Affected preview projects available to this visual review:",
        lines.join("\n"),
        preview_project_selection_instruction
      ].join("\n")
    end

    def runtime_targets_section
      return nil if @runtime_targets.empty?

      targets = @runtime_targets.map do |target|
        details = [
          "session_id=#{target['session_id']}",
          "provider=#{target['provider']}",
          "name=#{target['name']}",
          "capabilities=#{target['capabilities'].to_h.to_json}",
          target["launch"].present? ? "launch=#{target['launch'].to_json}" : nil,
          target["build"].present? ? "build=#{target['build'].to_json}" : nil,
          target["dimensions"].present? ? "dimensions=#{target['dimensions'].to_json}" : nil,
          target["review_notes"].present? ? "notes=#{target['review_notes']}" : nil,
          Array(target["captures"]).any? ? "capture expectations=#{Array(target['captures']).join('; ')}" : nil
        ].compact
        "- #{details.join(', ')}"
      end

      <<~TEXT.strip
        Runtime targets for this review:
        #{targets.join("\n")}

        Use only tools supported by each target's advertised capabilities.
        This review holds input control of the Runtime Sessions it started;
        you do not need to acquire a lease. If an operator takes control, your
        input is refused until they hand it back. Browser targets use the
        Playwright-backed semantic browser interactions; `runtime_input` is a
        compatibility adapter onto those same interactions. For cli_tui targets:
        inspect the semantic screen state, and use
        runtime_wait with a later generation or expected visible text instead
        of fixed sleeps. Drive meaningful states with runtime_input text, key,
        chord, mouse, and resize events as supported. Re-inspect after every
        interaction, capture labeled full-color screenshots with
        runtime_capture_artifact at the configured checkpoints. Your final submit_visual_review critique must identify the
        exercised states and evidence labels.
      TEXT
    end

    # A browser Runtime Session listed above already runs the app from this
    # checkout. Starting a second copy there breaks the first (the start
    # script rebuilds the assets it serves), so the reviewer is told the app is
    # up and start_preview hands back that running app.
    def preview_start_instruction
      if @runtime_targets.any? { |target| target["provider"] == "browser" }
        "use the app this review's Browser Runtime Session already started. Call `start_preview` to get " \
          "its URL: it returns the running app rather than starting another. Never start the app again " \
          "on a different port, and do not call `stop_preview` to reset it."
      else
        "call `start_preview` to boot the affected project preview."
      end
    end

    def preview_project_selection_instruction
      if @preview_projects.one?
        "Call `start_preview` without project_id to use this single affected project, or pass its project_id explicitly."
      else
        "Call `start_preview` once per project you need to inspect, passing the matching project_id each time. A bare `start_preview` is ambiguous for this change."
      end
    end

    def workflow_instructions
      return runtime_workflow_instructions if @runtime_targets.any? { |target| target["provider"] != "browser" }

      <<~TEXT.strip
        Work through these steps in order:

        1. Decide whether this change is visually observable in a running app at all (e.g. a UI,
           template, or asset change) versus purely backend/invisible (e.g. internal refactors, docs,
           tests, non-UI config). If it isn't visually testable, call `submit_visual_review` with
           verdict "skipped" and a short reason, and stop — do not start a preview.
        2. If it is visually testable, #{preview_start_instruction}
           If multiple affected preview projects are listed above, choose the relevant project_id
           for the area you are testing. If the documented seed data above doesn't cover the feature
           under test, you may run additional ad hoc seed commands yourself via your normal shell
           access to reach the state you need. For authenticated routes, use the seeded/demo login in
           this same MCP browser session before capturing evidence. Treat an unexpected auth redirect
           as a blocker unless the auth screen itself is the changed surface under review.
        3. Use your browser tools (navigate, snapshot, click, fill, hover, wait_for, resize, screenshot,
           evaluate, file_upload, drop, drag) to drive the running app against your own improvised test
           plan targeting what changed. Don't just load the homepage — exercise the actual feature. Use
           `hover` for `:hover`/`mouseenter`-triggered UI (tooltips, hover popups/cards, hover-revealed
           controls) that `click` cannot exercise — don't default to "skipped" just because the behavior
           only appears on hover.
           For UI changes inside long pages or lists, navigate to the most isolated route that renders the
           subject under review, such as a focused detail, component-preview, or catalog route, instead of
           capturing it in a long page. Include nearby context only when it is needed to judge the change.
           For click/fill/hover/single-element screenshots, call `browser_snapshot` first and copy the exact
           `element` text plus `ref` returned by that snapshot. Never invent refs, use CSS selectors as
           refs, pass an undefined target, or call click/fill/hover when the element is absent. If the element
           cannot be located, record that as a visual finding instead of repeatedly calling browser tools
           with missing arguments.
           For drag/drop-shaped features, pick the right tool for what's actually being dragged:
             - Native file drag-and-drop onto a drop zone (e.g. dragging a file so a `drop` event with
               populated `DataTransfer.files` fires): use `browser_drop` with the target element found via
               `browser_snapshot` and the absolute path(s) to drop — it synthesizes a real drag/drop via
               Playwright itself, dropping actual files backed by real bytes on disk. Only fall back to
               `browser_evaluate` (constructing a synthetic `File` + `DataTransfer` and dispatching
               `dragenter`/`dragover`/`drop` yourself, the same pattern the codebase's own RTL tests use via
               `fireEvent.drop(target, { dataTransfer: { files } })`) when the scenario needs something
               `browser_drop`'s paths/data model doesn't cover, such as inspecting an intermediate drag
               state or a custom `DataTransfer` configuration.
             - File-picker / `<input type="file">` attachment: `browser_file_upload` with the absolute
               path(s) to upload.
             - Non-file element-to-element dragging (list reordering, sliders, resizable panels):
               `browser_drag` between the start and end elements.
             - A scenario that's specifically about a literal OS-level drag of a file from the desktop
               file system into the browser (as opposed to the DOM `drop` event a page can be made to
               receive, which `browser_drop`/`browser_evaluate` both cover) is permanently unverifiable
               by any browser automation tool — it happens below the browser's event model. Call
               `submit_visual_review` with verdict "skipped" and say so plainly; do not spend retries hunting for a way around it.
           If browser automation itself appears unavailable or broken (for example click/fill/navigate
           repeatedly return tool errors despite valid snapshot refs, or the browser crashes), make at
           most two focused retries, read preview logs if useful, then call `submit_visual_review` with
           verdict "skipped" and explain the tooling blocker. Do not fall back to builds, tests, lint,
           typecheck, or direct code-only review as a substitute for visual inspection.
        4. By default, test the change at both a desktop viewport
           (#{viewport_label(DESKTOP_VIEWPORT)}) and a mobile viewport
           (#{viewport_label(MOBILE_VIEWPORT)}), capturing screenshots at each
           with `submit_visual_artifact(capture_current_browser: true, subject: ..., ...)` and titling them clearly
           (e.g. "Desktop — ..." / "Mobile — ..."). If your tool schema does not expose
           `capture_current_browser`, omit `image_path` and `image_base64`; the tool defaults to the
           same current-browser capture path. Use that path rather than copying Playwright temp files or
           launching another unauthenticated browser context, because it preserves the authenticated page URL, title, viewport,
           source, and capture timestamp as artifact provenance. You may skip one viewport when the issue/diff context makes it clearly
           irrelevant (a mobile-nav-only bug
           report, a component hidden below a desktop breakpoint, an admin-only desktop tool) — but if
           you skip a viewport, state why in your critique so it is an auditable judgment call, not a silent omission.
           Use a descriptive `type` such as `visual_review_desktop_navigation` when useful; Syrus associates
           screenshots with this review from trusted run and image provenance, not from an exact type name.
           Every `submit_visual_artifact` call must pass a structured `subject`: use
           `{type: "snapshot_ref", ref: "e12", snapshot_token: "..."}` with the token returned by the latest
           `browser_snapshot`; `{type: "css", selector: "[data-testid=...]"}`; or
           `{type: "semantic", role: "complementary", name: "..."}`. The tool uses
           it to scroll the subject into view and verify that it is visible before capture. A screenshot
           that does not show the subject of the Job is not evidence and must not be submitted.
           Switch viewports with `browser_emulate`: `preset: "iphone-15-pro"` for the mobile viewport
           (a real device profile: 393x852 at 3x, mobile + touch, iOS Safari user agent, and real
           safe-area insets of 59px top / 34px bottom, so layouts that depend on
           `env(safe-area-inset-*)` can be verified) and `preset: "desktop"` for the desktop viewport
           (fully resets all emulation, including insets). Pass `color_scheme: "dark"` for dark-mode
           checks and `reduced_motion: true` for reduced-motion checks; explicit fields override the
           preset. `browser_resize` stays available when you only need a plain width/height change.
           Each `browser_emulate` or `browser_resize` call fully re-applies the
           viewport, so there's no need to reset between calls; but a resize triggers a
           layout reflow, so re-run `browser_snapshot` after every resize to re-resolve the subject as well
           as before the next click/fill — never reuse refs captured at the previous viewport size.
        5. Capture "after" screenshots of what you tested with the image-artifact submit tool so an
           operator can see the subject at both desktop and mobile viewports unless you documented an
           allowed viewport exception above.
        6. Call `submit_visual_review` with your verdict and critique.
        7. Always call `stop_preview` before you finish, whether or not you started one.
      TEXT
    end

    def runtime_workflow_instructions
      <<~TEXT.strip
        Work through these steps in order:

        1. Decide whether the changed behavior is observable in one of the configured runtime targets. If it is not, call `submit_visual_review` with verdict `skipped` and explain why.
        2. Inspect the target with `runtime_inspect`. Use `runtime_wait` for startup, changed-screen, visible-text, and quiet-period synchronization instead of arbitrary sleeps.
        3. Interact with the target. This review already holds input control of the sessions it started, so do not acquire or release a lease. For browser targets, inspect stable refs and use the semantic click/fill/hover/keyboard/drag/drop/upload tools; `runtime_input` is only a compatibility alias and requires the same refs. For other providers, use `runtime_input` with an advertised event type.
        4. At each configured capture expectation, call `runtime_capture_artifact` with a concise `checkpoint_label`. Use `runtime_snapshot` for intermediate views that do not need to become labeled review evidence.
        5. Review every relevant target and configured dimension. Report concrete visible defects with verdict `needs_work`, or call `submit_visual_review` with verdict `approved` after the expected evidence has been captured. Use `skipped` only when the behavior cannot be exercised or the runtime is genuinely blocked.

        Do not edit implementation files or substitute builds, tests, lint, or code-only review for runtime inspection. Syrus owns session teardown on success, failure, retry, cancellation, and missing submission.
      TEXT
    end

    def viewport_label(viewport)
      "#{viewport[:width]}x#{viewport[:height]}"
    end

    def changed_surface_coverage
      <<~TEXT.strip
        Changed-surface coverage — this is a hard rule, not a suggestion:

        Before you decide on a verdict, identify the specific route, screen,
        or component state that the diff actually changed. If you cannot
        reach or populate that exact surface in this preview — a missing
        synced clone, missing seed data, a route that 404s or errors, auth
        you can't obtain, etc. — do not approve the change based on
        screenshots of a different, unrelated, or merely similar-looking page
        used as a proxy for it, even if that page shares a component or
        "looks close enough." A proxy page standing in for the real surface
        is only acceptable when the Job description or diff itself makes
        verifying that shared component through another page the intended
        target of this review (for example, the change IS the shared
        component and nothing in the diff points at one specific consuming
        page). Even then, state in your critique exactly why the proxy page
        is a faithful stand-in for the changed surface — don't just use one
        because the intended page was unavailable.

        When the intended surface is unreachable and no faithful proxy
        applies, do not approve:
        - Call `submit_visual_review` with verdict "skipped" when the blocker
          is tooling/environment — no synced clone, missing seed data,
          auth/session state you cannot obtain, preview infrastructure that
          isn't wired up for this route — rather than something the
          implementation itself should have provided.
        - Call `submit_visual_review` with verdict "needs_work" when the
          missing route, missing data, or broken preview setup is itself an
          implementation or preview-seeding defect the implementing agent
          should fix.
        In both cases, your critique must explicitly name (a) the intended
        surface you could not exercise, and (b) the fallback or proxy page
        you considered and rejected. Do not silently substitute a different
        page's screenshots and approve as if you had verified the real one.

        Auth/error walls are a common version of this failure. If you intend
        to review a non-auth surface such as `/credential_store` and your
        screenshots show `/session/new`, a sign-in page, a 404 page, or an
        application error instead, those screenshots are evidence of the
        blocker rather than evidence that the intended surface looks correct.
        Submit "skipped" for external tooling/auth/seed blockers, or
        "needs_work" when the redirect/error is an implementation or preview
        defect. Legitimate auth/session-screen work is different: if the
        changed surface is the sign-in, login, signup, or session page itself,
        review and approve that auth surface normally, even if the Job also
        mentions a post-login route or redirect.
      TEXT
    end

    def attached_mockup_review
      <<~TEXT.strip
        Attached mockups — if the Job includes an attached UI mockup (for example an HTML file or design image), review the implementation against it; if there is no attached mockup, ignore this section:
        - Render and inspect the mockup, including its important interactions, rather than merely reading its source.
        - Compare the running implementation directly against the mockup across relevant viewports and states.
        - Treat material unexplained differences in visual hierarchy, composition, styling, responsive behavior, or interaction as defects that should produce a "needs_work" verdict.
        - Follow explicit written Job requirements when they conflict with the mockup.
      TEXT
    end

    def prior_review_context
      return "Prior visual review findings: none." if @prior_findings.empty?

      [
        "Prior visual review findings:",
        @prior_findings.map { |finding| render_finding(finding) }.join("\n\n")
      ].join("\n\n")
    end

    def render_finding(finding)
      iteration = finding["iteration"] || finding[:iteration] || "unknown"
      verdict = finding["verdict"] || finding[:verdict] || "unknown"
      critique = finding["critique"] || finding[:critique] || "(No critique provided.)"

      "Iteration #{iteration} (#{verdict}):\n#{critique}"
    end

    def submission_instructions
      <<~TEXT.strip
        When finished, call the `submit_visual_review` MCP tool exposed by `syrus-mcp-sidecar` with the exact name shown in your tool list. Do not call bare `submit_visual_review` unless that exact bare name is available.
        - critique: concise Markdown describing concrete visual findings, a short note that you found no blocking issues, or the reason visual review doesn't apply.
        - verdict: "needs_work" when implementation changes are needed, "approved" when the change looks correct, "skipped" when the change isn't visually testable.
        - skip_reason: required with verdict "skipped": "environment_blocked" when the preview, auth, credentials, seed data or tooling blocked the review, "not_ui_relevant" when the change has no visual surface, otherwise "other".

        The verdict is recorded for future workflow control but is not acted on yet.

        Do not call `ReportFindings` or any other generic findings-reporting tool — this step is only complete once `submit_visual_review` has been called.
      TEXT
    end
  end
end
