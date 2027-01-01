# The Rails side of bin/publish-macos-worker-release, which publishes an
# image's revision as the native macOS worker release from inside the
# cluster. Both tasks act on the revision in GIT_SHA.
namespace :macos_worker_release do
  # The primary database only: the search database lives on the web pods'
  # own volume, migrated by each pod, and Mac workers never touch it.
  desc "Exit 0 when the primary database has every migration this revision ships"
  task migrated: :environment do
    exit(ApplicationRecord.connection_pool.migration_context.needs_migration? ? 1 : 0)
  end

  desc "Exit 0 when GIT_SHA is already the active, stored macOS worker release"
  task current: :environment do
    sha = ENV.fetch("GIT_SHA")
    active = MacosWorkerRelease.same_revision?(MacosWorkerRelease.desired_git_sha, sha) &&
      MacosWorkerRelease.blob_for(sha).present?
    exit(active ? 0 : 1)
  end

  desc "Store the signed artifact at ARTIFACT (signature beside it, .sig) for GIT_SHA and activate it"
  task publish: :environment do
    sha = ENV.fetch("GIT_SHA")
    path = ENV.fetch("ARTIFACT")
    base_url = MacosWorkerRelease.public_base_url(fallback: nil)
    abort "SYRUS_APP_HOST must name the URL Mac workers reach Syrus at" if base_url.blank?

    File.open(path, "rb") do |io|
      MacosWorkerRelease.store!(
        io: io,
        git_sha: sha,
        sha256: Digest::SHA256.file(path).hexdigest,
        signature: File.read("#{path}.sig"),
        artifact_name: File.basename(path),
        version: ENV["SYRUS_RELEASE_VERSION"],
        full_git_sha: ENV["FULL_GIT_SHA"]
      )
    end
    release = MacosWorkerRelease.activate!(git_sha: sha, base_url: base_url)
    puts "macOS worker release #{sha} is active; Mac workers update from #{release["artifact_url"]}"
  end
end
