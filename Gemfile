source "https://rubygems.org"

# Bundle edge Rails instead: gem "rails", github: "rails/rails", branch: "main"
gem "rails", "~> 8.1.3", ">= 8.1.3.1"

# The modern asset pipeline for Rails [https://github.com/rails/propshaft]
gem "propshaft"
# Use sqlite3 for development/test. Versions starting at 2.11 discard writable
# connections inherited by the forked RSpec workers, while the suite prepares
# and pins its transactional primary/search connections before forking.
gem "sqlite3", ">= 2.1", "< 2.11"
# Use the Puma web server [https://github.com/puma/puma]
gem "puma", ">= 5.0"
gem "kubeclient", "~> 4.13"
gem "unicode-display_width", "~> 3.3"
gem "websocket-driver", ">= 0.7"
gem "mysql2", "~> 0.5"
gem "pg", "~> 1.6", require: false
gem "pg_query", "~> 18.1", require: false
# Use Tailwind CSS [https://github.com/rails/tailwindcss-rails]
gem "tailwindcss-rails"
# Build JSON APIs with ease [https://github.com/rails/jbuilder]
gem "jbuilder"

# State machines for Job and friends [https://github.com/aasm/aasm]
gem "aasm"

# Policy objects for Repository/Job/Epic access rules [https://github.com/varvet/pundit]
gem "pundit"

# GitHub API client [https://github.com/octokit/octokit.rb]
gem "octokit", "~> 10.0"

# Faraday middleware that does ETag/Cache-Control conditional requests.
# Wired into GithubClient so 304 Not Modified responses are returned
# from cache and don't count against the GH rate limit.
gem "faraday-http-cache"

# Octokit's default Faraday stack includes retry middleware. Keep this
# available in runtime bundles so sidecar processes do not boot with
# Octokit's Faraday v2 missing-middleware warning.
gem "faraday-retry"

# HTTP/2 client — APNs only speaks HTTP/2, which Net::HTTP/Faraday cannot.
gem "httpx", "~> 1.10"

# Model Context Protocol SDK — used for the per-run sidecar that lets
# the agent submit PR copy back to Syrus during its run.
gem "mcp"

# Best-effort text extraction for repository documents exposed to chat agents.
gem "docx"
gem "pdf-reader"

# Zip archive streaming for preview panel version export.
gem "rubyzip", require: "zip"

# Runtime XML parsing for Cobertura coverage reports. Ruby 3.4 no longer
# guarantees this default gem is available unless it is bundled explicitly.
gem "rexml"

# CommonMark / GitHub-style markdown renderer for chat messages.
# Used by repositories/chats/_message.html.erb to render user + assistant
# text content. unsafe rendering is off by default so raw HTML in chat
# is escaped.
gem "commonmarker"

# Use Active Model has_secure_password [https://guides.rubyonrails.org/active_model_basics.html#securepassword]
gem "bcrypt", "~> 3.1.7"

# Detached signatures for pre-boot plugin desired-state manifests.
gem "ed25519", "~> 1.4"

# Pulled in by kamal through net-ssh. The precompiled darwin builds only
# support Ruby < 3.4, and a frozen install on an arm64 Mac worker refuses to
# fall back to the source gem, so always build it from source.
gem "bcrypt_pbkdf", "~> 1.1", force_ruby_platform: true

# WebAuthn server-side ceremony verification for passkey support
gem "webauthn", "~> 3.0"

# Standards-compliant discovery, token exchange, and ID-token verification for
# sign-in provider plugins.
gem "openid_connect", "~> 2.3"

# Explicit, deny-by-default CORS policy for the API — see config/initializers/cors.rb.
gem "rack-cors"

# Windows does not include zoneinfo files, so bundle the tzinfo-data gem
gem "tzinfo-data", platforms: %i[ windows jruby ]

# Use the database-backed adapters for Rails.cache, Active Job, and Action Cable
gem "solid_cache"
gem "solid_queue"
gem "solid_cable"

# Reduces boot times through caching; required in config/boot.rb
gem "bootsnap", require: false

# Deploy this application anywhere as a Docker container [https://kamal-deploy.org]
gem "kamal", require: false

# Add HTTP asset caching/compression and X-Sendfile acceleration to Puma [https://github.com/basecamp/thruster/]
gem "thruster", require: false

# Image processing: Active Storage variants and analysis, avatar resizing, the
# terminal renderer. Required where an image is processed, never by
# Bundler.require. macOS workers never process images and install their bundle
# without this group (BUNDLE_WITHOUT=images), so no libvips -- on such a host
# only a shared Homebrew one -- is ever loaded there; Active Storage treats the
# missing gem as "vips unavailable".
group :images do
  gem "image_processing", "~> 2.2", require: false
  gem "ruby-vips", "~> 2.0", require: false
end

group :development, :test do
  # See https://guides.rubyonrails.org/debugging_rails_applications.html#debugging-with-the-debug-gem
  gem "debug", platforms: %i[ mri windows ], require: "debug/prelude"

  # Audits gems for known security defects (use config/bundler-audit.yml to ignore issues)
  gem "bundler-audit", require: false

  # Static analysis for security vulnerabilities [https://brakemanscanner.org/]
  gem "brakeman", require: false

  # Omakase Ruby styling [https://github.com/rails/rubocop-rails-omakase/]
  gem "rubocop-rails-omakase", require: false

  # RSpec for tests [https://github.com/rspec/rspec-rails]
  # 8.1.2 regresses transactional fixtures across the primary and search
  # connections, making committed search writes invisible inside examples.
  gem "rspec-rails", "~> 8.1.0", "< 8.1.1"
end

group :development do
  # Use console on exceptions pages [https://github.com/rails/web-console]
  gem "web-console"
end

group :production, :test do
  # S3-compatible object storage adapter for Active Storage. Production
  # uses an in-cluster MinIO (deployed by green_acres) as the storage
  # service for Job attachments — see config/storage.yml#minio.
  gem "aws-sdk-s3", require: false
end

group :test do
  # Use system testing [https://guides.rubyonrails.org/testing.html#system-testing]
  gem "capybara"
  gem "selenium-webdriver"

  # Stub HTTP and replay GitHub responses [https://github.com/vcr/vcr, https://github.com/bblimke/webmock]
  gem "vcr"
  gem "webmock"

  # Code coverage reporting — produces LCOV output for coverage_analyze step
  gem "simplecov"
  gem "simplecov-lcov"

  # Sampling profiler for the suite itself [https://github.com/tmm1/stackprof]
  #
  # Signal-based, so it samples the main thread wherever it actually is. A
  # sampler built on a Ruby thread cannot do this: it only runs when the main
  # thread releases the GVL, which is during IO, so it reports IO as ~99% of
  # everything and hides all CPU work. That bias produced a wrong root cause
  # for the suite's per-example overhead before this gem was added.
  gem "stackprof", require: false

  gem "parallel_tests", "~> 5.11", require: false

  # JUnit XML formatter — feeds the rspec grader's junit_output ingestion
  # (Steps::Grader#ingest_test_output!) so TestRun/TestCase rows record
  # every example (not just failures), which is what TestCase.top_flaky_tests
  # needs to detect a test that both passed and failed.
  gem "rspec_junit_formatter", require: false
end
