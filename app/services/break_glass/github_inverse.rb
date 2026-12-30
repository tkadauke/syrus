module BreakGlass
  class GithubInverse
    class RefChanged < StandardError; end
    ZERO = "0" * 40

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

        client.public_send({ "DELETE" => :delete, "PATCH" => :patch, "PUT" => :put }.fetch(inverse.fetch("method")),
          path, inverse.fetch("body", {}).symbolize_keys)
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
      name = ref.delete_prefix("refs/")
      slug = @repository.slug
      old = update.fetch("sha")
      current = begin
        client.ref(slug, name).object.sha
      rescue Octokit::NotFound
        ZERO
      end
      return if current == old
      raise RefChanged unless current == update.fetch("expected")

      if old == ZERO
        client.delete_ref(slug, name)
      elsif current == ZERO
        client.create_ref(slug, ref, old)
      else
        client.update_ref(slug, name, old, true)
      end
    end
  end
end
