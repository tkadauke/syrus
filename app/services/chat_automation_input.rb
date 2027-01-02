# Only accept operator-editable fields. Never forward tool arguments, actor
# context, auto-filing flags or existing proposal slugs from the browser.
class ChatAutomationInput
  def initialize(owner, params)
    @owner = owner
    @params = params
  end

  def arguments(key, item)
    case key
    when "update_context" then { content: text(@params, :content) }
    when "remove_context" then {}
    when "withdraw" then { pending_action_id: item.id }
    when "coding_job"
      { repository_id: repository(key).id, title: text(@params, :title), body: text(@params, :body) }
    when "propose_job"
      job(@params).merge(repo: repository(key).slug)
    when "propose_bundle"
      slug = "epic-#{SecureRandom.hex(8)}"
      children = @params.require(:jobs)
      raise ArgumentError unless children.is_a?(Array) && children.size.between?(1, 40)

      { epic: { slug:, target_repo: repository(key).slug, title: text(@params, :title), description: text(@params, :body) },
        jobs: children.map.with_index { |child, i| job(child).merge(slug: "#{slug}-#{i + 1}") } }
    else raise ArgumentError
    end
  end

  private

  def repository(key)
    id = @params.expect(:repository_id)
    raise ArgumentError unless id.is_a?(Integer) && id.positive?

    @owner.repositories(key).lock.find(id)
  end

  def job(input)
    os = text(input, :os)
    raise ArgumentError unless %w[linux macos].include?(os)

    { title: text(input, :title), description: text(input, :body), planned_execution: { "capabilities" => { "os" => [ os ] } } }
  end

  def text(input, field)
    raise ArgumentError unless input.is_a?(ActionController::Parameters)

    value = input.expect(field)
    raise ArgumentError unless value.is_a?(String) && value.present?

    value
  end
end
