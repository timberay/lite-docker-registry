class CleanupOrphanedBlobsJob < ApplicationJob
  queue_as :default

  BATCH_SIZE = 100

  def perform
    cleanup_orphaned_blobs
    cleanup_orphaned_manifests
    cleanup_stale_upload_sessions
    blob_store.cleanup_stale_temp_files
  end

  private

  # Rows go only after their directory is confirmed gone, so a directory that
  # could not be removed keeps its row for the next run. A row whose directory
  # is already missing is reclaimed once it is older than the session TTL,
  # re-checking the directory right before the row is destroyed.
  def cleanup_stale_upload_sessions
    removed = blob_store.cleanup_stale_uploads
    BlobUpload.where(uuid: removed).destroy_all

    BlobUpload.where("created_at < ?", BlobStore::UPLOAD_TTL.ago).find_each(batch_size: BATCH_SIZE) do |upload|
      upload.destroy! unless blob_store.upload_exists?(upload.uuid)
    end
  end

  def cleanup_orphaned_blobs
    # `<= 0` reclaims blobs whose counter drifted negative (over-decrement bug);
    # the referenced? guard ensures a blob any manifest still points to — as a
    # layer OR as the config blob — is never deleted even when its counter is
    # wrong. The counter is an index; real manifest references are the truth.
    Blob.where("references_count <= 0")
        .where("updated_at < ?", Blob::GRACE_PERIOD.ago)
        .find_each(batch_size: BATCH_SIZE) do |blob|
      blob.reload
      next if blob.references_count > 0
      next if blob.referenced?
      next unless blob.grace_expired? # touched since the selection query

      # Rows written before digest validation may hold a path-traversal digest.
      # Never turn one into a file delete; leave the row for the operator.
      unless BlobStore.valid_digest?(blob.digest)
        Rails.logger.warn("CleanupOrphanedBlobsJob: skipping blob #{blob.id} with malformed digest")
        next
      end

      blob_store.delete(blob.digest)
      blob.destroy!
    end
  end

  # A tagless manifest is deleted only after Manifest::UNTAGGED_GRACE_PERIOD
  # from when it lost its last tag or was stored without one (INT-05).
  # A release from before untagged_at leaves it NULL on the tagless manifests
  # it creates; their grace starts now, so they are deleted after the normal
  # grace and never in this run.
  def cleanup_orphaned_manifests
    Manifest.left_joins(:tags).where(tags: { id: nil }, untagged_at: nil)
            .update_all(untagged_at: Time.current)

    Manifest.left_joins(:tags).where(tags: { id: nil })
            .where("manifests.untagged_at < ?", Manifest::UNTAGGED_GRACE_PERIOD.ago)
            .find_each(batch_size: BATCH_SIZE) do |candidate|
      delete_orphaned_manifest(candidate)
    end
  end

  # One transaction per manifest, under the repository lock a push takes to
  # assign tags: the candidate is re-read inside it and kept if it was deleted
  # or tagged after selection, or if its grace restarted. Reference
  # decrements, the delete and the repository size commit or roll back
  # together. A repository deleted after
  # selection took its manifests with it, so the candidate is skipped.
  def delete_orphaned_manifest(candidate)
    repository = candidate.repository
    return if repository.nil?

    repository.with_lock do
      manifest = repository.manifests.find_by(id: candidate.id)
      next if manifest.nil? || manifest.tags.exists? || !manifest.untagged_grace_expired?

      manifest.layers.each { |layer| layer.blob.decrement!(:references_count) }
      manifest.destroy!
      repository.refresh_total_size!
    end
  rescue ActiveRecord::RecordNotFound
    # with_lock re-reads the repository; it was deleted after the read above.
  end

  def blob_store
    @blob_store ||= BlobStore.new
  end
end
