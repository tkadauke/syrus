require "rails_helper"

RSpec.describe JobAttachmentContext do
  let_it_be(:job) { Factories.job }

  it "downloads uploaded files into tmp/attachments and appends prompt context" do
    upload = job.job_attachments.build(attachment_type: "uploaded_file")
    upload.file.attach(
      io: StringIO.new("mockup notes"),
      filename: "Mockup Notes.md",
      content_type: "text/markdown"
    )
    upload.save!

    Dir.mktmpdir do |dir|
      prompt = described_class.new(job: job, workspace_path: dir).apply_to("Original prompt")
      path = Dir[File.join(dir, "tmp/attachments/*")].first

      expect(File.read(path)).to eq("mockup notes")
      expect(prompt).to include("# Job Attachments")
      expect(prompt).to include("- Mockup Notes.md (text/markdown): tmp/attachments/#{File.basename(path)}")
    end
  end

  # Regression: every agent turn materializes the attachments again. The first
  # copy was visible to git, so the end-of-implement commit swept it into the
  # PR, and the next (metadata-only) turn found the name taken and wrote an
  # "index-2.html" that tripped the metadata-only workspace guard.
  it "keeps attachments out of git and reuses an identical copy on a later turn" do
    upload = job.job_attachments.build(attachment_type: "uploaded_file")
    upload.file.attach(io: StringIO.new("<p>mockup</p>"), filename: "index.html", content_type: "text/html")
    upload.save!

    Dir.mktmpdir do |dir|
      system("git", "init", "-q", dir, exception: true)
      2.times { described_class.new(job: job, workspace_path: dir).apply_to("Prompt") }

      expect(Dir.children(File.join(dir, "tmp/attachments"))).to eq([ "index.html" ])
      expect(`git -C #{dir} status --porcelain`).to be_empty
      expect(File.read(File.join(dir, ".git/info/exclude"))).to include("/tmp/attachments/")
    end
  end

  it "still writes a numbered copy when a different file has the same name" do
    upload = job.job_attachments.build(attachment_type: "uploaded_file")
    upload.file.attach(io: StringIO.new("new"), filename: "index.html", content_type: "text/html")
    upload.save!

    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, "tmp/attachments"))
      File.write(File.join(dir, "tmp/attachments/index.html"), "old")
      described_class.new(job: job, workspace_path: dir).apply_to("Prompt")

      expect(File.read(File.join(dir, "tmp/attachments/index-2.html"))).to eq("new")
    end
  end

  # Production: a main-branch repair's implement step crashed with
  # NoMethodError on an uploaded-file attachment that had no file.
  it "notes an uploaded-file attachment whose file is gone instead of raising" do
    upload = job.job_attachments.build(attachment_type: "uploaded_file")
    upload.file.attach(io: StringIO.new("notes"), filename: "notes.md", content_type: "text/markdown")
    upload.save!
    upload.file.purge

    Dir.mktmpdir do |dir|
      prompt = described_class.new(job: job, workspace_path: dir).apply_to("Original prompt")

      expect(prompt).to include("# Job Attachments")
      expect(prompt).to include("attachment ##{upload.id}: no longer available")
    end
  end

  it "leaves prompts unchanged when a Job has no attachments" do
    Dir.mktmpdir do |dir|
      prompt = described_class.new(job: job, workspace_path: dir).apply_to("Original prompt")

      expect(prompt).to eq("Original prompt")
      expect(File).not_to exist(File.join(dir, "tmp/attachments"))
    end
  end

  it "frames files attached from a preview panel mockup as reference material to adapt, not copy verbatim" do
    upload = job.job_attachments.build(attachment_type: "uploaded_file", source_url: "preview_panel_version:1")
    upload.file.attach(io: StringIO.new("<h1>hi</h1>"), filename: "index.html", content_type: "text/html")
    upload.save!

    Dir.mktmpdir do |dir|
      prompt = described_class.new(job: job, workspace_path: dir).apply_to("Original prompt")

      expect(prompt).to include("Treat them as reference")
      expect(prompt).to include("rather than copying the markup or files verbatim")
    end
  end

  it "does not add the mockup framing note for ordinary uploaded files" do
    upload = job.job_attachments.build(attachment_type: "uploaded_file")
    upload.file.attach(io: StringIO.new("mockup notes"), filename: "notes.md", content_type: "text/markdown")
    upload.save!

    Dir.mktmpdir do |dir|
      prompt = described_class.new(job: job, workspace_path: dir).apply_to("Original prompt")

      expect(prompt).not_to include("Treat them as reference")
    end
  end

  it "raises a retryable storage failure when uploaded files cannot be downloaded" do
    upload = job.job_attachments.build(attachment_type: "uploaded_file")
    upload.file.attach(io: StringIO.new("mockup notes"), filename: "notes.md", content_type: "text/markdown")
    upload.save!
    allow_any_instance_of(ActiveStorage::Blob).to receive(:download).and_raise(Errno::ECONNREFUSED.new("minio:9000"))

    Dir.mktmpdir do |dir|
      expect {
        described_class.new(job: job, workspace_path: dir).apply_to("Original prompt")
      }.to raise_error(JobAttachmentContext::StorageUnavailable) do |error|
        expect(error.problem.code).to eq("storage_unavailable")
        expect(error.problem.retryable?).to be(true)
      end
    end
  end
end
