module Ios
  module Simulator
    # Structured failures every driver raises, so callers branch on a class
    # (and a stable `code`) instead of parsing tool output.
    class Error < StandardError
      attr_reader :details

      def initialize(message = nil, **details)
        @details = details.compact
        super(message || self.class.name.demodulize)
      end

      def code = self.class::CODE
    end

    class ToolMissing < Error
      CODE = "tool_missing".freeze
    end

    class DeviceNotBooted < Error
      CODE = "device_not_booted".freeze
    end

    class CompanionNotRunning < Error
      CODE = "idb_companion_not_running".freeze
    end

    class CommandTimeout < Error
      CODE = "timeout".freeze
    end

    class OutputTooLarge < Error
      CODE = "output_too_large".freeze
    end

    class CommandFailed < Error
      CODE = "command_failed".freeze
    end

    class UnsupportedOperation < Error
      CODE = "unsupported".freeze
    end

    class InvalidOutput < Error
      CODE = "invalid_output".freeze
    end

    class InvalidConfiguration < Error
      CODE = "invalid_configuration".freeze
    end

    class DeviceNotFound < Error
      CODE = "device_not_found".freeze
    end

    # The agent's input event is malformed (bad coordinates, missing text, ...).
    class InvalidInputEvent < Error
      CODE = "invalid_input_event".freeze
    end

    # A well-formed event the simulator cannot perform (unknown type, volume
    # buttons that idb does not expose).
    class UnsupportedInputEvent < Error
      CODE = "unsupported_input_event".freeze
    end

    # A ref from an earlier snapshot that is no longer valid: the screen
    # changed, input was delivered, or a newer snapshot replaced it.
    class StaleRef < Error
      CODE = "stale_ref".freeze
    end

    class BuildFailed < Error
      CODE = "build_failed".freeze
    end
  end
end
