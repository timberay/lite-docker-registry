class EnforceRetentionPolicyJob < ApplicationJob
  queue_as :default

  def perform
    return unless retention_enabled?

    days = ENV.fetch("RETENTION_DAYS_WITHOUT_PULL", 90).to_i
    min_pulls = ENV.fetch("RETENTION_MIN_PULL_COUNT", 5).to_i
    protect_latest = ENV.fetch("RETENTION_PROTECT_LATEST", "true") == "true"

    threshold = days.days.ago

    stale_manifests = Manifest
      .where("last_pulled_at < ? OR last_pulled_at IS NULL", threshold)
      .where("pull_count < ?", min_pulls)

    stale_manifests.find_each do |manifest|
      # A tag is judged on its own last push time (updated_at: set when it is
      # created or moved, touched when the same digest is pushed again), so a
      # tag pushed inside the window survives even on a manifest whose pull
      # history is old (INT-01).
      scope = manifest.tags.where("tags.updated_at < ?", threshold)
      scope = scope.where.not(name: "latest") if protect_latest

      scope.find_each do |tag|
        # Each tag is re-read and judged on a freshly loaded repository under
        # the row lock a push takes, in one transaction with its audit row:
        # a tag moved or pushed again by a push or protected by a policy
        # change made before the check is kept (OV-2), and a failed delete
        # leaves no audit row.
        manifest.repository.with_fresh_lock do |repository|
          current = repository.tags.find_by(id: tag.id, manifest_id: manifest.id)
          next if current.nil? || current.updated_at >= threshold || repository.tag_protected?(current.name)

          TagEvent.create!(
            repository: repository,
            tag_name: current.name,
            action: "delete",
            previous_digest: manifest.digest,
            actor: "retention-policy",
            occurred_at: Time.current
          )
          current.destroy!
        end
      end
    end
  end

  private

  def retention_enabled?
    ENV.fetch("RETENTION_ENABLED", "false") == "true"
  end
end
