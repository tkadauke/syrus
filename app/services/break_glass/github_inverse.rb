module BreakGlass
  class GithubInverse
    class ResourceChanged < StandardError; end
    class RefChanged < StandardError; end
    UPDATE_REFS = <<~GRAPHQL.freeze
      mutation($input: UpdateRefsInput!) {
        updateRefs(input: $input) { clientMutationId }
      }
    GRAPHQL

    def initialize(repository)
      @repository = repository
    end

    def call(inverse)
      if inverse.key?("restore_refs")
        # A single receive-pack can update several independent refs. Still
        # compensate the others if a concurrent push has moved one of them.
        failures = inverse.fetch("restore_refs").filter_map do |ref, update|
          restore_ref(ref, update)
          nil
        rescue StandardError => error
          error
        end
        raise failures.first if failures.any?
      else
        path = inverse.fetch("path")
        raise ArgumentError unless path.start_with?("/repos/#{@repository.slug}/") && !path.include?("..")

        # Legacy REST ref inverses have no expected tip and cannot be
        # replayed safely, even with a fresh read.
        raise RefChanged if path.start_with?("/repos/#{@repository.slug}/git/refs/")

        method = { "DELETE" => :delete, "PATCH" => :patch, "PUT" => :put }.fetch(inverse.fetch("method"))
        return client.delete(path, {}) if method == :delete

        body = inverse.fetch("body")
        expected = inverse["expected"]
        raise ResourceChanged unless expected.present? && expected.keys.sort == body.keys.sort

        # Read labels through the issue to avoid paginated label lists.
        resource = method == :put ? path.delete_suffix("/labels") : path
        current = GithubWrite.fields(client.get(resource).to_h, body.keys)
        raise ResourceChanged unless current == expected

        client.public_send(method, path, body.symbolize_keys)
      end
    end

    private

    def client
      @client ||= begin
        grant = @repository.installation.scoped_token(repository: @repository, permissions: ManualAgenticRun::GithubAccess::PERMISSIONS)
        Octokit::Client.new(access_token: grant.fetch(:token))
      end
    end

    def restore_ref(ref, update)
      # GitHub checks beforeOid atomically, including the zero oid for
      # creation. A read followed by a forced REST update can lose a push.
      @node_id ||= client.repository(@repository.slug).node_id
      mutation_id = SecureRandom.uuid
      input = { repositoryId: @node_id, clientMutationId: mutation_id, refUpdates: [
        { name: ref, beforeOid: update.fetch("expected"), afterOid: update.fetch("sha"), force: true }
      ] }
      result = client.post("/graphql", { query: UPDATE_REFS, variables: { input: } }.to_json).to_h
      raise RefChanged if result[:errors].present? || result.dig(:data, :updateRefs, :clientMutationId) != mutation_id
    end
  end
end
