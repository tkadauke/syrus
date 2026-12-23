module Webhooks
  # Optional GitHub webhook receiver. Syrus is poll-based; this exists only so
  # a repository that sends `push` events can start an opted-in continuous
  # deploy (`deploy.trigger: [push]`) without waiting for the poll. It is off
  # until SYRUS_GITHUB_WEBHOOK_SECRET is set, and every delivery is verified
  # against that secret's HMAC-SHA256 signature.
  class GithubController < ApplicationController
    allow_unauthenticated_access
    skip_forgery_protection
    allow_browser versions: false

    def create
      secret = ENV["SYRUS_GITHUB_WEBHOOK_SECRET"].to_s
      return head :not_found if secret.empty?

      body = request.raw_post
      return head :unauthorized unless valid_signature?(secret, body)

      event = request.headers["X-GitHub-Event"].to_s
      return head :ok unless event == "push"

      payload = JSON.parse(body)
      handle_push(payload)
      head :accepted
    rescue JSON::ParserError
      head :bad_request
    end

    private

    def valid_signature?(secret, body)
      expected = "sha256=#{OpenSSL::HMAC.hexdigest('SHA256', secret, body)}"
      given = request.headers["X-Hub-Signature-256"].to_s
      given.bytesize == expected.bytesize && ActiveSupport::SecurityUtils.secure_compare(given, expected)
    end

    def handle_push(payload)
      full_name = payload.dig("repository", "full_name").to_s
      owner, name = full_name.split("/", 2)
      return if owner.blank? || name.blank?

      Repository.active.where(owner: owner, name: name).find_each do |repository|
        next unless payload["ref"] == "refs/heads/#{repository.default_branch}"
        next if payload["deleted"]

        DeployContinuousTrigger.after_push!(repository)
      end
    end
  end
end
