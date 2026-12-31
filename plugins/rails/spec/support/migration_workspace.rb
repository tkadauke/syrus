require "open3"

module MigrationWorkspace
  # The host process registry rejects the artifact kind. Execute the fixture
  # CLI directly at the subprocess boundary, preserving its output and status.
  class LocalRunner
    Capture = Data.define(:result, :stdout, :stderr)
    Result = Data.define(:exit_status) do
      def success? = exit_status == 0
      def timed_out? = false
    end

    def initialize(env:, command:, mounts:, **)
      # Keep unrelated database URLs from the host out of the fixture app.
      @env = ENV.keys.grep(/_DATABASE_URL\z/).index_with(nil).merge(env)
      @command, @directory = command, mounts.workdir
    end

    def capture
      stdout, stderr, status = Open3.capture3(@env, *@command, chdir: @directory)
      Capture.new(Result.new(status.exitstatus), stdout, stderr)
    end
  end

  def git(workspace, *args)
    output, status = Open3.capture2e("git", *args, chdir: workspace.to_s)
    raise output unless status.success?
  end

  def commit_base(workspace, workflow)
    git(workspace, "init", "-q")
    git(workspace, "add", ".")
    git(workspace, "-c", "user.name=Spec", "-c", "user.email=spec@example.org", "commit", "--no-gpg-sign", "-qm", "base")
    git(workspace, "update-ref", "refs/remotes/#{WorkflowWorkspace.new(workflow).base_ref}", "HEAD")
  end

  def add_migration(workspace, path, source)
    workspace.join(path).dirname.mkpath
    workspace.join(path).write(source)
    git(workspace, "add", path)
  end

  # Stand in for the target application's CLI. Run the generated child against
  # real Active Record catalogs without booting the host application.
  def install_app(root, schema:, paths: [ "db/migrate" ])
    %w[bin config db/migrate].each { |dir| root.join(dir).mkpath }
    root.join(".syrus.yml").write("project:\n  id: #{root.basename}\n  kind: rails_app\n")
    root.join("config/database.yml").write("default:\n  adapter: sqlite3\n")
    root.join("db/schema.rb").write(schema)
    root.join("bin/rails").write(<<~RUBY)
      #!#{RbConfig.ruby}
      require "json"
      urls = ENV.select { |key, _| key.end_with?("_DATABASE_URL") }
      case ARGV.first
      when "db:create"
        File.write("created", JSON.generate({
          tasks: ARGV, schema: File.basename(ENV.fetch("SCHEMA")), format: ENV.fetch("SCHEMA_FORMAT"),
          migrations: JSON.parse(ENV.fetch("SYRUS_ARTIFACT_MIGRATIONS")),
          databases: JSON.parse(ENV.fetch("SYRUS_ARTIFACT_DATABASES")),
          urls: urls
        }))
        File.write("pending-drop", "")
      when "db:drop"
        abort "permission denied" if File.exist?("deny-drop")
        File.rename("pending-drop", "dropped")
      when "runner"
        abort unless ENV.fetch("DATABASE_URL").start_with?("sqlite3:")
        require "active_record"
        module Rails; def self.env = "development"; end
        databases = urls.to_h { |key, url| [key.delete_suffix("_DATABASE_URL").downcase, { url: url }] }
        ActiveRecord::Base.configurations = { Rails.env => databases }
        ActiveRecord::Migrator.migrations_paths = #{paths.inspect}
        ActiveRecord::Base.establish_connection(ENV.fetch("DATABASE_URL"))
        if ENV.fetch("SCHEMA_FORMAT") == "sql"
          ActiveRecord::Base.connection.execute(File.read(ENV.fetch("SCHEMA")))
        else
          load ENV.fetch("SCHEMA")
        end
        load ARGV.fetch(1)
      end
    RUBY
    root.join("bin/rails").chmod(0o755)
  end
end
