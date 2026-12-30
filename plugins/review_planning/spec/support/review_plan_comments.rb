module ReviewPlanComments
  def comments_url
    "https://api.github.com/repos/#{repository.slug}/issues/42/comments"
  end

  def comment_url(id)
    "https://api.github.com/repos/#{repository.slug}/issues/comments/#{id}"
  end

  def stub_comments(existing: false, unavailable: false)
    comments = []
    comments << { id: 777, body: "#{ReviewPlanning::Formatter::MARKER}\nold plan" } if existing
    headers = { "Content-Type" => "application/json" }
    stub_request(:get, %r{\A#{Regexp.escape(comments_url)}(?:\?|\z)}).to_return do
      { status: unavailable ? 503 : 200, body: comments.to_json, headers: }
    end
    stub_request(:post, comments_url).to_return do |request|
      comment = { id: comments.size + 1, body: JSON.parse(request.body).fetch("body") }
      comments << comment
      { status: 201, body: comment.to_json, headers: }
    end
    stub_request(:patch, comment_url(777)).to_return do |request|
      comment = comments.find { |entry| entry[:id] == 777 }
      comment[:body] = JSON.parse(request.body).fetch("body")
      { status: 200, body: comment.to_json, headers: }
    end
    comments
  end
end
