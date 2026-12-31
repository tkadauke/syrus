module Incidents
  # Keep reports and human-signed prevention evidence distinct, even when
  # an incident has reopened since its last review.
  class RelatedIncidents
    LIVE = %w[active mitigated].freeze

    def initialize(facts, query: nil, title: nil, path: nil, component: nil, work: nil)
      @facts = facts
      @query = SharedText.redact(query.to_s).strip
      @title = SharedText.redact(title)
      @terms = words(@query).take(128)
      @areas = { "path" => path, "component" => component }.compact_blank
      @work = work
    end

    def page(scope, offset: 0, limit: 5, active_only: false)
      results = []
      scope.canonical.find_in_batches(batch_size: 100) do |records|
        matches(records, active_only).each { |row| results << [ -row[:score], -row[:id] ] }
        results.sort!
        results = results.take(offset + limit)
      end
      ids = results.drop(offset).map { |_, id| -id }
      return [] if ids.empty?

      # Recheck the short list after ranking, including live target access.
      Incident.uncached do
        current = matches(scope.canonical.where(id: ids).to_a, active_only).index_by { |row| row[:id] }
        ids.filter_map { |id| current[id]&.except(:score, :id) }
      end
    end

    private

    def matches(records, active_only)
      ids = records.map(&:id)
      states = SearchFacts.states(records)
      lessons = active_only ? {} : SearchFacts.lessons(ids)
      links = @facts.links(ids, @work ? WorkLink::RELATIONS.keys : @areas.keys) if @work || @areas.any?
      records.filter_map do |record|
        live = LIVE.include?(states[record.id]) && !record.planned?
        next if active_only && !live

        row = match(record, links ? links[record.id] : [], lessons.fetch(record.id, []))
        row&.merge(state: states[record.id], active_report: live)
      end
    end

    def words(text)
      text.downcase.scan(/[[:alnum:]]+/).uniq - %w[the and for with from are this that]
    end

    def area_match?(type, text)
      needle = @areas[type]
      return false unless needle
      return true if text.to_s.casecmp?(needle)

      text.to_s.split(/[\s,;]+/).any? do |part|
        part.casecmp?(needle) || (type == "path" && needle.start_with?("#{part.delete_suffix('/')}/"))
      end
    end

    def match(record, links, lessons)
      reasons = []
      title = SharedText.redact(record.title)
      reasons << "exact" if title.casecmp?(@title.to_s) || [ record.display_id, record.slug, title ].any? { |text| text.casecmp?(@query) }
      links.each do |link|
        reasons << "work" if @work && "#{link.target_type}-#{link.target_ref}".casecmp?(@work)
        reasons << link.target_type if area_match?(link.target_type, link.target_ref.partition(":").last)
      end
      work_link = reasons.intersect?(%w[path component work])
      symptoms = SharedText.redact(record.intake.to_h["symptoms"]).to_s
      impact = SharedText.redact(record.impact || record.objective).to_s
      overlap = @terms & words([ title, symptoms, impact ].join(" "))
      reasons << "title" if (@terms & words(title)).any?
      reasons << "symptom" if (@terms & words("#{symptoms} #{impact}")).any?
      lesson = lessons.find do |fields|
        areas = @areas.keys.select { |type| area_match?(type, fields[type.pluralize]) }
        reasons.concat(areas)
        areas.any? || @terms.intersect?(words(fields.values.join(" ")))
      end
      reasons << "signed_lesson" if lesson
      return if reasons.empty?

      score = overlap.size.clamp(0, 20)
      score += 200 if reasons.intersect?(%w[exact work])
      score += 80 if reasons.include?("path")
      score += 40 if reasons.include?("component")
      score += 25 if lesson
      suffix = work_link ? "?work=1#timeline" : ("?review=1#timeline" if lesson)
      { id: record.id, display_id: record.display_id, title: title, level: record.level,
        web_path: "#{record.web_path}#{suffix}", reasons: reasons.uniq, score: score,
        snippet: [ symptoms, impact ].find { |text| @terms.intersect?(words(text)) }&.truncate(180),
        signed_lesson: lesson&.dig("lesson")&.truncate(240),
        review_path: ("#{record.web_path}?review=1#timeline" if lesson) }.compact
    end
  end
end
