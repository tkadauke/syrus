module Syrus
  module Host
    module SystemAlert
      def self.build(**attributes)
        SystemAlerts::Alert.new(**attributes)
      end

      # Operator-facing relative phrase for alert copy, wrapped in a <time>
      # element that keeps the exact instant in `datetime`/`title`.
      # Past times read "for 2h 27m" (how long something has been so),
      # future times read "in 12 minutes". Returns an HTML-safe-by-construction
      # String; the phrase contains only digits, letters and spaces.
      def self.relative_time(time, now: Time.current)
        seconds = (time - now).to_f
        phrase = duration_phrase(seconds.abs)
        phrase = seconds.positive? ? "in #{phrase}" : "for #{phrase}"
        iso = ERB::Util.html_escape(time.utc.iso8601)
        "<time datetime=\"#{iso}\" title=\"#{iso}\">#{phrase}</time>"
      end

      def self.duration_phrase(seconds)
        total_minutes = (seconds / 60).round
        return "less than a minute" if total_minutes < 1
        return pluralize(total_minutes, "minute") if total_minutes < 60

        days, rem = total_minutes.divmod(1440)
        hours, minutes = rem.divmod(60)
        return "#{days}d #{hours}h" if days.positive?

        minutes.zero? ? "#{hours}h" : "#{hours}h #{minutes}m"
      end

      def self.pluralize(count, unit)
        "#{count} #{unit.pluralize(count)}"
      end
      private_class_method :pluralize
    end
  end
end
