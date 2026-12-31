import { describe, expect, it } from "vitest"
import { allToolPresentationEntries, isReadOnlyToolName, toolPresentationEntryFor } from "./toolPresentationRegistry"

describe("toolPresentationRegistry", () => {
  describe("registry lookup", () => {
    it("resolves a core MCP tool card with its renderer, owner, source type, and example fixtures", () => {
      const entry = toolPresentationEntryFor("list_jobs")

      expect(entry.toolName).toBe("list_jobs")
      expect(entry.ownerType).toBe("core")
      expect(entry.ownerName).toBe("core")
      expect(entry.sourceType).toBe("mcp_tool")
      expect(entry.renderer).not.toBeNull()
      expect(entry.readOnly).toBe(true)
      expect(entry.examples.length).toBeGreaterThan(0)
      expect(entry.examples).toContainEqual(expect.objectContaining({ label: "Two open Jobs" }))
    })

    it("discovers add_job_dependency catalog examples exported by its core card module", () => {
      const entry = toolPresentationEntryFor("add_job_dependency")

      expect(entry.ownerType).toBe("core")
      expect(entry.sourceType).toBe("mcp_tool")
      expect(entry.renderer?.toolName).toBe("add_job_dependency")
      expect(entry.examples.map((example) => example.id)).toEqual(
        expect.arrayContaining(["job_and_epic_dependencies", "validation_error", "empty_dependencies", "hold_requested"])
      )
    })

    it("resolves a plugin-owned MCP tool card (with its own example fixtures) without any core file naming that plugin", () => {
      const entry = toolPresentationEntryFor("browser_click")

      expect(entry.ownerType).toBe("plugin")
      expect(entry.ownerName).toBe("browser")
      expect(entry.sourceType).toBe("mcp_tool")
      expect(entry.renderer).not.toBeNull()
      expect(entry.examples.length).toBeGreaterThan(0)
      expect(entry.examples).toContainEqual(expect.objectContaining({ label: "Click a submit button" }))
    })

    it("honors an explicit read-only declaration for observational plugin tools", () => {
      const entry = toolPresentationEntryFor("show_pipeline")

      expect(entry.ownerType).toBe("plugin")
      expect(entry.ownerName).toBe("sdlc_pipeline")
      expect(entry.readOnly).toBe(true)
    })

    it("defaults examples to an empty array for a card that doesn't opt in", () => {
      const entry = toolPresentationEntryFor("Edit")
      expect(entry.examples).toEqual([])
    })

    it("registers visually reviewable force landing recheck states", () => {
      const entry = toolPresentationEntryFor("force_landing_recheck")

      expect(entry.examples.map((example) => example.id)).toEqual(
        expect.arrayContaining(["bulk_pending", "bulk_confirmed", "error_with_reason", "missing_input"])
      )
    })

    it("resolves a provider built-in tool with no MCP card", () => {
      const bash = toolPresentationEntryFor("Bash")
      expect(bash.ownerType).toBe("provider")
      expect(bash.sourceType).toBe("provider_builtin")
      expect(bash.renderer).toBeNull()
      expect(bash.readOnly).toBe(false)
      expect(bash.displayLabel).toBeTruthy()
      expect(bash.progressLabel).toBeTruthy()

      const read = toolPresentationEntryFor("Read")
      expect(read.sourceType).toBe("provider_builtin")
      expect(read.readOnly).toBe(true)
    })

    it("gives provider built-ins with no dedicated card renderer their own example fixtures, including a Codex-envelope variant", () => {
      const bash = toolPresentationEntryFor("Bash")
      expect(bash.examples.length).toBeGreaterThan(0)
      expect(bash.examples.some((example) => example.sourceType === "claude")).toBe(true)
      expect(bash.examples.some((example) => example.sourceType === "codex")).toBe(true)
      expect(bash.examples).toContainEqual(expect.objectContaining({ id: "running_multiline_command", resultSettled: false }))

      const read = toolPresentationEntryFor("Read")
      expect(read.examples.length).toBeGreaterThan(0)
    })

    it("classifies a Local Mode management tool distinctly, even with no registered card", () => {
      const reset = toolPresentationEntryFor("reset_workspace")
      expect(reset.sourceType).toBe("local_mode_tool")
      expect(reset.renderer).toBeNull()

      const openInLocalMode = toolPresentationEntryFor("open_in_local_mode")
      expect(openInLocalMode.sourceType).toBe("local_mode_tool")
      // Local Mode classification is additive: a tool with a registered card
      // keeps rendering through it.
      expect(openInLocalMode.renderer).not.toBeNull()

      const createCodingJob = toolPresentationEntryFor("create_coding_job")
      expect(createCodingJob.sourceType).toBe("local_mode_tool")
      expect(createCodingJob.renderer).not.toBeNull()

      const openInCodingMode = toolPresentationEntryFor("open_in_coding_mode")
      expect(openInCodingMode.sourceType).toBe("local_mode_tool")
      expect(openInCodingMode.renderer).not.toBeNull()
    })

    it("resolves a chat surface component by its synthetic identifier", () => {
      const proposal = toolPresentationEntryFor("proposal_card")
      expect(proposal.sourceType).toBe("chat_surface_component")
      expect(proposal.ownerType).toBe("core")
    })

    it("includes every discovered/registered entry in the full listing", () => {
      const names = allToolPresentationEntries().map((entry) => entry.toolName)
      expect(names).toContain("list_jobs")
      expect(names).toContain("browser_click")
      expect(names).toContain("Bash")
      expect(names).toContain("proposal_card")
      expect(names).toContain("complete_implement_step")
      expect(new Set(names).size).toBe(names.length)
    })
  })

  describe("alias resolution", () => {
    it("resolves Agent to the canonical Task entry", () => {
      const task = toolPresentationEntryFor("Task")
      const agent = toolPresentationEntryFor("Agent")

      expect(agent.toolName).toBe("Task")
      expect(agent).toEqual(task)
    })

    it("normalizes mcp__ and sidecar-prefixed raw names to the same canonical entry", () => {
      const direct = toolPresentationEntryFor("list_jobs")
      const mcpPrefixed = toolPresentationEntryFor("mcp__syrus-chat-sidecar__list_jobs")
      const sidecarPrefixed = toolPresentationEntryFor("syrus-chat-sidecar.list_jobs")

      expect(mcpPrefixed.toolName).toBe(direct.toolName)
      expect(sidecarPrefixed.toolName).toBe(direct.toolName)
    })

    describe("Claude and Codex built-in shell execution resolve to one canonical entry", () => {
      // Claude-shaped: a tool_use message with raw tool_name "Bash".
      const claudeToolUse = { toolName: "Bash", input: { command: "bin/rspec spec/models/job_spec.rb" } }
      // Codex-shaped (chat): CodexInvocation persists the shell tool_use with
      // raw tool_name "bash" (see plugins/codex_agent/app/services/codex_invocation.rb).
      const codexChatToolUse = { toolName: "bash", input: { command: "bin/rspec spec/models/job_spec.rb" } }
      // Codex-shaped (workflow Run transcript): CodexAgent::TranscriptEvents
      // emits the item type name "command_execution" as the tool_use name.
      const codexTranscriptToolUse = { toolName: "command_execution", input: { command: "bin/rspec spec/models/job_spec.rb" } }

      it("resolves the Codex chat raw name to the canonical Bash entry", () => {
        const canonical = toolPresentationEntryFor(claudeToolUse.toolName)
        const codex = toolPresentationEntryFor(codexChatToolUse.toolName)

        expect(codex.toolName).toBe(canonical.toolName)
        expect(codex).toEqual(canonical)
      })

      it("resolves the Codex transcript raw name to the canonical Bash entry", () => {
        const canonical = toolPresentationEntryFor(claudeToolUse.toolName)
        const codex = toolPresentationEntryFor(codexTranscriptToolUse.toolName)

        expect(codex.toolName).toBe(canonical.toolName)
        expect(codex).toEqual(canonical)
      })

      it("gives every raw name the same source type, ownership, and read-only classification", () => {
        for (const rawName of [claudeToolUse.toolName, codexChatToolUse.toolName, codexTranscriptToolUse.toolName]) {
          const entry = toolPresentationEntryFor(rawName)
          expect(entry.sourceType).toBe("provider_builtin")
          expect(entry.ownerType).toBe("provider")
          expect(entry.readOnly).toBe(false)
          expect(entry.renderer).toBeNull()
        }
      })

      it("produces the same display label, progress label, and argument summary for every raw name's tool-use payload", () => {
        for (const toolUse of [claudeToolUse, codexChatToolUse, codexTranscriptToolUse]) {
          const entry = toolPresentationEntryFor(toolUse.toolName)
          expect(entry.displayLabel).toBe("Bash")
          expect(entry.progressLabel).toBeTruthy()
          expect(entry.argumentSummary(toolUse.input)).toBe("bin/rspec spec/models/job_spec.rb")
        }
      })

      it("does not list the Codex aliases as their own top-level entries", () => {
        const names = allToolPresentationEntries().map((entry) => entry.toolName)
        expect(names).not.toContain("bash")
        expect(names).not.toContain("command_execution")
      })
    })
  })

  describe("plugin/core discovery", () => {
    it("discovers plugin cards purely by directory convention", () => {
      const entries = allToolPresentationEntries().filter((entry) => entry.ownerType === "plugin")
      const ownerNames = new Set(entries.map((entry) => entry.ownerName))

      expect(ownerNames).toContain("browser")
      expect(ownerNames).toContain("design_docs")
      expect(entries.every((entry) => entry.renderer !== null)).toBe(true)
    })

    it("discovers core cards under routes/chat/tool_cards", () => {
      const entries = allToolPresentationEntries().filter((entry) => entry.sourceType === "mcp_tool" && entry.ownerType === "core")
      expect(entries.length).toBeGreaterThan(0)
      expect(entries.every((entry) => entry.renderer !== null)).toBe(true)
    })
  })

  describe("example fixture discovery", () => {
    it("gives every discovered example a unique, non-empty id within its own tool", () => {
      for (const entry of allToolPresentationEntries()) {
        const ids = entry.examples.map((example) => example.id)
        for (const id of ids) expect(id).toBeTruthy()
        expect(new Set(ids).size).toBe(ids.length)
      }
    })

    it("resolves a usable result body for every discovered example, whether declared via resultBody or parsedResult", () => {
      for (const entry of allToolPresentationEntries()) {
        for (const example of entry.examples) {
          expect(example.resultBody !== undefined || example.parsedResult !== undefined).toBe(true)
        }
      }
    })

    it("collects examples across multiple plugins and core, not just one owner", () => {
      const ownersWithExamples = new Set(
        allToolPresentationEntries()
          .filter((entry) => entry.examples.length > 0)
          .map((entry) => `${entry.ownerType}:${entry.ownerName}`)
      )

      expect(ownersWithExamples.size).toBeGreaterThan(3)
      expect(ownersWithExamples).toContain("core:core")
      expect(ownersWithExamples).toContain("plugin:browser")
    })

    it("gives chat surface components their own representative fixture even though they never see a real tool_use/tool_result pair", () => {
      const proposal = toolPresentationEntryFor("proposal_card")
      expect(proposal.examples.length).toBeGreaterThan(0)

      const pendingAction = toolPresentationEntryFor("pending_action_card")
      expect(pendingAction.examples.length).toBeGreaterThan(0)
    })
  })

  describe("fallback behavior", () => {
    it("returns a usable fallback_only entry for a name nothing else registers", () => {
      const entry = toolPresentationEntryFor("totally_unknown_tool_xyz")

      expect(entry.sourceType).toBe("fallback_only")
      expect(entry.ownerType).toBe("core")
      expect(entry.renderer).toBeNull()
      expect(entry.displayLabel).toBeTruthy()
      expect(entry.progressLabel).toBeTruthy()
      expect(() => entry.argumentSummary({ foo: "bar" })).not.toThrow()
    })

    it("classifies an unrecognized list_/read_/search_/get_ prefixed tool as read-only by pattern", () => {
      expect(isReadOnlyToolName("get_something_new")).toBe(true)
      expect(isReadOnlyToolName("delete_something_new")).toBe(false)

      const entry = toolPresentationEntryFor("get_something_new")
      expect(entry.sourceType).toBe("fallback_only")
      expect(entry.readOnly).toBe(true)
    })
  })
})
