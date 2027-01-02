import { selectionCommand, openJob } from "../selectedText"
import { actionLabel, ownerCommand as command } from "../chatTargets"
import type { Provider } from "../types"

export default {
  source: "server",
  commands: () => [
    command(65, "message", "pin", "focus", "direct"),
    command(66, "message", "unpin", "focus", "direct"),
    command(67, "message", "bookmark", "focus", "form"),
    command(68, "message", "branch", "focus", "form"),
    command(69, "message", "messageJob", "focus", "form"),
    command(75, "composer", "queue", "current", "form"),
    command(76, "composer", "schedule", "current", "form"),
    command(77, "composer", "editQueued", "explicit", "form"),
    command(78, "composer", "removeQueued", "explicit", "confirmation"),
    command(79, "composer", "addNote", "current", "form"),
    command(80, "composer", "editNote", "explicit", "form"),
    command(81, "composer", "reorder", "explicit", "picker"),
    command(82, "composer", "deleteNote", "explicit", "confirmation"),
    command(83, "composer", "answer", "explicit", "form"),
    command(84, "composer", "stopShell", "explicit", "confirmation"),
    selectionCommand(724, "selectionJob", actionLabel("selectionJob"), async (text, navigate, request) => openJob(text, navigate, request))
  ]
} satisfies Provider
