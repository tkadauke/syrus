module BreakGlass
  # Only the worker sees the grant. Capture the fields needed for compensation,
  # never the authorization headers, command arguments or raw transport body.
  class GithubWrite
    class NoInverse < StandardError; end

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
      response = yield
      if response.success?
        if inverse["comment"]
          id = Integer(JSON.parse(response.body).fetch("id"))
          inverse = { "method" => "DELETE", "path" => "#{@root}/issues/comments/#{id}" }
        end
        after = { method:, path: target, status: response.status }
        after[:refs] = inverse["restore_refs"].transform_values { |update| update.fetch("expected") } if inverse["restore_refs"]
        after[:comment_id] = id if id
        after[:fields] = JSON.parse(body).slice(*before.keys) if method == "PATCH"
        BreakGlassEffect.create!(run: @run, operator:, subject: @repository, tool: "github",
          before_value: before, after_value: after, inverse:)
      end
      response
    end

    private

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
        prior = snapshot(target)
        values = prior.slice(*keys)
        values["base"] = prior.fetch("base").fetch("ref") if keys.include?("base")
        values["labels"] = prior.fetch("labels").map { |label| label.fetch("name") } if keys.include?("labels")
        raise NoInverse unless values.size == keys.size
        return [ values, { "method" => method, "path" => target, "body" => values } ]
      end
      if %w[POST PUT DELETE].include?(method) && resource.match?(%r{\A/issues/\d+/labels(?:/[^/]+)?\z})
        issue = target.split("/labels").first
        values = { "labels" => snapshot(issue).fetch("labels").map { |label| label.fetch("name") } }
        return [ values, { "method" => "PUT", "path" => "#{issue}/labels", "body" => values } ]
      end
      if method == "PATCH" && resource.start_with?("/git/refs/heads/")
        sha = snapshot(target.sub("/git/refs/", "/git/ref/")).fetch("object").fetch("sha")
        return [ { "sha" => sha }, { "method" => method, "path" => target, "body" => { "sha" => sha, "force" => true } } ]
      end
      raise NoInverse
    end

    def snapshot(path)
      response = @read.call(path)
      raise NoInverse unless response.success?

      JSON.parse(response.body)
    end

    def ref_updates(body)
      # The receive-pack command list ends at the flush packet, before
      # potentially large binary pack data. Each update includes both tips.
      offset = 0
      updates = {}
      loop do
        size = Integer(body.byteslice(offset, 4), 16)
        break if size.zero?
        raise NoInverse if size <= 4
        command = body.byteslice(offset + 4, size - 4).partition("\0").first
        old, tip, ref = command.split
        raise NoInverse unless ref&.start_with?("refs/") && [ old, tip ].all? { |sha| sha.match?(/\A\h{40}\z/) }

        updates[ref] = { "sha" => old, "expected" => tip }
        offset += size
      end
      raise NoInverse if updates.empty?
      [ updates.transform_values { |update| update.fetch("sha") }, { "restore_refs" => updates } ]
    end
  end
end
