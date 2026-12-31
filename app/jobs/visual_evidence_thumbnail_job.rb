# Makes a piece of visual evidence's thumbnail once the evidence is recorded,
# so the review page that shows it only has to download it. See
# WorkflowVisualEvidence for why.
class VisualEvidenceThumbnailJob < ApplicationJob
  queue_as :indexing

  # Storage that is briefly unavailable gets a few more tries. After that the
  # first view makes the thumbnail itself, so there is nothing left to fail.
  class StorageUnavailable < StandardError; end

  retry_on StorageUnavailable, wait: :polynomially_longer, attempts: 5 do |job, error|
    Rails.logger.warn("[VisualEvidenceThumbnailJob] evidence #{job.arguments.first}: gave up: #{error.message}")
  end

  def perform(evidence_id)
    evidence = WorkflowVisualEvidence.find_by(id: evidence_id)
    return unless evidence&.image&.attached?

    StoredVariant.prepare!(evidence.image, WorkflowVisualEvidence::THUMBNAIL)
  rescue StandardError => e
    raise unless StorageConnectivity.transient_error?(e)

    raise StorageUnavailable, "#{e.class}: #{e.message}"
  end
end
