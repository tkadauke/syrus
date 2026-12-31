module Admin
  # Read-only, windowed bulk export of the facts a delivery-flow dashboard is
  # built from: Job lifecycle spans, Run timing and outcomes, and the
  # repositories they belong to. Served at GET /api/v1/admin/flow_export/:dataset
  # for external pollers (for example a sitehost schedule) that page through a
  # dataset with `after`/`before` and keep their own copy.
  #
  # Every windowed dataset is keyed by a primary-key range: `after` is
  # exclusive, `before` inclusive, and a window may span at most the dataset's
  # `max_span` ids. Keying on ids rather than timestamps keeps each request an
  # index range scan and lets a poller fetch many windows in parallel. Rows are
  # compact arrays in `columns` order; times are epoch seconds (UTC).
  #
  # `spans` is derived from Job state transitions (`state_transitions`, whose
  # ids are the window): each transition closes the span its Job's previous
  # transition opened and opens one for the state it entered. The closed span
  # takes the previous transition's `to_state`, not this transition's
  # `from_state`: concurrent writers occasionally record the same move twice
  # (blocked_by_epic -> queued, then blocked_by_epic -> queued again), and
  # trusting the stale `from_state` would leave the first span open forever.
  # A span is identified by (job_id, state, entered_at), so a poller that
  # upserts on that key turns an open span (left_at nil) into a closed one when
  # a later window closes it. `opened_by` is the transition id that opened the
  # span (0 when the span began at Job creation); its maximum is a poller's
  # resume cursor.
  class FlowExport
    VERSION = 1

    class UnknownDataset < StandardError; end
    class InvalidWindow < StandardError; end

    DATASETS = {
      "repositories" => { windowed: false },
      "jobs" => { windowed: true, max_span: 10_000 },
      "spans" => { windowed: true, max_span: 50_000 },
      "runs" => { windowed: true, max_span: 5_000 }
    }.freeze

    COLUMNS = {
      "repositories" => %w[id name],
      "jobs" => %w[id repository_id kind investigation state closure_reason created_at finished_at],
      "spans" => %w[opened_by job_id repository_id state entered_at left_at],
      "runs" => %w[id job_id repository_id workflow_id step_kind trigger_kind iteration state
                   created_at started_at finished_at agent name]
    }.freeze

    NAME_LIMIT = 120

    def initialize(dataset:, after: nil, before: nil)
      @dataset = dataset.to_s
      @definition = DATASETS[@dataset] or
        raise UnknownDataset, I18n.t("api.admin.flow_export.unknown_dataset", dataset: @dataset, known: DATASETS.keys.join(", "))
      parse_window!(after, before) if @definition[:windowed]
    end

    def as_json(*)
      {
        v: VERSION,
        dataset: @dataset,
        after: @after,
        before: @before,
        columns: COLUMNS.fetch(@dataset),
        rows: rows
      }.compact
    end

    private

    def parse_window!(after, before)
      @after = integer(after)
      @before = integer(before)
      max = @definition.fetch(:max_span)
      valid = @after && @before && @after >= 0 && @before > @after && (@before - @after) <= max
      raise InvalidWindow, I18n.t("api.admin.flow_export.invalid_window", max: max) unless valid
    end

    def integer(value)
      Integer(value.to_s, 10)
    rescue ArgumentError
      nil
    end

    def window = (@after + 1)..@before

    def rows
      send(:"#{@dataset}_rows")
    end

    def repositories_rows
      Repository.order(:id).pluck(:id, :owner, :name).map { |id, owner, name| [ id, "#{owner}/#{name}" ] }
    end

    def jobs_rows
      Job.where(id: window).order(:id)
        .pluck(:id, :repository_id, :kind, :investigation, :state, :closure_reason, :created_at, :finished_at)
        .map { |row| row[0..5] + [ epoch(row[6]), epoch(row[7]) ] }
    end

    def spans_rows
      transitions = StateTransition.where(subject_type: "Job", id: window).order(:id)
        .pluck(:id, :subject_id, :from_state, :to_state, :created_at)
      return [] if transitions.empty?

      job_ids = transitions.map(&:second).uniq
      jobs = Job.where(id: job_ids).pluck(:id, :repository_id, :created_at).index_by(&:first)
      previous = previous_transitions(job_ids)

      transitions.each_with_object([]) do |(id, job_id, from_state, to_state, at), out|
        job = jobs[job_id] or next
        prior_id, prior_state, prior_at = previous.fetch(job_id) { [ 0, from_state, job[2] ] }
        out << [ prior_id, job_id, job[1], prior_state, epoch(prior_at), epoch(at) ] unless prior_state == "closed"
        out << [ id, job_id, job[1], to_state, epoch(at), nil ] unless to_state == "closed"
        previous[job_id] = [ id, to_state, at ]
      end
    end

    # The latest transition before this window for each Job, so the first
    # transition inside the window knows when the state it leaves began.
    def previous_transitions(job_ids)
      ids = StateTransition.where(subject_type: "Job", subject_id: job_ids)
        .where(StateTransition.arel_table[:id].lteq(@after))
        .group(:subject_id).maximum(:id).values
      return {} if ids.empty?

      StateTransition.where(id: ids).pluck(:subject_id, :id, :to_state, :created_at)
        .to_h { |job_id, id, to_state, at| [ job_id, [ id, to_state, at ] ] }
    end

    def runs_rows
      Run.where(id: window).left_joins(:step).joins(:job).order("runs.id")
        .pluck(
          "runs.id", "runs.job_id", "jobs.repository_id", "steps.workflow_id", "steps.kind", "runs.trigger_kind",
          "steps.iteration", "runs.state", "runs.created_at", "runs.started_at", "runs.finished_at",
          Arel.sql("CASE WHEN runs.input_tokens IS NOT NULL OR runs.agent_turns IS NOT NULL THEN 1 ELSE 0 END"),
          Arel.sql(step_name_sql)
        )
        .map do |row|
          row[0..7] + [ epoch(row[8]), epoch(row[9]), epoch(row[10]), row[11].to_i, row[12]&.to_s&.first(NAME_LIMIT) ]
        end
    end

    def step_name_sql
      if ActiveRecord::Base.connection.adapter_name.match?(/mysql/i)
        "JSON_UNQUOTE(JSON_EXTRACT(steps.details, '$.name'))"
      else
        "json_extract(steps.details, '$.name')"
      end
    end

    def epoch(time)
      time&.to_i
    end
  end
end
