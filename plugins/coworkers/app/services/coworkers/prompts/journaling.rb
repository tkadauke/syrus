module Coworkers
  module Prompts
    class Journaling < ScheduledTasks::SystemSchedules::Definition
      SUPERSEDED_FORMAT = "~~original text~~ (superseded YYYY-MM-DD by <reference>: <reason>)".freeze
      FAILURE_RETRY_DELAY = 1.hour
      NIGHTLY_RETRY_LIMIT = 3

      def catch_up_due?(task:, now:)
        return false unless retry_allowed?(task, now: now)

        first_target = Coworkers::SystemSchedules.target_dates(task, now: now).first
        return false unless first_target

        latest_tick = latest_scheduled_tick(task, now: now)
        return false unless latest_tick

        zone = ActiveSupport::TimeZone[task.schedule_timezone] || ActiveSupport::TimeZone["UTC"]
        first_target <= latest_tick.in_time_zone(zone).to_date - 1
      end

      def failure_date(task:, now:)
        Coworkers::SystemSchedules.target_dates(task, now: now).first
      end

      def failure_recorded(task:, date:, reason:)
        Coworkers::JournalingFailureAlert.call(task:, date:, reason:)
      end

      def overdue?(task:, now:)
        first_target = Coworkers::SystemSchedules.target_dates(task, now: now).first
        return false unless first_target

        zone = ActiveSupport::TimeZone[task.schedule_timezone] || ActiveSupport::TimeZone["UTC"]
        first_target < now.in_time_zone(zone).to_date - 1
      end

      def attention_required?(task:, now:)
        overdue?(task:, now:) ||
          (task.last_system_result == "failed" &&
            task.consecutive_failure_count >= Coworkers::JournalingFailureAlert::FAILURE_THRESHOLD)
      end

      def prompt(task:, target_date:)
        coworker = Coworkers::Coworker.find(task.coworker_id)
        material = Coworkers::JournalingActivity.new(coworker:, date: target_date).material
        Coworkers::PromptProtocol.wrap(<<~PROMPT)
          You are performing your private nightly journaling for #{target_date.iso8601}. Work only on that date.
          This run is silent on success. Do not message your owner and do not create or trigger schedules.

          Organize durable facts from memory/daily/#{target_date.iso8601}.md and the material below into memory/people/, memory/repos/,
          and memory/banks/. Merge duplicates and resolve contradictions while keeping files concise. Delete content when the owner
          has asked you to forget it; otherwise preserve still-useful history and replace or mark superseded lines as appropriate.
          Mark entries that are no longer current exactly as:
          `#{SUPERSEDED_FORMAT}`
          Preserve the original text, date, replacement reference, and reason. Tidy only coworker-owned workspace paths; move or mark
          mis-filed notes when they remain useful. For this consistency pass, you may edit SOUL.md, USER.md, and AGENTS.md: compare
          the `## Owner rules` section in USER.md with all three identity files and your own schedule prompts, replace or remove
          contradictions, and update conflicting schedules through the coworker schedule tool. Owner rules win.

          Write or update memory/diary/#{target_date.iso8601}.md idempotently. In your own first-person voice, chronicle experiences,
          decisions and their reasons, important discussions, lessons, and open commitments. Link relevant chats and Jobs using canonical
          CHAT-<id> and JOB-<id> references. Do not include secrets or long transcript excerpts.

          ## Material for #{target_date.iso8601}

          #{material}
        PROMPT
      end

      private

      def retry_allowed?(task, now:)
        failure = Array(task.system_result_history).reverse.find { |entry| entry["result"] == "failed" }
        recorded_at = failure && Time.iso8601(failure["recorded_at"].to_s)
        return true unless recorded_at
        return false if task.consecutive_failure_count.positive? &&
          (task.consecutive_failure_count % NIGHTLY_RETRY_LIMIT).zero?

        recorded_at <= now - FAILURE_RETRY_DELAY
      rescue ArgumentError
        true
      end

      def latest_scheduled_tick(task, now:)
        cursor = now - 2.days
        latest = nil
        loop do
          candidate = ScheduledTasks::Schedules::RecurringSchedule.next_fire_at(
            task.schedule_expression, timezone: task.schedule_timezone, from: cursor
          )
          break if candidate.nil? || candidate > now

          latest = candidate
          cursor = candidate
        end
        latest
      end
    end
  end
end
