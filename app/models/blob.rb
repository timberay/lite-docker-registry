class Blob < ApplicationRecord
  has_many :layers, dependent: :destroy
  has_many :manifests, through: :layers

  validates :digest, presence: true, uniqueness: true
  validates :size, presence: true

  # Blobs touched within this window are treated as in-flight pushes: the client
  # has uploaded, cross-repo mounted, HEAD-checked, or re-finalized the blob and
  # is about to PUT the manifest that references it. Deleting them mid-push would
  # fail the push with "layer blob not found". Keyed on updated_at (bumped by
  # blob access — see BlobsController#show, BlobUploadsController) so a
  # long-lived blob that is briefly unreferenced but re-touched by a fresh push
  # is not reclaimed out from under it. This is the published-blob grace; it
  # is separate from the 24-hour upload session idle TTL (BlobStore::UPLOAD_TTL).
  # The stored updated_at is the grace origin: ordinary access writes it at most
  # once per ACCESS_REFRESH_INTERVAL, so the grace left after an access can be
  # as short as GRACE_PERIOD - ACCESS_REFRESH_INTERVAL.
  GRACE_PERIOD = 1.hour
  ACCESS_REFRESH_INTERVAL = 5.minutes

  # Exactly GRACE_PERIOD old is still inside the grace.
  def grace_expired?(now = Time.current)
    updated_at < now - GRACE_PERIOD
  end

  # Ordinary access (GET, HEAD, honored mount) stamps updated_at when it is
  # ACCESS_REFRESH_INTERVAL or older. The in-memory check skips the write for a
  # fresh blob; the conditional UPDATE keeps concurrent accesses from writing
  # the same interval twice. Re-finalization uses touch and always refreshes.
  def touch_access!(now = Time.current)
    cutoff = now - ACCESS_REFRESH_INTERVAL
    return if updated_at > cutoff

    self.class.where(id: id).where("updated_at <= ?", cutoff).update_all(updated_at: now)
  end

  # A blob is live if ANY manifest references it — either as a layer (via a
  # Layer row) or as the image config (manifests.config_digest, which has no
  # Layer row and never bumps references_count). references_count is a fast
  # index that can drift, so deletion/GC decisions must consult real references.
  def referenced?
    layers.exists? || Manifest.exists?(config_digest: digest)
  end
end
