require "set"
require "socket"

module Mcp::Tools
  # In-process registry for background preview processes spawned via
  # PreviewProcessLauncher, keyed by an arbitrary caller-supplied identifier
  # (a workflow Run id for the start_preview MCP tool; a RuntimeSession's
  # workspace_ref for SyrusBrowser::RuntimeSessionProvider). Lives entirely
  # in sidecar process memory: one registry per step execution, automatically
  # cleared when the sidecar exits (via the at_exit hook registered in
  # Sidecar#run).
  module AgentPreviewRegistry
    MUTEX = Mutex.new
    private_constant :MUTEX

    @previews = {}  # key → { pid: Integer, port: Integer, spawned_process_id: Integer }
    @launch_mutexes = Hash.new { |hash, key| hash[key] = Mutex.new }
    @active_uses = Hash.new(0)
    @active_prefix_uses = Hash.new(0)
    @use_condition = ConditionVariable.new
    @reserved_ports = Set.new

    class << self
      def register(key:, pid:, port:, spawned_process_id: nil, cleanup: nil)
        MUTEX.synchronize do
          @previews[key] = {
            pid: pid, port: port, spawned_process_id: spawned_process_id, cleanup: cleanup
          }.compact
        end
      end

      def get(key)
        MUTEX.synchronize { @previews[key]&.slice(:pid, :port, :spawned_process_id) }
      end

      def synchronize_launch(key, &block)
        launch_mutex = MUTEX.synchronize { @launch_mutexes[key] }
        launch_mutex.synchronize(&block)
      end

      # Reserve a process-local preview port until the caller has spawned and
      # registered its server. This prevents simultaneous Runtime Sessions
      # from both observing the same default port as free before either child
      # has had a chance to bind it.
      def with_available_port(preferred)
        port = MUTEX.synchronize do
          candidate = Integer(preferred)
          candidate += 1 while @reserved_ports.include?(candidate) || port_in_use?(candidate)
          @reserved_ports << candidate
          candidate
        end
        yield port
      ensure
        MUTEX.synchronize { @reserved_ports.delete(port) } if port
      end

      def kill(key)
        preview = MUTEX.synchronize do
          @use_condition.wait(MUTEX) while key_in_use?(key)
          @previews.delete(key)
        end
        stop_preview(preview) if preview
      end

      def while_in_use(key, prefixes: [])
        MUTEX.synchronize do
          @active_uses[key] += 1
          prefixes.each { |prefix| @active_prefix_uses[prefix] += 1 }
        end
        yield
      ensure
        MUTEX.synchronize do
          @active_uses[key] -= 1
          @active_uses.delete(key) unless @active_uses[key].positive?
          prefixes.each do |prefix|
            @active_prefix_uses[prefix] -= 1
            @active_prefix_uses.delete(prefix) unless @active_prefix_uses[prefix].positive?
          end
          @use_condition.broadcast
        end
      end

      def kill_prefix(prefix)
        previews = MUTEX.synchronize do
          @use_condition.wait(MUTEX) while prefix_in_use?(prefix)
          matches = @previews.select { |key, _| key.to_s.start_with?(prefix.to_s) }
          matches.each_key { |key| @previews.delete(key) }
          matches.values
        end
        previews.each { |preview| stop_preview(preview) }
      end

      def kill_all
        previews = MUTEX.synchronize do
          @use_condition.wait(MUTEX) while @active_uses.any? || @active_prefix_uses.any?
          values = @previews.values
          @previews.clear
          values
        end
        previews.each { |preview| stop_preview(preview) }
      end

      def reset!
        MUTEX.synchronize do
          @previews.clear
          @launch_mutexes.clear
          @active_uses.clear
          @active_prefix_uses.clear
          @reserved_ports.clear
        end
      end

      private

      def port_in_use?(port)
        server = TCPServer.new("0.0.0.0", port)
        false
      rescue Errno::EADDRINUSE, Errno::EACCES
        true
      ensure
        server&.close
      end

      def key_in_use?(key)
        @active_uses[key].positive? || @active_prefix_uses.any? do |prefix, count|
          count.positive? && key.to_s.start_with?(prefix.to_s)
        end
      end

      def prefix_in_use?(prefix)
        prefix = prefix.to_s
        @active_uses.any? { |key, count| count.positive? && key.to_s.start_with?(prefix) } ||
          @active_prefix_uses.any? do |active_prefix, count|
            count.positive? && (active_prefix.to_s.start_with?(prefix) || prefix.start_with?(active_prefix.to_s))
          end
      end

      def cancel(preview)
        handle = managed_handle(preview)
        return unless handle

        handle.cancel!
        await_cancellation(handle)
      rescue ActiveRecord::RecordNotFound
        # The durable process record was already pruned.
      end

      def managed_handle(preview)
        return unless preview[:spawned_process_id]

        ProcessRunner::BackgroundHandle.find(preview[:spawned_process_id])
      end

      def await_cancellation(handle)
        handle.finalize(timeout: ProcessRunner::KILL_POLL_INTERVAL_SECONDS + ProcessRunner::TERM_GRACE_SECONDS + 1)
      end

      def stop_preview(preview)
        cancel(preview)
      ensure
        preview[:cleanup]&.call
      end
    end
  end
end
