# frozen_string_literal: true

require "open3"
require "fileutils"
require "securerandom"
require "sqlite3"
require "spec_helper"
require_relative "../../lib/simulator_test_database_identity"

RSpec.describe "bin/simulator", :ci_only do
  let(:root) { File.expand_path("../..", __dir__) }
  let(:script) { File.join(root, "bin/simulator") }

  # Existence plus inode, so a file that was deleted and recreated is caught
  # even when the replacement happens to be the same size. Deliberately not
  # mtime or size: the rspec process running this example holds the same
  # database open and legitimately writes to it.
  def database_identity(path)
    return :absent unless File.exist?(path)

    File.stat(path).ino
  end

  # The suffix config/database.yml builds from the simulator's stable
  # TEST_ENV_NUMBER. A grader that shares its checkout runs with a
  # SYRUS_TEST_DB_NAMESPACE, which the simulator subprocess inherits and
  # config/database.yml prefixes; expecting the bare path failed this spec in
  # exactly those graders.
  def simulator_db_suffix
    [ ENV["SYRUS_TEST_DB_NAMESPACE"], SimulatorTestDatabaseIdentity::STABLE_ENV_NUMBER ]
      .reject { |part| part.to_s.empty? }.uniq.join("-")
  end

  def simulator_database_built?(db_path)
    return false unless File.exist?(db_path)

    SQLite3::Database.new(db_path) do |db|
      !db.get_first_value("SELECT value FROM ar_internal_metadata WHERE key = 'schema_sha1'").nil?
    end
  rescue SQLite3::Exception
    false
  end

  def run_simulator(*args, env: {})
    # Clear TEST_ENV_NUMBER unless an example sets one: under parallel_rspec
    # it holds this worker's number, and the simulator would then run
    # against the worker's own test<N>.sqlite3 instead of its stable
    # "_simulator" database.
    env = {
      "COVERAGE" => "false",
      "RAILS_ENV" => "test",
      "TEST_ENV_NUMBER" => nil
    }.merge(env)
    Open3.capture3(env, script, *args, chdir: root)
  end

  # Each scenario runs inside a wrapper transaction that is rolled back at the
  # end. While that wrapper was joinable, it swallowed every inner commit: a
  # `save` joined the wrapper instead of opening its own transaction, so
  # `after_commit` callbacks were deferred to an outer commit that never came.
  # The simulator was therefore blind to the entire commit-callback layer --
  # Step#advance_next_step!, Run#propagate_succeeded_run!,
  # Workflow#schedule_auto_retry!, Job#start_dependent_jobs_after_implementation
  # -- and the per-tick "wake every job" pass silently stood in for all of it.
  #
  # This scenario's dependent Job starts only from that callback chain, so it
  # gets stuck if the wrapper is ever made joinable again.
  it "runs after_commit callbacks inside a scenario" do
    stdout, stderr, status = run_simulator("spec/fixtures/work_engine_simulations/job_dependency_success.yml")

    expect(status).to be_success, stderr
    expect(stdout).to include("job dependency success: success")
  end

  # This used to delete storage/test.sqlite3 and storage/test_search.sqlite3
  # before and after the run, to prove the simulator did not create them. But
  # that is the database the rspec process running this very example is
  # connected to. SQLite keeps an unlinked file usable through the open
  # handle, so the examples already in flight kept passing while any process
  # that opened a *new* connection -- a spawned sidecar, an Evals::CLI run --
  # got a freshly created empty file and failed with "no such table: users".
  #
  # Only the serial `ci_only` pass was affected, because the parallel workers
  # use storage/test<N>.sqlite3 and this example is tagged ci_only. The result
  # was thousands of failures attributed to whatever change was under test,
  # which reported main as broken and made the main-branch repair Job
  # unfixable: its own grader hit the same wipe.
  #
  # The property worth asserting is that a standalone invocation does not
  # touch the default database, which identity checks establish without
  # destroying anything.
  it "isolates standalone invocations from the default test database" do
    default_db_paths = [
      File.join(root, "storage/test.sqlite3"),
      File.join(root, "storage/test_search.sqlite3")
    ]
    before = default_db_paths.to_h { |path| [ path, database_identity(path) ] }

    stdout, stderr, status = run_simulator("spec/fixtures/work_engine_simulations/single_initial_success.yml")

    expect(status).to be_success, stderr
    expect(stdout).to include("single initial success: success")
    expect(stdout).to include("work-engine simulations passed (1 scenarios)")

    after = default_db_paths.to_h { |path| [ path, database_identity(path) ] }
    expect(after).to eq(before),
      "bin/simulator must not create, delete or replace the default test database"
  end

  it "prepares the test database when invoked from a fresh checkout" do
    suffix = "_simulator_fresh_#{Process.pid}"
    db_paths = [
      File.join(root, "storage/test#{suffix}.sqlite3"),
      File.join(root, "storage/test_search#{suffix}.sqlite3")
    ]
    db_paths.each { |path| FileUtils.rm_f(path) }

    stdout, stderr, status = run_simulator(
      "spec/fixtures/work_engine_simulations/parallel_grader_worker_loss_retries.yml",
      env: { "TEST_ENV_NUMBER" => suffix }
    )

    expect(status).to be_success, stderr
    expect(stdout).to include("parallel grader worker loss retries: success")
    expect(stdout).to include("work-engine simulations passed (1 scenarios)")
  ensure
    db_paths&.each { |path| FileUtils.rm_f(path) }
  end

  it "reuses the stable-suffix database across invocations instead of rebuilding it from scratch" do
    db_path = File.join(root, "storage/test#{simulator_db_suffix}.sqlite3")
    search_db_path = File.join(root, "storage/test_search#{simulator_db_suffix}.sqlite3")
    stale_paths = [ db_path, search_db_path ].flat_map { |path| [ path, "#{path}-shm", "#{path}-wal" ] }
    stale_paths.each { |path| FileUtils.rm_f(path) }

    stdout1, stderr1, status1 = run_simulator("spec/fixtures/work_engine_simulations/single_initial_success.yml")

    expect(status1).to be_success, stderr1
    expect(stdout1).to include("single initial success: success")
    expect(File.exist?(db_path)).to be(true)
    reuse_marker = SecureRandom.hex
    SQLite3::Database.new(db_path) do |db|
      db.execute(
        "INSERT INTO ar_internal_metadata (key, value, created_at, updated_at) VALUES (?, ?, CURRENT_TIMESTAMP, CURRENT_TIMESTAMP)",
        [ "simulator_reuse_spec", reuse_marker ]
      )
    end

    stdout2, stderr2, status2 = run_simulator("spec/fixtures/work_engine_simulations/single_initial_success.yml")

    expect(status2).to be_success, stderr2
    expect(stdout2).to include("single initial success: success")
    recorded_marker = nil
    SQLite3::Database.new(db_path) do |db|
      recorded_marker = db.get_first_value("SELECT value FROM ar_internal_metadata WHERE key = 'simulator_reuse_spec'")
    end
    expect(recorded_marker).to eq(reuse_marker)
  ensure
    stale_paths&.each { |path| FileUtils.rm_f(path) }
  end

  it "resolves symbolic alternate providers with no agent-provider plugins manually enabled" do
    stdout, stderr, status = run_simulator("spec/fixtures/work_engine_simulations/provider_switch_relaunches_blocked_work.yml")

    expect(status).to be_success, stderr
    expect(stdout).to include("provider switch relaunches blocked work: success")
    expect(stdout).to include("work-engine simulations passed (1 scenarios)")
  end

  # Regression: the persistent simulator database outlives the schema that
  # built it, and `maintain_test_schema!` cannot see the gap -- it compares
  # migration files against schema_migrations rows, so a database whose rows
  # claim a migration its tables never received passes that check. Every
  # scenario then ran against the stale schema, and the missing column
  # surfaced as a NoMethodError blamed on whichever work-engine service read
  # it: a required landing grader failing with a message pointing at the work
  # engine instead of at its own database.
  it "reloads its database when the schema it was built from has moved on" do
    db_path = File.join(root, "storage", "test#{simulator_db_suffix}.sqlite3")
    # The example only needs a built simulator database to age. An earlier
    # example in the same pass has usually left one behind, and booting the
    # simulator again just to recreate it costs a full Rails boot; build it
    # only when it is missing or was never stamped with a schema.
    unless simulator_database_built?(db_path)
      _stdout, stderr, status = run_simulator("spec/fixtures/work_engine_simulations/single_initial_success.yml")
      expect(status).to be_success, stderr
    end
    expect(File.exist?(db_path)).to be(true)
    SQLite3::Database.new(db_path) do |db|
      db.execute("UPDATE ar_internal_metadata SET value = ? WHERE key = 'schema_sha1'", [ "0" * 40 ])
    end

    stdout, stderr, status = run_simulator("spec/fixtures/work_engine_simulations/single_initial_success.yml")

    expect(status).to be_success, stderr
    expect(stdout).to include("single initial success: success")
    expect(stderr).to include("was built from a different db/schema.rb")
    recorded = SQLite3::Database.new(db_path) do |db|
      db.get_first_value("SELECT value FROM ar_internal_metadata WHERE key = 'schema_sha1'")
    end
    expect(recorded).not_to eq("0" * 40)
  end

  it "returns usage errors for extra arguments" do
    stdout, stderr, status = run_simulator("one.yml", "two.yml")

    expect(status.exitstatus).to eq(2)
    expect(stdout).to be_empty
    expect(stderr).to include("usage: bin/simulator")
  end
end
