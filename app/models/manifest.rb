class Manifest < ApplicationRecord
  # GC deletes a tagless manifest only this long after untagged_at (INT-05),
  # so a pull that fetched it before its tag moved can finish.
  UNTAGGED_GRACE_PERIOD = 24.hours

  belongs_to :repository
  has_many :tags, dependent: :nullify
  has_many :layers, dependent: :destroy
  has_many :blobs, through: :layers
  # One set-based DELETE inside the caller's delete transaction; PullEvent
  # has no callbacks to run.
  has_many :pull_events, dependent: :delete_all

  validates :digest, presence: true, uniqueness: { scope: :repository_id }
  validates :media_type, presence: true
  validates :payload, presence: true
  validates :size, presence: true

  # A manifest is stored untagged; creating a tag for it clears this.
  before_create { self.untagged_at ||= Time.current }

  # Called when a tag leaves the manifest (moved or deleted). Writes the
  # column directly so updated_at keeps meaning "stored".
  def self.mark_untagged_if_tagless(manifest_id)
    return if Tag.exists?(manifest_id: manifest_id)

    where(id: manifest_id).update_all(untagged_at: Time.current)
  end

  def self.mark_tagged(manifest_id)
    where(id: manifest_id).where.not(untagged_at: nil).update_all(untagged_at: nil)
  end

  def untagged_grace_expired?
    untagged_at.present? && untagged_at < UNTAGGED_GRACE_PERIOD.ago
  end
end
