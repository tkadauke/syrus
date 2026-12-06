module CognitiveReview
  # Whether a user's line comment covers (hands off) a review note. A comment's
  # line number belongs to its own diff version, so it covers a note on:
  #
  # * the same version;
  # * a version the caller explicitly includes (the aggregate "all changes"
  #   version a reviewer commented from);
  # * a later version of the same Job, when the commented line did not move
  #   between the two versions: the patch between them for the note's path
  #   leaves that line unchanged at the same number.
  #
  # Anything it cannot establish (no patch, a rename, a content provider that
  # cannot compare the two revisions) does not cover. The sidebar count
  # (Note.open_for_pr_debt), the debt rollup and the diff view all ask this one
  # object. plugins/cognitive_review/formal/CognitiveReviewModel/ReviewDebt.lean.
  class CommentCoverage
    COMMENT_SIDE_BY_NOTE_SIDE = { "old" => "left", "new" => "right" }.freeze
    COMMENT_LINE_BY_NOTE_SIDE = { "old" => :old_line, "new" => :new_line }.freeze
    HUNK_HEADER = /\A@@ -(?<old_start>\d+)(?:,(?<old_count>\d+))? \+(?<new_start>\d+)(?:,(?<new_count>\d+))? @@/

    def initialize(included_version_ids: [])
      @included_version_ids = Array(included_version_ids).compact
      @versions = {}
      @patches = {}
    end

    def covers?(comment, note)
      expected_side = COMMENT_SIDE_BY_NOTE_SIDE[note.side]
      line_reader = COMMENT_LINE_BY_NOTE_SIDE[note.side]
      return false unless expected_side && line_reader
      return false unless comment.path == note.path && comment.side == expected_side

      line = comment.public_send(line_reader)
      return false unless line.present? && line.between?(note.start_line, note.end_line)
      return true if comment.diff_review_version_id == note.diff_review_version_id
      return true if @included_version_ids.include?(comment.diff_review_version_id)

      unmoved_into_later_version?(comment, note, line)
    end

    # Whether old-side line `line` keeps its number through `patch`: it is
    # neither removed nor shifted by lines added or removed above it.
    def self.line_unmoved?(patch, line)
      delta = 0
      old_no = new_no = nil
      patch.each_line do |raw|
        if (match = raw.match(HUNK_HEADER))
          old_count = (match[:old_count] || "1").to_i
          new_count = (match[:new_count] || "1").to_i
          old_no = match[:old_start].to_i + (old_count.zero? ? 1 : 0)
          new_no = match[:new_start].to_i + (new_count.zero? ? 1 : 0)
          return delta.zero? if line < old_no
        elsif old_no
          case raw[0]
          when " "
            return new_no == line if old_no == line

            old_no += 1
            new_no += 1
          when "-"
            return false if old_no == line

            old_no += 1
          when "+"
            new_no += 1
          end
          delta = new_no - old_no
        end
      end
      delta.zero?
    end

    private

    def unmoved_into_later_version?(comment, note, line)
      from = version(comment.diff_review_version_id)
      to = version(note.diff_review_version_id)
      return false unless from && to && from.job_id == to.job_id
      return false unless from.version_index < to.version_index

      from_sha, to_sha = note.side == "new" ? [ from.head_sha, to.head_sha ] : [ from.base_sha, to.base_sha ]
      return true if from_sha == to_sha

      patch = patch_for(to.job, from_sha, to_sha, note.path)
      patch == :unchanged || (patch.is_a?(String) && self.class.line_unmoved?(patch, line))
    end

    def version(id)
      return nil if id.blank?
      return @versions[id] if @versions.key?(id)

      @versions[id] = Syrus::Host::DiffReviews.versions.find_by(id: id)
    end

    # :unchanged when the path did not change, its patch text, or nil when the
    # change cannot be read line by line (binary, oversized, renamed, deleted)
    # or the revisions cannot be compared.
    def patch_for(job, from_sha, to_sha, path)
      key = [ from_sha, to_sha, path ]
      return @patches[key] if @patches.key?(key)

      @patches[key] = begin
        content = Syrus::Host::RepositoryContent.for(job.repository)
        change = content.changes(base: content.revision(from_sha), head: content.revision(to_sha), patch: true)
          .find { |candidate| candidate.path == path || candidate.previous_path == path }
        if change.nil?
          :unchanged
        elsif change.status == "modified" && change.path == path
          change.patch
        end
      rescue Syrus::Host::RepositoryContent::Error => e
        Rails.logger.info("[CognitiveReview::CommentCoverage] cannot compare #{from_sha}..#{to_sha}: #{e.class}")
        nil
      end
    end
  end
end
