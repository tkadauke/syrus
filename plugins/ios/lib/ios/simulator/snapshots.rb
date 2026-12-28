require "digest"
require "securerandom"
require_relative "errors"

module Ios
  module Simulator
    # Accessibility snapshots with stable refs, mirroring the browser provider's
    # SnapshotFreshness: a ref ("e12") is valid only for the snapshot that issued
    # it, and is invalidated when input is delivered, a newer snapshot replaces
    # it, or the screen's structure changes underneath it. Kept in the daemon,
    # beside the device; a daemon restart invalidates every ref (stale_ref).
    #
    # `generation` counts observed structural changes of the screen, so
    # `runtime_wait` can ask for "a screen newer than the one I saw".
    class Snapshots
      MAX_ELEMENTS = 400

      State = Struct.new(:token, :refs, :fingerprint, :generation, :changed_at, :scale, :revision, :observation)
      Observation = Data.define(:sequence, :fingerprint, :generation, :changed_at, :scale)

      def initialize
        @states = {}
        @lock = Mutex.new
      end

      # Structure-only digest: type, label, identifier, frame and enabled state.
      # Values are excluded so typing into a field does not read as a new screen.
      def self.fingerprint(elements)
        digest = Digest::SHA1.new
        walk(elements) do |e|
          frame = e.frame && e.frame.values_at(:x, :y, :width, :height).map { |v| v.to_f.round }
          digest << [ e.type, e.label, e.identifier, frame, e.enabled ].inspect << "\n"
        end
        digest.hexdigest
      end

      def self.walk(elements, &block)
        Array(elements).each do |e|
          block.call(e)
          walk(e.children, &block) if e.children
        end
      end

      # Builds a fresh snapshot of +elements+, replacing the previous one.
      # => [state, tree] where tree is the nested, ref-carrying element list,
      # or nil when a newer observation superseded +observed_at+.
      def record(key, elements, screen, now:, observed_at: nil)
        # The whole snapshot (revision, refs, token) is built under one lock hold
        # so concurrent records for a session can never share a revision, and a
        # ref ("s2e5") from an older snapshot can never alias the current one.
        @lock.synchronize do
          if observed_at
            state = @states[key]
            return unless state && state.observation == observed_at.sequence && state.fingerprint == observed_at.fingerprint
          else
            state, = track_locked(key, elements, now)
          end
          revision = (state.revision += 1)
          refs = {}
          counter = 0
          truncated = false
          render = lambda do |list|
            Array(list).filter_map do |e|
              if counter >= MAX_ELEMENTS
                truncated = true
                next
              end
              ref = "s#{revision}e#{counter += 1}"
              refs[ref] = { "frame" => e.frame, "label" => e.label, "type" => e.type }
              node = element_hash(e, screen).merge("ref" => ref)
              children = render.call(e.children)
              node["children"] = children unless children.empty?
              node
            end
          end
          tree = render.call(elements)
          state.token = "snapshot-#{revision}-#{SecureRandom.hex(6)}"
          state.refs = refs
          state.scale = screen.scale
          [ state, tree, { count: refs.size, truncated: truncated } ]
        end
      end

      # Notes a freshly read tree without issuing refs: a structural change
      # bumps the generation and drops the current refs.
      def track(key, elements, now:)
        @lock.synchronize { track_locked(key, elements, now).last }
      end

      def invalidate(key)
        @lock.synchronize do
          state = @states[key] or next
          state.token = nil
          state.refs = {}
        end
      end

      def scale(key) = @lock.synchronize { @states[key]&.scale }

      # => the frame (points) the ref was issued with.
      def frame_for(key, ref, token: nil, fingerprint: nil)
        @lock.synchronize do
          state = @states[key]
          if state.nil? || state.token.nil? || (fingerprint && fingerprint != state.fingerprint)
            raise StaleRef.new("ref #{ref} is stale: no current snapshot (the screen changed, input was sent, or the worker restarted); call runtime_inspect again", ref: ref)
          end
          if token.present? && token != state.token
            raise StaleRef.new("ref #{ref} belongs to an older snapshot; call runtime_inspect again", ref: ref)
          end

          entry = state.refs[ref] or raise StaleRef.new("unknown ref #{ref} in the current snapshot", ref: ref)
          entry["frame"] or raise InvalidInputEvent.new("element #{ref} has no frame to tap", ref: ref)
        end
      end

      def reset! = @lock.synchronize { @states.clear }

      private

      def track_locked(key, elements, now)
        state = (@states[key] ||= State.new(nil, {}, nil, 0, now, nil, 0, 0))
        fingerprint = self.class.fingerprint(elements)
        if state.fingerprint != fingerprint
          state.fingerprint = fingerprint
          state.generation += 1
          state.changed_at = now
          state.token = nil
          state.refs = {}
        end
        state.observation += 1
        [ state, Observation.new(sequence: state.observation, fingerprint: fingerprint, generation: state.generation,
                                 changed_at: state.changed_at, scale: state.scale) ]
      end

      def element_hash(e, screen)
        frame = e.frame
        visible = !frame.nil? && frame[:width].to_f.positive? && frame[:height].to_f.positive? &&
          frame[:x] < screen.width && frame[:y] < screen.height && frame[:x] + frame[:width] > 0 && frame[:y] + frame[:height] > 0
        { "type" => e.type, "role" => e.role, "label" => e.label, "value" => e.value, "identifier" => e.identifier,
          "frame" => frame && frame.transform_keys(&:to_s), "enabled" => e.enabled, "visible" => visible }.compact
      end
    end
  end
end
