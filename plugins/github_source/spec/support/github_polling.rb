module GithubPolling
  def stub_issues(issues)
    allow_any_instance_of(Octokit::Client).to receive(:list_issues).and_return(issues)
  end

  # GitHub aliases each issue in a batch. Reply only for requested numbers,
  # regardless of the order in which the poller sends them.
  def stub_linked_prs(links = {}, &during_lookup)
    stub_request(:post, "https://api.github.com/graphql").to_return do |request|
      variables = JSON.parse(request.body).fetch("variables")
      issues = variables.select { |_, value| value.is_a?(Integer) }
      during_lookup&.call(issues.values)
      fields = issues.transform_values do |number|
        pr = links[number]
        nodes = pr ? [ { number: pr, state: "OPEN", url: "https://github.com/#{repository.slug}/pull/#{pr}" } ] : []
        { closedByPullRequestsReferences: { nodes: nodes } }
      end
      { body: { data: { repository: fields } }.to_json, headers: { "Content-Type" => "application/json" } }
    end
  end
end
