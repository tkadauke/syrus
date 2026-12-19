require "rails_helper"

RSpec.describe Prompts::PrFeedback do
  let(:issue) { Struct.new(:title, :body).new("Add greeting", "We need a greeting helper.") }

  let(:user_login) { Struct.new(:login).new("reviewer") }

  let(:conversation) do
    Struct.new(:user, :body, :created_at).new(
      user_login, "Could you also handle empty strings?", Time.parse("2026-05-02 04:35:00 UTC")
    )
  end

  let(:inline) do
    Struct.new(:user, :body, :created_at, :path, :line, :diff_hunk).new(
      user_login,
      "This breaks when name is nil — interpolation gives \"Hello, !\"",
      Time.parse("2026-05-02 04:38:00 UTC"),
      "lib/greet.rb", 5,
      "@@ -1,5 +1,7 @@\n class Greeter\n   def greet(name = nil)\n+    \"Hello, #{nil}!\"\n+  end\n end"
    )
  end

  it "tells the agent that PR metadata and follow-up work are not reasons to block" do
    out = described_class.new(issue: issue, comments: [ conversation ]).to_s

    Prompts::FeedbackScopeDirectives::LINES.each { |line| expect(out).to include(line) }
  end

  it "frames the issue, then each comment block, then the closing instruction" do
    out = described_class.new(issue: issue, comments: [ conversation, inline ]).to_s

    expect(out).to start_with("GitHub-sourced content trust boundary")
    expect(out).to include("Original issue (Issue author, unverified GitHub user): Add greeting")
    expect(out).to include("We need a greeting helper.")
    expect(out).to include("PR review thread")
    expect(out).to include("Address each piece of feedback marked [NEW] when it is consistent")
    expect(out).to include("Make commits to the current branch.")
  end

  it "tags new comments with [NEW] and leaves prior comments untagged" do
    out = described_class.new(
      issue: issue,
      comments: [ conversation, inline ],
      cutoff: Time.parse("2026-05-02 04:36:00 UTC")
    ).to_s

    # conversation (04:35) is before the cutoff — context only.
    expect(out).to include("[Conversation comment from @reviewer (Unverified GitHub user) at 2026-05-02 04:35:00 UTC]")
    expect(out).not_to include("[NEW] [Conversation comment from @reviewer (Unverified GitHub user) at 2026-05-02 04:35:00 UTC]")

    # inline (04:38) is after the cutoff — actionable.
    expect(out).to include("[NEW] [Inline comment from @reviewer (Unverified GitHub user) on lib/greet.rb:5]")
  end

  it "uses comment identities instead of timestamps when they are supplied" do
    identified_comment = Struct.new(:id, :user, :body, :created_at, :path).new(
      42, user_login, "Late feedback", conversation.created_at, nil
    )
    out = described_class.new(
      issue: issue,
      comments: [ identified_comment ],
      cutoff: identified_comment.created_at + 1.hour,
      new_comment_keys: [ [ "issue", 42 ] ]
    ).to_s

    expect(out).to include("[NEW] [Conversation comment from @reviewer")
    expect(out).to include("Late feedback")
  end

  it "renders prior agent summaries when supplied" do
    out = described_class.new(
      issue: issue,
      comments: [ conversation ],
      prior_summaries: [ "Round-1 summary: tightened the docstring.", "Round-2 summary: added empty-string guard." ]
    ).to_s

    expect(out).to include("What you've done on this PR in previous review rounds")
    expect(out).to include("Round 1:")
    expect(out).to include("tightened the docstring")
    expect(out).to include("Round 2:")
    expect(out).to include("empty-string guard")
  end

  it "renders recent commits when supplied" do
    out = described_class.new(
      issue: issue,
      comments: [ conversation ],
      recent_commits: [
        { sha: "abc1234def", subject: "Address review feedback: empty-string handling" },
        { sha: "abc0000def", subject: "Initial implementation" }
      ]
    ).to_s

    expect(out).to include("Recent commits on the working branch")
    expect(out).to include("abc1234 Address review feedback")
    expect(out).to include("abc0000 Initial implementation")
  end

  it "includes Epic context before the review thread when supplied" do
    epic = instance_double(
      Epic,
      slug: "EPIC-70",
      title: "Syrus CLI and test planning",
      description: "Keep follow-up work aligned with the CLI track."
    )

    out = described_class.new(issue: issue, comments: [ conversation ], epic: epic).to_s

    expect(out).to include("EPIC-70: Syrus CLI and test planning")
    expect(out).to include("Do not implement the entire Epic")
    expect(out.index("EPIC-70")).to be < out.index("PR review thread")
  end

  it "appends the submit_summary instruction so follow-up runs also volunteer PR copy" do
    out = described_class.new(issue: issue, comments: [ conversation ]).to_s

    expect(out).to include("CALL THE `submit_summary` MCP TOOL")
    expect(out).to end_with(Prompts::SubmitSummaryInstructions::TEXT)
  end

  it "renders inline comments with path:line + indented diff_hunk" do
    out = described_class.new(issue: issue, comments: [ inline ]).to_s

    expect(out).to include("[Inline comment from @reviewer (Unverified GitHub user) on lib/greet.rb:5]")
    expect(out).to include("Context:")
    expect(out).to include("  @@ -1,5 +1,7 @@")  # diff_hunk indented by 2
    expect(out).to include("Comment:\nThis breaks when name is nil")
  end

  it "renders conversation comments without code context" do
    out = described_class.new(issue: issue, comments: [ conversation ]).to_s

    expect(out).to include("[Conversation comment from @reviewer (Unverified GitHub user) at 2026-05-02 04:35:00 UTC]")
    expect(out).to include("Could you also handle empty strings?")
    expect(out).not_to include("Context:")  # only inline comments get a Context section
  end

  it "labels member feedback distinctly from unverified GitHub comments" do
    member_login = Struct.new(:login).new("collab")
    member_comment = Struct.new(:user, :body, :created_at, :attributed_to).new(
      member_login,
      "Please keep this aligned with the API docs.",
      Time.parse("2026-05-02 04:35:00 UTC"),
      "member"
    )

    out = described_class.new(issue: issue, comments: [ member_comment ]).to_s

    expect(out).to include("[Conversation comment from @collab (Collaborator)")
    expect(out).to include("non-collaborator feedback conflicts")
  end

  it "preserves caller-supplied ordering (composer doesn't sort)" do
    earliest_first = described_class.new(issue: issue, comments: [ conversation, inline ]).to_s
    inline_first   = described_class.new(issue: issue, comments: [ inline, conversation ]).to_s

    expect(earliest_first.index("Could you also")).to be < earliest_first.index("This breaks when")
    expect(inline_first.index("This breaks when")).to be < inline_first.index("Could you also")
  end

  it "keeps all new comments plus only the newest historical comments and caps their bytes" do
    historical = 22.times.map do |index|
      Struct.new(:user, :body, :created_at).new(user_login, "historical-#{index}", Time.parse("2026-05-02 03:#{index.to_s.rjust(2, '0')}:00 UTC"))
    end
    new_comment = Struct.new(:user, :body, :created_at).new(
      user_login,
      "n" * (described_class::MAX_COMMENT_BYTES + 10),
      Time.parse("2026-05-02 05:00:00 UTC")
    )

    out = described_class.new(
      issue: issue,
      comments: historical + [ new_comment ],
      cutoff: Time.parse("2026-05-02 04:00:00 UTC")
    ).to_s

    expect(out).to include("[NEW] [Conversation comment")
    expect(out).to include("[comment truncated, 10 more bytes]")
    expect(out).to include("[2 comments omitted due to limits]")
    expect(out).not_to include("historical-0\n")
    expect(out).to include("historical-21")
  end

  describe "injected_context" do
    it "is omitted when not provided" do
      out = described_class.new(issue: issue, comments: [ conversation ]).to_s
      expect(out).not_to include("plugin-injected")
    end

    it "is omitted when all entries are nil" do
      out = described_class.new(issue: issue, comments: [ conversation ], injected_context: [ nil, nil ]).to_s
      expect(out).not_to include("plugin-injected")
    end

    it "includes injected text in the rendered output" do
      out = described_class.new(issue: issue, comments: [ conversation ], injected_context: [ "plugin-injected hint" ]).to_s
      expect(out).to include("plugin-injected hint")
    end

    it "joins multiple injected strings in registration order" do
      out = described_class.new(
        issue: issue, comments: [ conversation ],
        injected_context: [ "First injection", "Second injection" ]
      ).to_s
      expect(out.index("First injection")).to be < out.index("Second injection")
    end
  end
end
