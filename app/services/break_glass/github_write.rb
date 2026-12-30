module BreakGlass
  # Only the worker sees the grant. Capture the fields needed for compensation,
  # never the authorization headers, command arguments or raw transport body.
  class GithubWrite
    class NoInverse < StandardError; end

    # GitHub represents bases and labels as objects on reads and as names
    # on writes. Compare only the fields this particular request changed.
    def self.fields(resource, keys)
      values = resource.deep_stringify_keys.slice(*keys)
      values["base"] = values.fetch("base").fetch("ref") if keys.include?("base")
      values["labels"] = values.fetch("labels").map { |label| label.fetch("name") }.sort if keys.include?("labels")
      raise NoInverse unless values.size == keys.size

      values
    end

    def initialize(run, &read)
      @read = read
      @run = run
      @repository = run.job.repository
      @root = "/repos/#{@repository.slug}"
      @operator = BreakGlassEffect.operator_for(run)
    end

    attr_reader :operator

    def call(method:, path:, body:)
      return yield if %w[GET HEAD OPTIONS].include?(method)

      target = URI.parse(path).path
      return yield if target == "/#{@repository.slug}.git/git-upload-pack"

      before, inverse = prepare(method, target, body)
      if inverse.fetch("body", {}).key?("labels")
        labels = requested_labels(method, target, body, before.fetch("labels"))
      end
      response = yield
      if response.success?
        if method == "POST" && (updates = inverse["restore_refs"])
          accepted = accepted_refs(response.body)
          updates.select! { |ref, _| accepted.include?(ref) }
          return response if updates.empty?

          before = before.slice(*updates.keys)
        end
        if inverse["comment"]
          id = Integer(JSON.parse(response.body).fetch("id"))
          inverse = { "method" => "DELETE", "path" => "#{@root}/issues/comments/#{id}" }
        end
        after = { method:, path: target, status: response.status }
        after[:refs] = inverse["restore_refs"].transform_values { |update| update.fetch("expected") } if inverse["restore_refs"]
        after[:comment_id] = id if id
        if inverse.key?("body")
          after[:fields] = accepted_fields(response, inverse)
          # Keep the actual response for audit. A concurrent edit between
          # snapshot and mutation must never authorize restoring a stale set.
          conflict = labels && after[:fields]&.fetch("labels") != labels
          inverse["expected"] = conflict ? nil : after[:fields]
        end
        BreakGlassEffect.create!(run: @run, operator:, subject: @repository, tool: "github",
          before_value: before, after_value: after, inverse:)
      end
      response
    end

    private

    def accepted_fields(response, inverse)
      resource = if inverse["method"] == "PUT"
        # Removing all labels returns 204. Other label mutations return
        # the complete resulting list.
        { "labels" => response.status == 204 ? [] : JSON.parse(response.body) }
      else
        JSON.parse(response.body)
      end
      self.class.fields(resource, inverse.fetch("body").keys)
    rescue JSON::ParserError, NoInverse, KeyError, TypeError, NoMethodError
      # Preserve the effect even when GitHub did not return usable proof.
      # Replay will report an incomplete inverse rather than guess.
      nil
    end

    def prepare(method, target, body)
      resource = target.delete_prefix(@root)
      if method == "POST" && resource.match?(%r{\A/issues/\d+/comments\z})
        return [ {}, { "comment" => true } ]
      end
      if method == "POST" && target == "/#{@repository.slug}.git/git-receive-pack"
        return ref_updates(body)
      end

      keys = JSON.parse(body).keys if method == "PATCH"
      if method == "PATCH" && resource.match?(%r{\A/(issues|pulls)/\d+\z}) && (keys - %w[title body state base labels]).empty?
        values = self.class.fields(snapshot(target), keys)
        return [ values, { "method" => method, "path" => target, "body" => values } ]
      end
      if %w[POST PUT DELETE].include?(method) && resource.match?(%r{\A/issues/\d+/labels(?:/[^/]+)?\z})
        issue = @root + resource.split("/labels").first
        values = { "labels" => snapshot(issue).fetch("labels").map { |label| label.fetch("name") } }
        return [ values, { "method" => "PUT", "path" => "#{issue}/labels", "body" => values } ]
      end
      # REST ref PATCH has no expected-old-tip guard. Only receive-pack
      # supplies the old and new object IDs of an accepted ref update.
      raise NoInverse
    end

    def requested_labels(method, target, body, previous)
      if method == "DELETE"
        return [] if target.match?(%r{/issues/\d+/labels\z})

        name = URI::DEFAULT_PARSER.unescape(target.split("/").last)
        raise NoInverse unless previous.include?(name)

        return (previous - [ name ]).sort
      end

      payload = JSON.parse(body)
      names = payload.is_a?(Hash) ? payload.fetch("labels", nil) : payload
      names = [ names ] if names.is_a?(String)
      raise NoInverse unless names.is_a?(Array) && names.all? { |name| name.is_a?(String) }

      # GitHub treats an empty addition as removing every label.
      raise NoInverse if method == "POST" && names.empty?

      (method == "POST" ? previous | names : names.uniq).sort
    rescue JSON::ParserError
      raise NoInverse
    end

    def snapshot(path)
      response = @read.call(path)
      raise NoInverse unless response.success?

      JSON.parse(response.body)
    end

    # Git reports per-ref outcomes inside HTTP 200. With side-band-64k,
    # channel one carries a second packet stream split at arbitrary bytes.
    def accepted_refs(body)
      lines = packets(body).to_a
      if lines.first&.start_with?("\x01", "\x02", "\x03")
        stream = lines.filter_map { |line| line.byteslice(1..) if line.start_with?("\x01") }.join
        lines = packets(stream).to_a
      end
      return Set.new unless lines.shift&.chomp == "unpack ok"

      lines.filter_map { |line| line.chomp.delete_prefix("ok ") if line.start_with?("ok ") }.to_set
    end

    def packets(body)
      return enum_for(__method__, body) unless block_given?

      offset = 0
      loop do
        header = body.byteslice(offset, 4)
        raise NoInverse unless header&.match?(/\A\h{4}\z/)

        size = header.hex
        break if size.zero?
        raise NoInverse if size <= 4 || offset + size > body.bytesize

        yield body.byteslice(offset + 4, size - 4)
        offset += size
      end
    end

    def ref_updates(body)
      updates = {}
      packets(body) do |packet|
        command, _, capabilities = packet.partition("\0")
        if updates.empty? && (capabilities.split & %w[report-status report-status-v2]).empty?
          raise NoInverse
        end
        old, tip, ref = command.split
        raise NoInverse unless ref&.start_with?("refs/") && [ old, tip ].all? { |sha| sha.match?(/\A\h{40}\z/) }

        updates[ref] = { "sha" => old, "expected" => tip }
      end
      raise NoInverse if updates.empty?
      [ updates.transform_values { |update| update.fetch("sha") }, { "restore_refs" => updates } ]
    end
  end
end
