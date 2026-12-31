require "rails_helper"
require "tmpdir"
require "delegate"

RSpec.describe Syrus::SchemaCache do
  let(:tasks) { ActiveRecord::Tasks::DatabaseTasks }
  let(:pool) { ActiveRecord::Base.connection_pool }
  let(:io) { StringIO.new }

  around do |example|
    Dir.mktmpdir { |dir| @dir = dir; example.run }
  end

  # A pool-shaped object whose schema cache is a private reflection over the
  # real test pool, so dumping and loading never replace the reflection the
  # rest of the suite shares. `dump!` normally re-establishes a temporary
  # pool per database; doing that here would swap out the connection that
  # holds the example's transaction.
  def isolated_pool(reflection = ActiveRecord::ConnectionAdapters::SchemaReflection.new(nil))
    bound = ActiveRecord::ConnectionAdapters::BoundSchemaReflection.new(reflection, pool)
    SimpleDelegator.new(pool).tap do |isolated|
      isolated.define_singleton_method(:schema_reflection) { reflection }
      isolated.define_singleton_method(:schema_cache) { bound }
    end
  end

  def dump_primary(path)
    allow(tasks).to receive(:cache_dump_filename).and_return(path)
    allow(tasks).to receive(:with_temporary_pool_for_each).and_yield(isolated_pool)
    described_class.dump!(env: "test", io: io)
  end

  def schema_queries
    queries = []
    callback = ->(*, payload) { queries << payload[:sql] if payload[:name] == "SCHEMA" }
    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { yield }
    queries
  end

  describe ".dump!" do
    it "dumps every Rails-managed database and skips the search database" do
      configs = ActiveRecord::Base.configurations.configs_for(env_name: "test")
      managed = configs.select { |config| config.database_tasks? && config.schema_dump }
      expect(described_class.dumpable_configs("test")).to match_array(managed)
      expect(managed.map(&:name)).to include("primary")
      expect(managed.map(&:name)).not_to include("search")

      path = File.join(@dir, "schema_cache.yml")
      expect(dump_primary(path)).to include(path)

      cache = ActiveRecord::ConnectionAdapters::SchemaCache._load_from(path)
      expect(cache.cached?("jobs")).to be(true)
      expect(cache.schema_version).to eq(pool.with_connection(&:schema_version))
    end

    it "removes the file of a database whose dump fails" do
      path = File.join(@dir, "schema_cache.yml")
      File.write(path, "stale")
      allow(tasks).to receive(:cache_dump_filename).and_return(path)
      allow(tasks).to receive(:with_temporary_pool_for_each).and_raise(ActiveRecord::ConnectionNotEstablished, "db down")

      expect(described_class.dump!(env: "test", io: io)).to eq([])
      expect(File).not_to exist(path)
      expect(io.string).to include("skipped primary: ActiveRecord::ConnectionNotEstablished: db down")
    end
  end

  describe "loading a dump" do
    it "answers column lookups from the dump without schema queries" do
      path = File.join(@dir, "schema_cache.yml")
      dump_primary(path)
      reflection = ActiveRecord::ConnectionAdapters::SchemaReflection.new(path)
      reflection.load!(pool)

      queries = schema_queries { reflection.columns_hash(pool, "jobs") }

      expect(reflection.cached?("jobs")).to be(true)
      expect(queries).to be_empty
    end

    it "ignores a dump whose schema version no longer matches and falls back to lazy loading" do
      expect(ActiveRecord::ConnectionAdapters::SchemaReflection.check_schema_cache_dump_version).to be(true)
      path = File.join(@dir, "schema_cache.yml")
      dump_primary(path)
      contents = File.read(path)
      stale_contents = contents.sub(/^(\s*version:).*$/, "\\1 '20000101000000'")
      expect(stale_contents).not_to eq(contents)
      File.write(path, stale_contents)

      reflection = ActiveRecord::ConnectionAdapters::SchemaReflection.new(path)
      # Rails uses Kernel#warn, which is silent when $VERBOSE is nil.
      enable_warnings do
        expect { reflection.load!(pool) }.to output(/Ignoring .*schema_cache\.yml because it has expired/).to_stderr
      end

      expect(reflection.cached?("jobs")).to be(false)
      expect(reflection.columns_hash(pool, "jobs")).to include("id")
    end
  end

  describe ".warm!" do
    def model(pool)
      Class.new(ApplicationRecord) do
        self.table_name = "jobs"
        define_singleton_method(:name) { "Job" }
        define_singleton_method(:connection_pool) { pool }
      end
    end

    it "defines attribute methods for models the dump covers" do
      path = File.join(@dir, "schema_cache.yml")
      dump_primary(path)
      warmed_model = model(isolated_pool(ActiveRecord::ConnectionAdapters::SchemaReflection.new(path)))
      expect(warmed_model.method_defined?(:slug)).to be(false)

      expect(described_class.warm!(models: [ warmed_model ], io: io)).to eq(1)
      expect(warmed_model.method_defined?(:slug)).to be(true)
    end

    it "leaves models lazy when there is no dump" do
      lazy_model = model(isolated_pool(ActiveRecord::ConnectionAdapters::SchemaReflection.new(File.join(@dir, "missing.yml"))))

      expect(described_class.warm!(models: [ lazy_model ], io: io)).to eq(0)
      expect(lazy_model.method_defined?(:slug)).to be(false)
    end

    it "never fails boot when the database cannot be reached" do
      unreachable = instance_double(ActiveRecord::ConnectionAdapters::ConnectionPool)
      allow(unreachable).to receive(:schema_reflection).and_raise(ActiveRecord::ConnectionNotEstablished, "db down")

      expect(described_class.warm!(models: [ model(unreachable) ], io: io)).to eq(0)
      expect(io.string).to include("could not warm Job: ActiveRecord::ConnectionNotEstablished: db down")
    end
  end
end
