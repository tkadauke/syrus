module LinearApi
  def linear_request
    stub_request(:post, "https://api.linear.app/graphql")
  end

  def stub_linear_viewer
    linear_request.with { |req| JSON.parse(req.body).fetch("query").include?("viewer") }
      .to_return(body: { data: { viewer: { id: "user-1" } } }.to_json)
  end

  def stub_linear_teams(nodes)
    linear_request.with { |req| JSON.parse(req.body).fetch("query").include?("teams") }
      .to_return(body: { data: { teams: { nodes: nodes } } }.to_json)
  end

  def stub_linear_issues(nodes)
    linear_request.to_return(body: { data: { issues: { nodes: nodes } } }.to_json)
  end
end
