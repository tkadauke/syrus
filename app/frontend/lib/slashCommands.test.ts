import { describe, expect, it } from "vitest"
import {
  filterSlashCommands,
  findSlashCommand,
  repoSkillCommands,
  slashCommandDescription,
  slashCommandPrompt,
  slashCommandSignature,
  slashCommands,
  type SlashCommand
} from "./slashCommands"

function promptFor(commandName: string, args = "") {
  const command: SlashCommand | undefined = slashCommands.find((item) => item.name === commandName)
  if (!command?.toPrompt) throw new Error(`Missing toPrompt for ${commandName}`)

  return command.toPrompt(args)
}

describe("slashCommands", () => {
  const reclassifiedSystemCommands = [
    "/jobs",
    "/job",
    "/epic",
    "/prs",
    "/issues",
    "/queue",
    "/spend",
    "/proposals",
    "/branch",
    "/pin",
    "/bookmark",
    "/discard",
    "/cancel",
    "/retry",
    "/review",
    "/approve",
    "/schedule",
    "/goal"
  ]

  it("registers /propose as a guided wizard skill command", () => {
    const match = findSlashCommand("/propose")

    expect(match?.command.kind).toBe("skill")
    expect(match?.command.description).toBe("slash_commands.propose")
    expect(match?.command.args).toEqual([])
    expect(match ? slashCommandSignature(match.command) : "missing").toBe("")
  })

  it("classifies direct client commands as system commands without prompts", () => {
    for (const commandName of reclassifiedSystemCommands) {
      const command = slashCommands.find((item) => item.name === commandName)
      expect(command?.kind).toBe("system")
      expect(command).not.toHaveProperty("toPrompt")
    }
  })

  it("registers /branch as a no-argument system command", () => {
    const match = findSlashCommand("/branch")

    expect(match?.command.kind).toBe("system")
    expect(match?.command.description).toBe("slash_commands.branch")
    expect(match?.command.args).toEqual([])
    expect(match ? slashCommandSignature(match.command) : "missing").toBe("")
  })

  it("registers /copy as a system command without args", () => {
    const match = findSlashCommand("/copy")

    expect(match?.command.kind).toBe("system")
    expect(match?.command.description).toBe("slash_commands.copy")
    expect(match?.command.args).toEqual([])
    expect(match ? slashCommandSignature(match.command) : "missing").toBe("")
  })

  it("registers /search as a system command with an optional query", () => {
    const match = findSlashCommand("/search deployment notes")

    expect(match?.command.kind).toBe("system")
    expect(match?.command.description).toBe("slash_commands.search")
    expect(match?.command.args).toEqual([{ name: "query", required: false }])
    expect(match?.argsText).toBe("deployment notes")
    expect(match ? slashCommandSignature(match.command) : "missing").toBe("[query]")
  })

  it("describes /pin from the current chat pinned state", () => {
    const match = findSlashCommand("/pin")

    expect(match?.command.kind).toBe("system")
    const t = (key: string) => ({ "slash_commands.pin": "Pin translated", "slash_commands.unpin": "Unpin translated" })[key] || key
    expect(match ? slashCommandDescription(match.command, { chat: { pinned: false } }, t) : "missing").toBe("Pin translated")
    expect(match ? slashCommandDescription(match.command, { chat: { pinned: true } }, t) : "missing").toBe("Unpin translated")
  })

  it("registers /queue as a no-argument system command", () => {
    const match = findSlashCommand("/queue")

    expect(match?.command.kind).toBe("system")
    expect(match?.command.description).toBe("slash_commands.queue")
    expect(match?.command.args).toEqual([])
    expect(match ? slashCommandSignature(match.command) : "missing").toBe("")
  })

  it("registers /spend as a no-argument system command", () => {
    const match = findSlashCommand("/spend")

    expect(match?.command.kind).toBe("system")
    expect(match?.command.description).toBe("slash_commands.spend")
    expect(match?.command.args).toEqual([])
    expect(match ? slashCommandSignature(match.command) : "missing").toBe("")
  })

  it("registers /share as a no-argument system command", () => {
    const match = findSlashCommand("/share")

    expect(match?.command.kind).toBe("system")
    expect(match?.command.description).toBe("slash_commands.share")
    expect(match?.command.args).toEqual([])
    expect(match ? slashCommandSignature(match.command) : "missing").toBe("")
  })

  it("registers /schedule with optional time and message args", () => {
    const match = findSlashCommand("/schedule 2h check the queue")

    expect(match?.command.kind).toBe("system")
    expect(match?.command.description).toBe("slash_commands.schedule")
    expect(match?.command.args).toEqual([
      { name: "time", required: false },
      { name: "message", required: false }
    ])
    expect(match?.argsText).toBe("2h check the queue")
    expect(match ? slashCommandSignature(match.command) : "missing").toBe("[time] [message]")
  })

  it("registers /goal as a first-class system command", () => {
    const match = findSlashCommand("/goal pause")

    expect(match?.command.kind).toBe("system")
    expect(match?.command.args).toEqual([{ name: "action/objective", required: false }])
    expect(match?.argsText).toBe("pause")
    expect(match ? slashCommandSignature(match.command) : "missing").toBe("[action/objective]")
  })

  it("registers /loop as a first-class system command", () => {
    const match = findSlashCommand("/loop 5m check CI")

    expect(match?.command.kind).toBe("system")
    expect(match?.command.args).toEqual([{ name: "interval/action/prompt", required: false }])
    expect(match?.argsText).toBe("5m check CI")
  })

  it("keeps agent-backed commands as skill commands", () => {
    for (const commandName of ["/propose", "/feedback"]) {
      expect(slashCommands.find((item) => item.name === commandName)?.kind).toBe("skill")
    }
  })

  it("transforms /propose into the Job proposal wizard prompt", () => {
    const prompt = slashCommandPrompt("/propose")

    expect(prompt).toContain("Start the guided Job proposal wizard.")
    expect(prompt).toContain("Job title")
    expect(prompt).toContain("Job description")
    expect(prompt).toContain("Optional Epic")
    expect(prompt).toContain("call the propose_job tool")
  })

  it("keeps proposal commands for ordinary chats", () => {
    const context = { chat: {} }

    expect(filterSlashCommands("", context).map((command) => command.name)).toEqual(expect.arrayContaining(["/proposals", "/discard", "/feedback", "/propose"]))
    expect(findSlashCommand("/propose", context)?.command.name).toBe("/propose")
    expect(slashCommandPrompt("/propose", context)).toContain("call the propose_job tool")
  })

  it("preserves optional context after /propose", () => {
    const prompt = slashCommandPrompt("/propose payments cleanup")

    expect(prompt).toContain("initial context")
    expect(prompt).toContain("payments cleanup")
  })

  it("leaves other skill commands unchanged", () => {
    expect(slashCommandPrompt("hello")).toBe("hello")
  })

  it("registers /job with an optional id arg", () => {
    const match = findSlashCommand("/job")

    expect(match?.command.kind).toBe("system")
    expect(match?.command.args).toEqual([{ name: "id", required: false }])
    expect(match ? slashCommandSignature(match.command) : "missing").toBe("[id]")
  })

  it("registers /epic with an optional id arg", () => {
    const match = findSlashCommand("/epic")

    expect(match?.command.kind).toBe("system")
    expect(match?.command.args).toEqual([{ name: "id", required: false }])
    expect(match ? slashCommandSignature(match.command) : "missing").toBe("[id]")
  })

  it("registers /cancel with an optional id arg and requiresConfirmation", () => {
    const match = findSlashCommand("/cancel")

    expect(match?.command.kind).toBe("system")
    expect(match?.command.args).toEqual([{ name: "id", required: false }])
    expect(match?.command.requiresConfirmation).toBe(true)
    expect(match ? slashCommandSignature(match.command) : "missing").toBe("[id]")
  })

  it("registers /retry with an optional id arg and requiresConfirmation", () => {
    const match = findSlashCommand("/retry")

    expect(match?.command.kind).toBe("system")
    expect(match?.command.args).toEqual([{ name: "id", required: false }])
    expect(match?.command.requiresConfirmation).toBe(true)
    expect(match ? slashCommandSignature(match.command) : "missing").toBe("[id]")
  })

  it("registers /feedback with an optional id arg and requiresConfirmation", () => {
    const match = findSlashCommand("/feedback")

    expect(match?.command.kind).toBe("skill")
    expect(match?.command.args).toEqual([{ name: "id", required: false }])
    expect(match?.command.requiresConfirmation).toBe(true)
    expect(match ? slashCommandSignature(match.command) : "missing").toBe("[id]")
  })

  it("registers /review as a system command with an optional id arg", () => {
    const match = findSlashCommand("/review")

    expect(match?.command.kind).toBe("system")
    expect(match?.command.args).toEqual([{ name: "id", required: false }])
    expect(match?.command.requiresConfirmation).toBeFalsy()
    expect(match?.command.description).toBe("slash_commands.review")
    expect(match ? slashCommandSignature(match.command) : "missing").toBe("[id]")
  })

  it("registers /approve with an optional id arg and requiresConfirmation", () => {
    const match = findSlashCommand("/approve")

    expect(match?.command.kind).toBe("system")
    expect(match?.command.args).toEqual([{ name: "id", required: false }])
    expect(match?.command.requiresConfirmation).toBe(true)
    expect(match?.command.description).toBe("slash_commands.approve")
    expect(match ? slashCommandSignature(match.command) : "missing").toBe("[id]")
  })

  it("registers /diff as a skill command with an optional id arg", () => {
    const match = findSlashCommand("/diff")

    expect(match?.command.kind).toBe("skill")
    expect(match?.command.description).toBe("slash_commands.diff")
    expect(match?.command.args).toEqual([{ name: "id", required: false }])
    expect(match ? slashCommandSignature(match.command) : "missing").toBe("[id]")
  })

  it("builds a direct get_job_diff prompt when an id is provided to /diff", () => {
    expect(slashCommandPrompt("/diff 42")).toContain("get_job_diff")
    expect(slashCommandPrompt("/diff 42")).toContain("42")
    expect(slashCommandPrompt("/diff JOB-123")).toContain("JOB-123")
    expect(slashCommandPrompt("/diff job-7")).toContain("job-7")
  })

  it("builds an ask-first prompt when /diff is used without an id", () => {
    const prompt = slashCommandPrompt("/diff")

    expect(prompt).toContain("get_job_diff")
    expect(prompt).toContain("Ask the operator")
  })

  it("registers /remind as a skill command with an optional message arg", () => {
    const match = findSlashCommand("/remind")

    expect(match?.command.kind).toBe("skill")
    expect(match?.command.description).toBe("slash_commands.remind")
    expect(match?.command.args).toEqual([{ name: "message", required: false }])
    expect(match ? slashCommandSignature(match.command) : "missing").toBe("[message]")
  })

  it("transforms /remind without args into a prompt ending with a period", () => {
    const prompt = slashCommandPrompt("/remind")

    expect(prompt).toContain("The operator wants to set a reminder.")
    expect(prompt).toContain("schedule_wakeup MCP tool")
    expect(prompt).toContain("Confirm the wakeup time")
  })

  it("includes the message in the /remind prompt when provided", () => {
    const prompt = slashCommandPrompt("/remind tomorrow at 9am standup")

    expect(prompt).toContain("The operator wants to set a reminder: tomorrow at 9am standup")
    expect(prompt).toContain("schedule_wakeup MCP tool")
  })

  describe("repository skill commands", () => {
    const skills = [
      { name: "investigate", description: "Investigate something.", parameters: [{ key: "question", required: true }] },
      { name: "audit", description: "Audit repo-local instructions.", parameters: [] }
    ]

    it("builds one slash command per resolved skill, sent as raw text with no confirmation", () => {
      const commands = repoSkillCommands(skills)

      expect(commands.map((command) => command.name)).toEqual(["/investigate", "/audit"])
      const investigate = commands[0]
      expect(investigate.kind).toBe("repo_skill")
      expect(investigate.args).toEqual([{ name: "question", required: true }])
      expect(investigate.requiresConfirmation).toBeUndefined()
      expect(investigate.toPrompt).toBeUndefined()
    })

    it("is not transformed by slashCommandPrompt — it executes immediately with the raw text", () => {
      const context = { dynamicCommands: repoSkillCommands(skills) }
      const text = '/investigate question="why is CI red?"'

      expect(slashCommandPrompt(text, context)).toBe(text)
    })

    it("is discoverable via findSlashCommand and the autocomplete filter once resolved for this chat's repository", () => {
      const context = { dynamicCommands: repoSkillCommands(skills) }

      expect(findSlashCommand("/investigate question=foo", context)?.command.kind).toBe("repo_skill")
      expect(filterSlashCommands("audit", context).map((command) => command.name)).toContain("/audit")
    })

    it("is not resolvable at all before the repository's skill list has loaded (no dynamicCommands)", () => {
      expect(findSlashCommand("/investigate question=foo")).toBeNull()
    })

    it("does not let a repo-local skill name shadow an existing system/canned-prompt command", () => {
      const context = {
        dynamicCommands: repoSkillCommands([{ name: "propose", description: "A repo skill named the same as the built-in wizard.", parameters: [] }])
      }

      expect(findSlashCommand("/propose", context)?.command.kind).toBe("skill")
    })
  })
})
