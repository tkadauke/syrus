require "fileutils"
require "pathname"
require "tmpdir"

# Give every spec process its own $SYRUS_DATA_ROOT, outside the checkout.
#
# WorkflowWorkspace.data_root falls back to ~/.syrus when SYRUS_DATA_ROOT is
# unset, so the suite wrote workspaces, clones, and previews into the
# operator's real data directory. Under parallel_tests that is a correctness
# problem, not just untidiness: each worker has its own database, so several
# workers create Workflow id 1 at the same time and all resolve to
# ~/.syrus/workflows/1. Whichever tore its directory down first made the others
# fail with ENOENT or EINVAL -- the intermittent start_preview and
# branch-divergence failures.
#
# It has to live outside the repository. Git commands run with chdir into a
# workspace path, and git walks up the directory tree looking for a repo: a
# data root under Rails.root means a leftover workspace directory resolves to
# the Syrus checkout itself, so `git rev-parse main` quietly returns a real SHA
# instead of failing and letting the caller fall back. That is the same reason
# production keeps clones outside the operator's checkout.
#
# Keyed by parallel worker and pid so two suites running at once cannot collide.
#
# The root is assigned unconditionally, and spec/rails_helper.rb loads this
# file before booting Rails. Booting loads plugins through the plugin boot
# ledger at $SYRUS_DATA_ROOT/plugin-boot-safety.json, so a root assigned any
# later -- or an exported SYRUS_DATA_ROOT honored with ||=, as on a worker host
# or in an operator shell -- let the suite read and write a real data root's
# ledger, where boot attempts from spec processes accumulate into a crash loop
# that quarantines changed external plugins.
#
# rails_helper requires this file early and the support glob requires it
# again; only the first load counts.
return if defined?(SPEC_DATA_ROOT)

require_relative "spec_world"

SPEC_DATA_ROOT = Pathname.new(Dir.tmpdir).join(
  "syrus-spec-data-root",
  "worker#{ENV['TEST_ENV_NUMBER'].to_s.empty? ? '1' : ENV['TEST_ENV_NUMBER']}-#{Process.pid}"
).freeze

ENV["SYRUS_DATA_ROOT"] = SPEC_DATA_ROOT.to_s

SpecWorld.part(:data_root, leave: proc { ENV["SYRUS_DATA_ROOT"] ||= SPEC_DATA_ROOT.to_s }) do
  ENV["SYRUS_DATA_ROOT"] ||= SPEC_DATA_ROOT.to_s
end

RSpec.configure do |config|
  config.before(:suite) do
    FileUtils.rm_rf(SPEC_DATA_ROOT)
    FileUtils.mkdir_p(SPEC_DATA_ROOT)
  end

  config.after(:suite) do
    FileUtils.rm_rf(SPEC_DATA_ROOT)
  end
end
