class Blob < ApplicationRecord
  has_many :layers, dependent: :destroy
  has_many :manifests, through: :layers

  validates :digest, presence: true, uniqueness: true
  validates :size, presence: true

  # Blobs touched within this window are treated as in-flight pushes: the client
  # has uploaded, cross-repo mounted, HEAD-checked, or re-finalized the blob and
  # is about to PUT the manifest that references it. Deleting them mid-push would
  # fail the push with "layer blob not found". Keyed on updated_at (bumped by
  # every blob access — see BlobsController#show, BlobUploadsController) so a
  # long-lived blob that is briefly unreferenced but re-touched by a fresh push
  # is not reclaimed out from under it. This is the published-blob grace; it
  # is separate from the 24-hour upload session idle TTL (BlobStore::UPLOAD_TTL).
  GRACE_PERIOD = 1.hour

  # Exactly GRACE_PERIOD old is still inside the grace.
  def grace_expired?(now = Time.current)
    updated_at < now - GRACE_PERIOD
  end

  # A blob is live if ANY manifest references it — either as a layer (via a
  # Layer row) or as the image config (manifests.config_digest, which has no
  # Layer row and never bumps references_count). references_count is a fast
  # index that can drift, so deletion/GC decisions must consult real references.
  def referenced?
    layers.exists? || Manifest.exists?(config_digest: digest)
  end
end
