module RuntimeRelay
  # Server side of source delivery: "make this session's source available on
  # worker W and give me a local path". Provider-neutral and exposed to plugins
  # as Syrus::Host::RuntimeSourceDelivery.
  #
  # Flow (all over the existing worker-dialed relay RPC channel, so it is as
  # authenticated and TLS-protected as everything else and opens no inbound
  # port on the worker):
  #   1. Scan the working tree (SourceTree) and compute its fingerprint.
  #   2. `status`: the worker reports the fingerprint of the tree it holds and
  #      the digests of the blobs it already has. Equal fingerprint: done.
  #   3. Ship only the blobs the worker lacks (content addressed, in bounded
  #      parts), then the manifest in bounded parts.
  #   4. `commit`: the worker re-derives the fingerprint from the manifest,
  #      verifies every file, assembles a staging tree and swaps it in.
  #
  # Incremental updates fall out of the content addressing: a one-file edit
  # sends one blob plus the manifest. The first delivery sends the whole tree
  # (cost: up to SourceTree::MAX_TOTAL_BYTES base64-encoded, in
  # SourceStore::MAX_PART_BYTES RPCs). The manifest is always re-sent in full.
  class SourceDelivery
    class Error < RuntimeRelay::Error
      CODE = "source_delivery_error".freeze
    end

    class SourceChanged < Error
      CODE = "source_changed_during_transfer".freeze
    end

    TooLarge = SourceTree::TooLarge
    Unreadable = SourceTree::Unreadable

    HANDLER_KEY = SourceHandler::HANDLER_KEY
    DEFAULT_DEADLINE = 300
    CALL_DEADLINE = 60
    MANIFEST_PART_BYTES = 160 * 1024

    Result = Data.define(:local_path, :fingerprint, :files, :bytes, :sent_blobs, :sent_bytes, :unchanged) do
      def to_h = super.stringify_keys
    end

    class << self
      # Ensures the working tree at `workspace_path` is on `worker_key` and
      # returns a Result whose `local_path` is the worker-local directory.
      def ensure!(worker_key:, session:, workspace_path:, deadline: DEFAULT_DEADLINE, relay: nil, tree: nil)
        new(worker_key: worker_key, session: session, deadline: deadline, relay: relay).ensure!(workspace_path, tree: tree)
      end

      # Removes the session's worker-local source and DerivedData. Returns
      # false (never raises) when the worker cannot be reached.
      def release!(worker_key:, session:, relay: nil)
        new(worker_key: worker_key, session: session, deadline: CALL_DEADLINE, relay: relay).call("cleanup", {})
        true
      rescue RuntimeRelay::Error => e
        Rails.logger.warn("[RuntimeRelay::SourceDelivery] release #{session} on #{worker_key}: #{e.class}: #{e.message}")
        false
      end
    end

    # Asks the worker to drop source for sessions this server no longer
    # considers active on it (orphans of a crash or a vanished session).
    def self.sweep!(worker_key:, relay: nil)
      delivery = new(worker_key: worker_key, session: "sweep", deadline: CALL_DEADLINE, relay: relay)
      marker = delivery.call("sweep_marker", {}, session: "sweep").slice("cutoff", "generation", "incarnation")
      live = RuntimeSession.active.select { |record| record.relay_worker_key == worker_key.to_s }.map { |record| record.id.to_s }
      delivery.call("sweep", marker.merge("live" => live), session: "sweep")
    rescue RuntimeRelay::Error => e
      Rails.logger.warn("[RuntimeRelay::SourceDelivery] sweep on #{worker_key}: #{e.class}: #{e.message}")
      nil
    end

    def initialize(worker_key:, session:, deadline: DEFAULT_DEADLINE, relay: nil, clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) })
      @worker_key = worker_key.to_s
      @session = session.to_s
      @relay = relay || RuntimeRelay.for_worker(@worker_key)
      @clock = clock
      @deadline_at = clock.call + deadline.to_f
    end

    def ensure!(workspace_path, tree: nil)
      tree ||= SourceTree.build(workspace_path)
      status = call("status", {})
      if status["fingerprint"] == tree.fingerprint
        return Result.new(local_path: status.fetch("local_path"), fingerprint: tree.fingerprint, files: tree.entries.size,
          bytes: tree.total_bytes, sent_blobs: 0, sent_bytes: 0, unchanged: true)
      end

      have = Array(status["shas"]).to_set
      partials = status.fetch("partials", {})
      sent_blobs = 0
      sent_bytes = 0
      tree.entries.reject { |entry| have.include?(entry.sha256) }.uniq(&:sha256).each do |entry|
        sent_bytes += send_blob(tree, entry, offset: Integer(partials.fetch(entry.sha256, 0)))
        sent_blobs += 1
      end

      committed = commit(tree)
      Result.new(local_path: committed.fetch("local_path"), fingerprint: committed.fetch("fingerprint"), files: tree.entries.size,
        bytes: tree.total_bytes, sent_blobs: sent_blobs, sent_bytes: sent_bytes, unchanged: false)
    end

    def call(method, params, session: @session)
      remaining = @deadline_at - @clock.call
      raise RuntimeRelay::DeadlineExceeded, "source delivery to worker #{@worker_key} exceeded its deadline" unless remaining.positive?

      @relay.call(HANDLER_KEY, method, params, session: session, deadline: [ remaining, CALL_DEADLINE ].min)
    end

    private

    def send_blob(tree, entry, offset: 0)
      digest = Digest::SHA256.new
      sent = 0
      tree.open_file(entry.path) do |file|
        remaining_prefix = offset
        while remaining_prefix.positive?
          chunk = file.read([ remaining_prefix, SourceStore::MAX_PART_BYTES ].min)
          raise SourceChanged, "#{entry.path} changed while it was being sent; retry" unless chunk

          digest << chunk
          remaining_prefix -= chunk.bytesize
        end
        loop do
          chunk = file.read(SourceStore::MAX_PART_BYTES) || ""
          digest << chunk
          final = chunk.bytesize < SourceStore::MAX_PART_BYTES || offset + chunk.bytesize >= entry.size
          call("put_part", { sha256: entry.sha256, offset: offset, data: Base64.strict_encode64(chunk), final: final })
          offset += chunk.bytesize
          sent += chunk.bytesize
          break if final
        end
      end
      unless digest.hexdigest == entry.sha256 && offset == entry.size
        raise SourceChanged, "#{entry.path} changed while it was being sent; retry"
      end

      sent
    rescue SourceTree::UnsafePath
      raise SourceChanged, "#{entry.path} was replaced by a link or moved outside the workspace while it was being sent"
    rescue Errno::ENOENT
      raise SourceChanged, "#{entry.path} disappeared while it was being sent; retry"
    end

    def commit(tree)
      transfer = SecureRandom.hex(8)
      parts = manifest_parts(tree.entries.map(&:to_h))
      parts.each_with_index { |entries, seq| call("put_manifest_part", { transfer: transfer, seq: seq, entries: entries }) }
      call("commit", { transfer: transfer, parts: parts.size, head: tree.head, fingerprint: tree.fingerprint })
    end

    def manifest_parts(entries)
      return [ [] ] if entries.empty?

      parts = [ [] ]
      size = 0
      entries.each do |entry|
        bytes = JSON.generate(entry).bytesize + 1
        if size + bytes > MANIFEST_PART_BYTES && parts.last.any?
          parts << []
          size = 0
        end
        parts.last << entry
        size += bytes
      end
      parts
    end
  end
end
