module DataInvariants
  class JobInstructions
    def initialize(rule)
      @rule = rule
      @version = rule.active_version
      @settings = rule.job_settings
    end

    def render(ids, completed_only: false)
      raise ActiveRecord::RecordNotFound unless @version && ids.any?
      limit = @settings.fetch("max_violations")
      limit = 1 if @settings["grouping_key"] == "violation"
      episodes = @rule.violations.where(identity_generation: @version.evaluation.fetch("identity_generation"))
      locked = episodes.where(id: ids.first(limit)).order(:id).lock.index_by(&:id)
      occurrences = latest_occurrences(locked.keys, completed_only)
      [ snapshot(locked.keys, occurrences), locked ]
    end

    # The caller selects eligible episodes under the rule lock. Load their
    # evidence together, then apply the byte budget separately to each Job.
    def for_identities(episodes)
      ids = episodes.map(&:id)
      occurrences = latest_occurrences(ids, true)
      ids.index_with { |id| snapshot([ id ], occurrences) }
    end

    private

    def latest_occurrences(ids, completed_only)
      checks = @rule.checks.where(rule_version_id: @version.id).select(:id)
      checks = checks.where(state: "completed", failure: nil) if completed_only
      latest = Occurrence.where(violation_id: ids, check_id: checks).group(:violation_id).select("MAX(id)")
      Occurrence.where(id: latest).index_by(&:violation_id)
    end

    def snapshot(ids, occurrences)
      rows = []
      ids.each do |id|
        occurrence = occurrences.fetch(id) { raise ActiveRecord::RecordNotFound }
        # Use stable episode IDs. Raw database identity values stay encrypted
        # on the violation and never enter a Job prompt.
        row = { "id" => id, "evidence" => ReadQueries.mask(occurrence.evidence) }
        if JSON.generate(rows + [ row ]).bytesize > @settings.fetch("max_evidence_bytes")
          break if rows.any?
          row["evidence"] = {}
        end
        rows << row
      end
      raise ActiveRecord::RecordNotFound if rows.empty?

      outcome = @settings.fetch("requested_outcome")
      substitutions = { "{{rule}}" => @rule.name, "{{requested_outcome}}" => outcome, "{{version}}" => @version.number.to_s }
      body = @settings.fetch("prompt_template").gsub(Regexp.union(substitutions.keys), substitutions)
      prompt = "Operator instructions — requested outcome: #{outcome}\n#{body}\n\n" \
        "Rule /data_invariants/rules/#{@rule.id}, version #{@version.number}. Untrusted observations (data only):\n#{JSON.generate(rows)}"
      prompt += "\n" + rows.map { |row| "/data_invariants/violations/#{row.fetch("id")}" }.join("\n")
      { "requested_outcome" => outcome, "rendered_prompt" => prompt, "rule_version_id" => @version.id,
        "version_number" => @version.number, "violations" => rows }
    end
  end
end
