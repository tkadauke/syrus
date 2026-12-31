require "rails_helper"

RSpec.describe GlobalSearch::JobIndex do
  let(:user) { Factories.user }
  let(:other_user) { Factories.user }
  let(:repo) { Factories.repository(user: user) }
  let(:other_repo) { Factories.repository(user: other_user) }

  before do
    allow(AppEvents).to receive(:broadcast)
    prepare_search_tables
  end

  it "upserts a job and finds it by title or body" do
    job = Factories.job_record(
      user: user,
      repository: repo,
      issue_number: 101,
      issue_title: "Improve landing queue search",
      issue_body: "Add the deployment checklist to searchable issue text."
    )

    described_class.upsert(job)

    title_results = described_class.search("landing")
    body_results = described_class.search("deployment")

    expect(title_results.first).to include(job_id: job.id)
    expect(title_results.first[:snippet]).to include("<mark>landing</mark>")
    expect(body_results.first).to include(job_id: job.id)
    expect(body_results.first[:snippet]).to include("<mark>deployment</mark>")
  end

  it "finds a job by proposer handle" do
    proposer = Factories.user(email_address: "adrian@example.com")
    job = Factories.job_record(user: user, repository: repo, proposer: proposer)
    described_class.upsert(job)

    expect(described_class.search("adrian").map { |row| row[:job_id] }).to eq([ job.id ])
  end

  it "replaces stale rows when the job changes" do
    job = Factories.job_record(
      user: user,
      repository: repo,
      issue_title: "Old searchable title",
      issue_body: "Old searchable body"
    )

    described_class.upsert(job)
    job.update!(issue_title: "New searchable title", issue_body: "New searchable body")
    described_class.upsert(job)

    expect(described_class.search("old")).to be_empty
    expect(described_class.search("new").map { |row| row[:job_id] }).to eq([ job.id ])
  end

  it "shares one row byte ceiling across title and body" do
    stub_const("SearchIndexWriteLimits::MAX_ROW_BYTES", 40)
    job = Factories.job_record(
      user: user,
      repository: repo,
      issue_title: "title #{'t' * 30}",
      issue_body: "body #{'b' * 100}"
    )

    described_class.upsert(job)
    fields = SearchRecord.connection.select_one("SELECT title, body FROM job_fts WHERE job_id = #{job.id}")
    expect(fields.fetch("title")).to start_with("title")

    expect(fields.values.sum(&:bytesize)).to be <= SearchIndexWriteLimits::MAX_ROW_BYTES
  end

  it "returns matching rows for authorization by the caller" do
    own_job = Factories.job_record(user: user, repository: repo, issue_title: "wal search scope")
    other_job = Factories.job_record(user: other_user, repository: other_repo, issue_title: "wal search scope")
    described_class.upsert(own_job)
    described_class.upsert(other_job)

    results = described_class.search("scope")

    expect(results.map { |row| row[:job_id] }).to contain_exactly(own_job.id, other_job.id)
  end

  it "matches unquoted words as independent AND terms" do
    matching_job = Factories.job_record(user: user, repository: repo, issue_title: "bar release foo")
    partial_job = Factories.job_record(user: user, repository: repo, issue_title: "foo only")
    described_class.upsert(matching_job)
    described_class.upsert(partial_job)

    results = described_class.search("foo bar")

    expect(results.map { |row| row[:job_id] }).to eq([ matching_job.id ])
  end

  it "preserves quoted phrases" do
    phrase_job = Factories.job_record(user: user, repository: repo, issue_title: "foo bar release")
    reordered_job = Factories.job_record(user: user, repository: repo, issue_title: "bar foo release")
    described_class.upsert(phrase_job)
    described_class.upsert(reordered_job)

    results = described_class.search('"foo bar"')

    expect(results.map { |row| row[:job_id] }).to eq([ phrase_job.id ])
  end

  it "mixes independent terms with quoted phrases" do
    matching_job = Factories.job_record(user: user, repository: repo, issue_title: "foo release bar baz")
    scattered_job = Factories.job_record(user: user, repository: repo, issue_title: "foo bar release baz")
    described_class.upsert(matching_job)
    described_class.upsert(scattered_job)

    results = described_class.search('foo "bar baz"')

    expect(results.map { |row| row[:job_id] }).to eq([ matching_job.id ])
  end

  it "treats hyphenated queries as FTS literals" do
    job = Factories.job_record(user: user, repository: repo, issue_title: "JOB-1 global search")
    described_class.upsert(job)

    results = described_class.search("JOB-1")

    expect(results.map { |row| row[:job_id] }).to eq([ job.id ])
  end

  it "treats uppercase FTS5 operator words as literal search terms" do
    queries = {
      "OR" => "OR release gate",
      "error AND" => "error AND escalation",
      "deploy NOT" => "deploy NOT rollback",
      "NEAR deploy" => "NEAR deploy notes"
    }
    jobs = queries.transform_values do |title|
      Factories.job_record(user: user, repository: repo, issue_title: title).tap { |job| described_class.upsert(job) }
    end

    queries.each_key do |query|
      expect(described_class.search(query).map { |row| row[:job_id] }).to include(jobs.fetch(query).id)
    end
  end

  it "orders more relevant matches first using BM25 rank" do
    weaker = Factories.job_record(user: user, repository: repo, issue_title: "needle deployment")
    stronger = Factories.job_record(user: user, repository: repo, issue_title: "needle needle needle deployment")
    described_class.upsert(weaker)
    described_class.upsert(stronger)

    results = described_class.search("needle")

    expect(results.map { |row| row[:job_id] }).to start_with(stronger.id, weaker.id)
    expect(results.first[:rank]).to be < results.second[:rank]
  end

  it "supports bounded result pagination" do
    newer = Factories.job_record(user: user, repository: repo, issue_title: "paged needle", created_at: 1.minute.ago)
    older = Factories.job_record(user: user, repository: repo, issue_title: "paged needle", created_at: 2.minutes.ago)
    described_class.upsert(newer)
    described_class.upsert(older)

    expect(described_class.search("needle", limit: 1, offset: 1).map { |row| row[:job_id] }).to eq([ older.id ])
  end

  it "parses FTS queries without quoting the whole search string" do
    matching = Factories.job_record(user: user, repository: repo, issue_title: "JOB-123 foo release bar baz")
    scattered = Factories.job_record(user: user, repository: repo, issue_title: "foo bar release baz JOB-123")
    missing = Factories.job_record(user: user, repository: repo, issue_title: "foo bar baz JOB-456")
    [ matching, scattered, missing ].each { |job| described_class.upsert(job) }

    expect(described_class.search('foo "bar baz" JOB-123').pluck(:job_id)).to eq([ matching.id ])
  end

  it "parses input with no searchable tokens into an empty phrase, which is valid FTS5 and matches nothing" do
    described_class.upsert(Factories.job_record(user: user, repository: repo, issue_title: "Indexed title"))

    expect(described_class.search('"')).to be_empty
    expect(described_class.search("   ")).to be_empty
  end

  def prepare_search_tables
    SearchRecord.connection.execute("DROP TABLE IF EXISTS job_fts")
    SearchRecord.connection.execute(<<~SQL)
      CREATE VIRTUAL TABLE job_fts
      USING fts5(
        title,
        body,
        job_id UNINDEXED,
        user_id UNINDEXED,
        repository_id UNINDEXED,
        state UNINDEXED,
        created_at UNINDEXED,
        tokenize = 'porter unicode61'
      )
    SQL
  end
end
