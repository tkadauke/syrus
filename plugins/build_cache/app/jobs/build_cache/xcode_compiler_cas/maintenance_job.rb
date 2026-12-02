require "set"

module BuildCache
  module XcodeCompilerCas
    class MaintenanceJob < Syrus::Host::PluginJob
      queue_as :cleanup

      def perform(mode = "fan_out_prune", reason = nil, user_id = nil, request_id = nil)
        if mode.start_with?("fan_out_")
          fan_out(mode.delete_prefix("fan_out_"), reason, user_id, request_id)
        else
          maintain_local(mode, reason, user_id, request_id)
        end
      end

      private

      def fan_out(mode, reason, user_id, request_id)
        queues = live_resume_queues
        return maintain_local(mode, reason, user_id, request_id) if queues.empty? && macos_host?
        return { "dispatched_roots" => 0 } if queues.empty?

        queues.each do |queue|
          self.class.set(queue: queue).perform_later(mode, reason, user_id, request_id)
        end
      end

      def maintain_local(mode, reason, user_id, request_id)
        store = LocalStore.new(root: cache_root, retention_days: retention_days, max_bytes: max_bytes)
        return store.prune! if mode == "prune"
        raise ArgumentError, "unknown Xcode CAS maintenance mode" unless mode == "clear"

        result = store.clear!(reason: reason, audit: ->(payload) {
          Rails.logger.info("[BuildCache::XcodeCompilerCas] cleared local store #{payload.merge(user_id:, request_id:).to_json}")
        })
        result
      end

      def live_resume_queues
        mac_hostnames = mac_worker_hostnames
        SolidQueue::Process.where.not(last_heartbeat_at: nil).flat_map do |process|
          next [] unless mac_hostnames.include?(process.hostname.to_s)
          next [] unless process.last_heartbeat_at >= Syrus::Host::InstanceVersion::HEARTBEAT_STALE_THRESHOLD.ago

          Syrus::Host::InstanceVersion.queue_names(process.metadata&.dig("queues")).grep(/\Aresume-/)
        end.uniq
      rescue NameError, ActiveRecord::StatementInvalid
        []
      end

      def mac_worker_hostnames
        Syrus::Host::InstanceVersion.fresh.where(role: "worker").filter_map do |worker|
          os_values = Array(worker.capabilities.to_h["os"] || worker.capabilities.to_h[:os]).map(&:to_s)
          worker.hostname.to_s if os_values.include?("macos")
        end.to_set
      end

      def macos_host?
        RbConfig::CONFIG.fetch("host_os", RUBY_PLATFORM).match?(/darwin/i)
      end

      def cache_root
        ENV["SYRUS_XCODE_COMPILATION_CACHE_ROOT"].presence ||
          File.join(ENV.fetch("SYRUS_DATA_ROOT", "/var/lib/syrus"), "cache/xcode-compilation")
      end

      def retention_days = Integer(ENV.fetch("SYRUS_XCODE_COMPILATION_CACHE_RETENTION_DAYS", 21))
      def max_bytes = Integer(ENV.fetch("SYRUS_XCODE_COMPILATION_CACHE_MAX_BYTES", 20.gigabytes))
    end
  end
end
