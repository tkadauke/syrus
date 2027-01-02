# Diff review comments

Reviewers can comment on a line or the whole review, reply to threads and
delete their own drafts. **Submit feedback** creates a `chat_feedback`
workflow from selected comments. Line comments retain their file, side and
line. Whole-review comments have no line anchor.

In Actions, select a line using its comment control. **Request revision**
creates a draft. **Submit review** confirms your pending comments for the
selected file, revision, side and line. Select a comment to disambiguate
threads on the same line. **Explain selected lines** sends the code and your
question to the Job discussion without submitting feedback.

Files classified with `generated: true` remain visible in the review, but the
review UI hides their diff bodies by default. Repository configuration can
classify generated outputs with `.syrus.yml` `generated[].generates` rules.

The persisted `renderable_files` review setting controls which changed files
also offer rendered previews. Reviewers can switch between code and available
Before/After rendered views without changing the underlying diff feedback.

For implementation details, see the repository's engineering documentation at
`docs/engineering/architecture/diff_review_comments.md`.
