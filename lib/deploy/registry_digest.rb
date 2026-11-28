# frozen_string_literal: true

require "json"

module Deploy
  # What digest a registry reference resolves to right now, asked of the
  # registry itself. The GitHub build records it once it has tagged an image,
  # and --from-github asks again before pinning anything, so a deploy can tell
  # "GitHub built this" from "something is tagged with this SHA".
  #
  # imagetools authenticates through the docker credential store the deploy
  # already logged into, like syrus_verify_pushed, so there is no hand-rolled
  # bearer token here either.
  module RegistryDigest
    module_function

    # The digest +ref+ resolves to, or nil when the registry has no such tag
    # (or could not be asked).
    def of(shell, ref)
      result = shell.read(
        [ "docker", "buildx", "imagetools", "inspect", ref, "--format", "{{json .Manifest}}" ],
        label: "docker buildx imagetools inspect"
      )
      return nil unless result.success?

      digest = JSON.parse(result.out)["digest"]
      digest.to_s.start_with?("sha256:") ? digest : nil
    rescue JSON::ParserError
      nil
    end
  end
end
