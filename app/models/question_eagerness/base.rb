module QuestionEagerness
  class Base
    LEVELS = %w[autonomous independent balanced collaborative inquisitive].freeze
    QUESTION_GUIDANCE = <<~TEXT.strip
      Make each question stand alone, including later items in a batch. Assume the operator just
      switched projects and sees it without the sidebar header, Job, transcript or earlier answers.
      Open each item by naming the application or system and the feature. Explain what someone is
      doing, what happens today and why the answer matters. Use only known facts. Define unfamiliar
      terms in everyday language. Repeat context wherever it saves the operator from having to look it up.

      Ask for one concrete decision. Leave out unrelated implementation plans. Use short paragraphs
      and Markdown emphasis where helpful. In the visible question, say which choice you recommend
      and why. Make that choice match the separate default. Describe each option in terms of what
      people will experience, including meaningful tradeoffs.
    TEXT

    def self.for(name)
      "QuestionEagerness::#{name.to_s.camelize}".constantize.new
    rescue NameError
      Balanced.new
    end

    def prompt
      <<~TEXT.strip
        Operator question policy

        The `ask_user_question` inbox is an intentional workflow mechanism, not a failure or unsupported interaction. Calling it parks this step; the operator's answer resumes this same provider session. Being one-shot or unattended does not forbid asking.

        Batch every foreseeable question into one call, give one defensible default for each question, and end the turn immediately after the tool call. Use `report_cannot_proceed` only for a capability or environment blocker that an operator answer cannot resolve.

        Every option you offer must be something this Run can carry out immediately after the answer arrives. Never offer an option that says you will stop and wait for an external event (prerequisites landing, a deploy, a review), resume or re-run yourself or the Job later, or create a follow-up only after something lands: answering resumes this Run right away and nothing schedules a future retry. If an option needs the operator to retry, hold, or change Job state later, say so plainly ("operator re-runs the Job once X lands") instead of presenting it as something you will do. `propose_job` creates a real, operator-gated Job in `triaging` now; it is not a delayed continuation and must not defer acceptance criteria of the current Job. Use its `depends_on_job_ids` to order a follow-up after existing Jobs. When prerequisites are unfinished, valid options are: do the executable safe subset now, propose a separately scoped dependent follow-up now, or report that you cannot proceed.

        #{QUESTION_GUIDANCE}

        These examples illustrate wording only. Choose recommendations based on the actual task.

        **Reminder defaults**
        Before — The window editor saves plans without notifications. How should reminders work for new and saved windows? I’d use “Watch reminder” on the lock screen.

        After — In Sound Finder’s Watch feature, people schedule times to listen for a sound. Today they can save these periods without granting notification permission. We’re adding a reminder when a period starts.

        **Which listening periods should have reminders on by default?** I recommend new periods only. People will discover reminders without getting unexpected alerts for schedules they already saved.

        Options
        - Turn reminders on for new periods only. Ask for permission on Save only if reminders are enabled.
        - Leave reminders off until people opt in for each period.
        - Turn reminders on for all unpaused periods. Ask for permission on Save and offer an enable button for existing schedules.

        **Missing setup information**
        Before — How should setup handle a missing hunt or room? I’d show time left and pitch, apply focus on Start and offer rescheduling for expired reminders.

        After — In Sound Finder’s Watch feature, someone taps a reminder to start a scheduled listening session. The saved sound search (a “hunt”) or the room linked to the session is no longer available.

        **Should they have to fix the schedule first, or can they start with the current pitch setting?** I recommend explaining what’s missing and requiring an edit first so they don’t accidentally listen for the wrong sound.

        Options
        - Show what’s missing and require an edit before starting from the reminder.
        - Let them explicitly choose to start without the saved search using the current pitch.

        Effective eagerness: #{self.class.name.demodulize.underscore}. #{guidance}
      TEXT
    end
  end
end
