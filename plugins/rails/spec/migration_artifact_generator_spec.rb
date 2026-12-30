require "rails_helper"
require "tmpdir"
require_relative "support/migration_workspace"

RSpec.describe SyrusRails::MigrationArtifactGenerator do
  include MigrationWorkspace

  let(:workflow) { Factories.job_with_run.workflows.sole }
  let(:path) { "db/migrate/20261022000001_create_widgets.rb" }
  let(:plugin_path) { "plugins/agent_memory/db/migrate/20261022000003_create_memories.rb" }
  let(:base_schema) do
    <<~RUBY
      ActiveRecord::Schema[8.1].define do
        create_table "users" do |t|
          t.string "email"
        end
      end
    RUBY
  end

  before do
    @workspace = Pathname.new(Dir.mktmpdir("migration-artifacts"))
    install_app(@workspace, schema: base_schema)
  end

  after { FileUtils.remove_entry(@workspace) if @workspace&.exist? }

  def generator
    described_class.new(workspace: @workspace, workflow: workflow, runner: MigrationWorkspace::LocalRunner)
  end

  def migrate(file = path, body: "create_table :widgets")
    commit_base(@workspace, workflow)
    stage(file, body)
    generator.generate(file)
  end

  def stage(file, body)
    name = File.basename(file, ".rb").split("_", 2).last.camelize
    add_migration(@workspace, file, <<~RUBY)
      class #{name} < ActiveRecord::Migration[8.1]
        def up
          #{body}
        end
      end
    RUBY
  end

  def created(root = @workspace)
    JSON.parse(root.join("created").read)
  end

  def with_env(key, value)
    previous = ENV[key]
    value.nil? ? ENV.delete(key) : ENV[key] = value
    yield
  ensure
    previous.nil? ? ENV.delete(key) : ENV[key] = previous
  end

  it "returns the correctly attributed result after applying multiple migrations in order" do
    commit_base(@workspace, workflow)
    second = "db/migrate/20261022000002_add_account.rb"
    stage(second, "add_column :widgets, :account_id, :integer")
    stage(path, "create_table :widgets")

    result = generator.generate(second)
    expect(result).to include("migration_name" => "AddAccount", "status" => "success")
    expect(result.dig("before", "tables", 0, "columns").pluck("name")).not_to include("account_id")
    expect(result.dig("after", "tables", 0, "columns").pluck("name")).to include("account_id")
  end

  it "discovers root and nested migrations through a real Git pathspec" do
    commit_base(@workspace, workflow)
    stage(path, "create_table :widgets")
    stage(plugin_path, "create_table :memories")

    expect(generator.generate(path)).to include("status" => "success")
    expect(created.fetch("migrations")).to eq([ path, plugin_path ].map { |file| @workspace.join(file).to_s })
  end

  it "uses unique disposable SQLite database names for parallel generators" do
    expect(migrate).to include("status" => "success")
    first = created.fetch("urls").fetch("PRIMARY_DATABASE_URL")
    expect(generator.generate(path)).to include("status" => "success")
    second = created.fetch("urls").fetch("PRIMARY_DATABASE_URL")

    expect([ first, second ]).to all(start_with("sqlite3:"))
    expect(File.basename(first)).not_to eq(File.basename(second))
  end

  it "rejects a non-local server database target" do
    @workspace.join("config/database.yml").write("default:\n  adapter: postgresql\n")
    with_env("SYRUS_RAILS_ARTIFACT_DATABASE_URL", "postgresql://db.example.com/template") do
      expect(migrate).to include(status: "error", stage: "setup")
      expect(@workspace.join("created")).not_to exist
    end
  end

  it "parses Rails database.yml containing ERB execution and interpolation tags without evaluating them" do
    @workspace.join("config/database.yml").write(<<~YAML)
      default: &default
        adapter: sqlite3
        pool: <%= ENV.fetch("DB_POOL") { ENV.fetch("RAILS_MAX_THREADS") { 10 } } %>

      <% dev_db = ENV.fetch("SYRUS_DEV_DB_PREFIX", "development") %>
      <%
        other = `touch #{@workspace.join("erb_evaluated")}`
      %>
      development:
        primary:
          <<: *default
          database: storage/<%= dev_db %>.sqlite3
        cache:
          <<: *default
          database: storage/<%= dev_db %>_cache.sqlite3
          migrations_paths: db/cache_migrate
    YAML

    expect(migrate).to include("status" => "success")
    urls = created.fetch("urls")
    expect(urls.keys).to contain_exactly("PRIMARY_DATABASE_URL", "CACHE_DATABASE_URL")
    expect(urls.values).to all(start_with("sqlite3:"))
    expect(@workspace.join("erb_evaluated")).not_to exist
  end

  it "still reports malformed non-ERB database configuration as a generation error" do
    @workspace.join("config/database.yml").write("development:\n  primary: [unterminated\n")

    expect(migrate).to include(status: "error", stage: "setup")
    expect(@workspace.join("created")).not_to exist
  end

  it "redirects every configured database, including nonstandard secondaries, to distinct sandboxes" do
    @workspace.join("config/database.yml").write(<<~YAML)
      development:
        primary:
          adapter: sqlite3
          database: storage/development.sqlite3
        analytics:
          adapter: sqlite3
          database: storage/analytics.sqlite3
    YAML
    result = migrate(body: <<~RUBY)
      configured = ActiveRecord::Base.configurations.configs_for(env_name: Rails.env)
      abort "missing analytics sandbox" unless configured.any? { |config| config.name == "analytics" }
      create_table :widgets
    RUBY
    expect(result).to include("status" => "success")
    urls = created.fetch("urls")
    expect(urls.fetch("PRIMARY_DATABASE_URL")).not_to eq(urls.fetch("ANALYTICS_DATABASE_URL"))
    expect(created.fetch("databases")).to match_array(urls.values.map { |url| URI.parse(url).path.delete_prefix("/") })
    expect(created.fetch("tasks")).to include("db:schema:load:primary")
  end

  it "emits an explicit generation error when migration execution fails" do
    result = migrate(body: 'abort "fixture failure"')
    expect(result).to include(status: "error", stage: "execution", message: a_string_including("fixture failure"))
    expect(@workspace.join("dropped")).to exist
  end

  it "reports cleanup failures separately from successful migration execution" do
    @workspace.join("deny-drop").write("")
    result = migrate
    expect(result).to include(status: "error", stage: "cleanup")
    expect(result[:message]).to include("permission denied")
  end

  it "uses a cumulative schema diff when disposable database creation is unavailable" do
    commit_base(@workspace, workflow)
    stage(path, "create_table :widgets")
    @workspace.join("db/schema.rb").write(base_schema.sub("users", "widgets"))
    @workspace.join("config/database.yml").write("default:\n  adapter: postgresql\n")

    with_env("SYRUS_RAILS_ARTIFACT_DATABASE_URL", nil) do
      result = generator.generate(path)
      expect(result[:status]).to eq("cumulative_fallback"), result.inspect
      expect(result[:cumulative]).to be(true)
    end
  end

  it "compares normalized structure.sql dumps for a structure-only fallback" do
    @workspace.join("db/schema.rb").delete
    @workspace.join("db/structure.sql").write("-- base\nCREATE TABLE accounts (id bigint);\n")
    commit_base(@workspace, workflow)
    stage(path, "create_table :widgets")
    @workspace.join("db/structure.sql").write("-- head\nCREATE TABLE widgets (id bigint);\n")
    @workspace.join("config/database.yml").write("default:\n  adapter: postgresql\n")

    with_env("SYRUS_RAILS_ARTIFACT_DATABASE_URL", nil) do
      result = generator.generate(path)
      expect(result[:status]).to eq("cumulative_fallback"), result.inspect
      expect(result.dig(:before, :structure)).to eq([ "CREATE TABLE accounts (id bigint)" ])
      expect(result.dig(:after, :structure)).to eq([ "CREATE TABLE widgets (id bigint)" ])
    end
  end

  it "loads a base structure.sql through the adapter schema task when a sandbox is available" do
    @workspace.join("db/schema.rb").delete
    @workspace.join("db/structure.sql").write("CREATE TABLE accounts (id integer);")
    expect(migrate(body: "add_column :accounts, :name, :string")).to include("status" => "success")
    expect(created).to include("format" => "sql", "schema" => "structure.sql", "tasks" => include("db:schema:load"))
    expect(@workspace.join("dropped")).to exist
  end

  it "executes the guarded create-table shape and introspects references, scalars, timestamps, and indexes" do
    commit_base(@workspace, workflow)
    file = "db/migrate/20261022080636_create_workflow_artifact_values.rb"
    add_migration(@workspace, file, <<~RUBY)
      class CreateWorkflowArtifactValues < ActiveRecord::Migration[8.1]
        def up
          return if table_exists?(:workflow_artifact_values)
          create_table :workflow_artifact_values do |t|
            t.references :workflow, null: false, index: true
            t.string :name, null: false
            t.text :value
            t.timestamps
          end
          add_index :workflow_artifact_values, [:workflow_id, :name], unique: true
        end
      end
    RUBY
    result = generator.generate(file)
    expect(result).to include("status" => "success")
    table = result.dig("after", "tables", 0)
    expect(table.fetch("columns").map { |column| column.fetch("name") }).to include("workflow_id", "name", "value", "created_at", "updated_at")
    expect(table.fetch("indexes")).to include(hash_including("columns" => [ "workflow_id" ]), hash_including("columns" => [ "workflow_id", "name" ], "unique" => true))
  end

  it "runs database cleanup when migration execution fails" do
    result = migrate(body: "exit 23")
    expect(result).to include(status: "error", stage: "execution", message: a_string_including("23"))
    expect(@workspace.join("dropped")).to exist
    expect(@workspace.join("pending-drop")).not_to exist
    expect(Pathname.new(URI.parse(created.fetch("urls").fetch("PRIMARY_DATABASE_URL")).path)).not_to exist
  end

  it "marks data-only results explicitly in the child protocol" do
    result = migrate(body: 'execute "UPDATE users SET email = NULL"')
    expect(result).to include("status" => "no_schema_changes", "before" => { "tables" => [] }, "after" => { "tables" => [] })
  end

  it "captures references, indexes, timestamps, and check constraints from Active Record catalog APIs" do
    result = migrate(body: <<~RUBY)
      create_table :widgets do |t|
        t.references :user, foreign_key: true, index: true
        t.timestamps
        t.check_constraint "user_id > 0", name: "positive_user"
      end
    RUBY
    expect(result).to include("status" => "success")
    table = result.dig("after", "tables", 0)
    expect(table.fetch("columns").pluck("name")).to include("user_id", "created_at", "updated_at")
    expect(table.fetch("indexes")).to include(include("columns" => [ "user_id" ]))
    expect(table.fetch("foreign_keys")).to include(include("from_column" => "user_id", "to_table" => "users"))
    expect(table.fetch("check_constraints")).to include(include("name" => "positive_user", "expression" => "user_id > 0"))
  end

  it "reduces catalog snapshots to structurally changed tables" do
    schema = @workspace.join("db/schema.rb")
    schema.write(<<~RUBY)
      ActiveRecord::Schema[8.1].define do
        create_table "accounts" do |t|
          t.string "name"
        end
        create_table "users" do |t|
          t.string "email"
        end
      end
    RUBY
    commit_base(@workspace, workflow)
    stage(path, "add_column :users, :account_id, :integer")
    schema.write(schema.read.sub('t.string "email"', 't.integer "account_id"'))
    @workspace.join("config/database.yml").write("default:\n  adapter: postgresql\n")

    with_env("SYRUS_RAILS_ARTIFACT_DATABASE_URL", nil) do
      payload = generator.generate(path)
      expect(payload).to include(status: "cumulative_fallback")
      expect(payload.dig(:before, :tables).pluck(:name)).to eq([ "users" ])
      expect(payload.dig(:after, :tables).pluck(:name)).to eq([ "users" ])
    end
  end

  it "attributes an exposed plugin migration to the root Rails application with a repository-relative identity" do
    install_app(@workspace, schema: base_schema, paths: [ "db/migrate", File.dirname(plugin_path) ])
    expect(migrate(plugin_path, body: "create_table :memories")).to include("migration_name" => "CreateMemories")
    expect(created.fetch("migrations")).to eq([ @workspace.join(plugin_path).to_s ])
    expect(@workspace.join("dropped")).to exist
  end

  it "uses each explicit nested Rails application's schema, configuration, executable, and migration namespace" do
    shop = @workspace.join("apps/shop")
    install_app(shop, schema: base_schema.sub("users", "orders"))
    install_app(@workspace.join("apps/billing"), schema: base_schema)
    @workspace.join("config/database.yml").write("invalid: [")
    file = "apps/shop/db/migrate/20261022000004_add_total.rb"

    expect(migrate(file, body: "add_column :orders, :total, :integer")).to include("migration_name" => "AddTotal")
    expect(created(shop).fetch("migrations")).to eq([ @workspace.join(file).to_s ])
    expect(shop.join("dropped")).to exist
  end

  it "keeps duplicate migration basenames in independent applications distinct" do
    roots = %w[first second].map { |name| @workspace.join("apps", name) }
    roots.each { |root| install_app(root, schema: base_schema) }
    commit_base(@workspace, workflow)
    files = roots.map { |root| root.join("db/migrate/20261022000005_create_events.rb").relative_path_from(@workspace).to_s }
    files.each { |file| stage(file, "create_table :events") }

    roots.zip(files).each do |root, file|
      expect(generator.generate(file)).to include("migration_name" => "CreateEvents")
      expect(created(root).fetch("migrations")).to eq([ @workspace.join(file).to_s ])
    end
  end

  it "requires the booted owning application to expose a nested migration path" do
    commit_base(@workspace, workflow)
    stage(path, 'File.write("ran", "")')
    stage(plugin_path, "create_table :memories")

    expect(generator.generate(plugin_path)).to include(status: "error", stage: "execution")
    expect(@workspace.join("ran")).not_to exist
  end

  it "does not guess root ownership for a nested migration when application boot is unavailable" do
    @workspace.join("config/database.yml").write("default:\n  adapter: postgresql\n")
    with_env("SYRUS_RAILS_ARTIFACT_DATABASE_URL", nil) do
      result = migrate(plugin_path)
      expect(result).to include(status: "error", stage: "fallback", migration_name: File.basename(plugin_path, ".rb"))
    end
  end
end
