RSpec.shared_context "browser review workspace" do
  let(:workspace_path) { Pathname.new(Dir.mktmpdir("browser-review")) }

  after { FileUtils.remove_entry(workspace_path) if workspace_path.exist? }

  def commit_review_files(files, base: "origin/main", parent_path: "parent.html.erb")
    git = ->(*args) { GitRunner.new.run(*args, chdir: workspace_path.to_s) }
    git.call("init", "-q")
    git.call("config", "user.name", "Reviewer")
    git.call("config", "user.email", "reviewer@example.com")
    git.call("commit", "--allow-empty", "-qm", "base")
    git.call("branch", "origin/main")
    if base != "origin/main"
      workspace_path.join(parent_path).dirname.mkpath
      workspace_path.join(parent_path).write("parent")
      git.call("add", parent_path)
      git.call("commit", "-qm", "parent")
      git.call("branch", base)
    end
    files.each do |path, contents|
      destination = workspace_path.join(path)
      destination.dirname.mkpath
      destination.write(contents)
      git.call("add", path)
    end
    git.call("commit", "-qm", "review changes")
  end
end
