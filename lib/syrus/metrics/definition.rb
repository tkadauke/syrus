module Syrus
  module Metrics
    # A declared metric: what it is called, what shape it has, which dimensions
    # it may carry, who owns it, and whether telemetry may share it.
    #
    # `share` defaults to false. A metric leaves this install only if its
    # declaration says so, which puts the privacy decision in the diff where
    # review can see it.
    class Definition
      # Deliberately no Summary. Client-side quantiles cannot be aggregated
      # across processes -- there is no function of two pods' p99 values that
      # yields the combined p99, because quantiles are neither linear nor
      # weight-carrying -- which makes them useless in a multi-pod deployment.
      # Histograms aggregate because their buckets are counters, and counters
      # sum.
      TYPES = %i[counter gauge histogram].freeze

      def self.for(type, **attributes)
        definition_class = {
          counter: Counter,
          gauge: Gauge,
          histogram: Histogram
        }.fetch(type) do
          raise Error,
                "metric #{attributes[:name]}: unknown type #{type.inspect} (expected one of #{TYPES.join(', ')})"
        end

        definition_class.new(type: type, **attributes)
      end

      attr_reader :name, :type, :tags, :comment, :owner, :share, :buckets, :sample_block, :cluster

      def initialize(name:, type:, tags: [], comment: nil, owner: :core, share: false, buckets: nil, sample_block: nil, cluster: false)
        @name = name
        @type = type
        @tags = tags
        @comment = comment
        @owner = owner
        @share = share
        @buckets = buckets
        @sample_block = sample_block
        @cluster = cluster
      end

      def sampled? = sample_block.present?

      def validate!
        validate_shape!
        if sample_block && tags.present?
          raise Error, "metric #{name}: a sampled gauge block does not support tags -- " \
                       "declare a full sampler class with `sampler <class>` for tagged output"
        end

        TagAllowlist.validate!(name: name, tags: tags)
        self
      end

      def build_instrument = instrument_class.new(self)

      def render_samples(lines, instrument, samples)
        TextFormat.render_simple(lines, self, samples)
      end

      def core? = owner.to_s == "core"
      def shared? = share.present?

      def to_catalog_row
        {
          "name" => name.to_s,
          "type" => type.to_s,
          "tags" => tags.map(&:to_s),
          "owner" => owner.to_s,
          "shared" => shared?,
          "comment" => comment.to_s
        }
      end

      private

      def reject_buckets!
        raise Error, "metric #{name}: only histograms take buckets" if buckets
      end

      def reject_cluster!
        if cluster
          raise Error, "metric #{name}: only a counter can count across processes (cluster: true)"
        end
      end

      def reject_sample_block!
        if sample_block
          raise Error, "metric #{name}: only a gauge may declare a sample block " \
                       "(a counter/histogram needs cursor-based cumulative logic -- use `sampler <class>` instead)"
        end
      end

      def validate_shape!
        reject_buckets!
        reject_cluster!
        reject_sample_block!
      end

      class Counter < Definition
        private

        def instrument_class = Metrics::Counter

        def validate_shape!
          reject_buckets!
          reject_sample_block!
        end
      end

      class Gauge < Definition
        private

        def instrument_class = Metrics::Gauge

        def validate_shape!
          reject_buckets!
          reject_cluster!
        end
      end

      class Histogram < Definition
        def render_samples(lines, instrument, samples)
          TextFormat.render_histogram(lines, self, instrument, samples)
        end

        private

        def instrument_class = Metrics::Histogram

        def validate_shape!
          raise Error, "metric #{name}: histograms must declare buckets" if buckets.blank?
          reject_cluster!
          reject_sample_block!
        end
      end
    end
  end
end
