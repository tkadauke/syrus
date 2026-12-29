require "digest"
require "pathname"
require "rack/mime"

module Syrus
  class PrecompressedAssetServer
    ENCODINGS = [
      { name: "br", extension: ".br" },
      { name: "gzip", extension: ".gz" }
    ].freeze

    # Whether a request's Accept-Encoding takes this encoding. Public so the
    # SPA shell can tell which variant the browser will be served
    # (Syrus::StartupAssets) by the same rule this server applies.
    def self.accepts_encoding?(accept_encoding, encoding)
      q = encoding_quality(accept_encoding.to_s, encoding)
      !q.nil? && q.positive?
    end

    def self.encoding_quality(accept_encoding, encoding)
      entries = accept_encoding.split(",").filter_map do |entry|
        name, *parameters = entry.strip.split(";").map(&:strip)
        next if name.nil? || name.empty?

        q = parameters.find { |parameter| parameter.start_with?("q=") }&.delete_prefix("q=")&.to_f
        { name: name, q: q || 1.0 }
      end
      explicit = entries.reverse.find { |entry| entry.fetch(:name) == encoding }
      wildcard = entries.reverse.find { |entry| entry.fetch(:name) == "*" }

      (explicit || wildcard)&.fetch(:q)
    end
    private_class_method :encoding_quality

    def initialize(app, root:, prefix:, headers: {})
      @app = app
      @root = Pathname.new(root)
      @prefix = prefix.to_s.end_with?("/") ? prefix.to_s : "#{prefix}/"
      @headers = headers.to_h
      @asset_cache = {}
      @asset_cache_mutex = Mutex.new
    end

    def call(env)
      request = Rack::Request.new(env)
      return @app.call(env) unless request.get? || request.head?
      return @app.call(env) unless request.path_info.start_with?(@prefix)

      relative_path = Rack::Utils.unescape_path(request.path_info.delete_prefix("/"))
      return @app.call(env) if unsafe_path?(relative_path)

      plain_path = @root.join(relative_path)
      response_asset = response_asset_for(plain_path, env["HTTP_ACCEPT_ENCODING"].to_s)
      return uncacheable_failure(*@app.call(env)) unless response_asset

      cached_asset = cached_asset(response_asset.fetch(:path))
      headers = response_headers(plain_path, response_asset, cached_asset)
      return not_modified(headers) if fresh?(env, headers.fetch(Rack::ETAG))

      body = request.head? ? [] : [ cached_asset.fetch(:body) ]

      [ 200, headers, body ]
    end

    private
      # An asset this pod does not have is often one the other release has:
      # during a rolling deploy a page from the new pods asks for its chunks
      # and some requests reach an old pod. Nothing says how long that 404 may
      # be reused, and Safari kept replaying it from its cache after the
      # rollout finished, so the page stayed broken until the cache was
      # emptied. A failed asset answer must never be stored.
      def uncacheable_failure(status, headers, body)
        return [ status, headers, body ] if status.to_i < 400

        headers = headers.dup
        headers.delete("Cache-Control")
        headers["cache-control"] = "no-store"
        [ status, headers, body ]
      end

      def unsafe_path?(relative_path)
        relative_path.empty? || relative_path.split("/").include?("..")
      end

      def response_asset_for(plain_path, accept_encoding)
        ENCODINGS.each do |encoding|
          next unless self.class.accepts_encoding?(accept_encoding, encoding.fetch(:name))

          path = Pathname.new("#{plain_path}#{encoding.fetch(:extension)}")
          return { encoding: encoding.fetch(:name), path: path } if path.file?
        end

        { encoding: nil, path: plain_path } if plain_path.file?
      end

      def cached_asset(path)
        stat = path.stat
        cache_key = path.to_s

        @asset_cache_mutex.synchronize do
          cached = @asset_cache[cache_key]
          return cached if cached && cached.fetch(:mtime) == stat.mtime && cached.fetch(:size) == stat.size

          body = path.binread.freeze
          @asset_cache[cache_key] = {
            mtime: stat.mtime,
            size: body.bytesize,
            digest: Digest::SHA256.hexdigest(body),
            body: body
          }.freeze
        end
      end

      def response_headers(plain_path, variant, cached_asset)
        @headers.merge(
          Rack::CONTENT_TYPE => Rack::Mime.mime_type(plain_path.extname, "application/octet-stream"),
          Rack::CONTENT_LENGTH => cached_asset.fetch(:size).to_s,
          Rack::ETAG => %("#{cached_asset.fetch(:digest)}"),
          "Vary" => "Accept-Encoding"
        ).tap do |headers|
          headers["Content-Encoding"] = variant.fetch(:encoding) if variant.fetch(:encoding)
        end
      end

      def fresh?(env, etag)
        env["HTTP_IF_NONE_MATCH"].to_s.split(",").any? do |candidate|
          candidate = candidate.strip
          candidate == "*" || candidate.delete_prefix("W/") == etag
        end
      end

      def not_modified(headers)
        headers = headers.dup
        headers.delete(Rack::CONTENT_LENGTH)
        [ 304, headers, [] ]
      end
  end
end
