class Tag < ApplicationRecord
  belongs_to :repository, counter_cache: true
  belongs_to :manifest

  validates :name, presence: true, uniqueness: { scope: :repository_id }

  # pushed_at is the tag's own last push time, the retention basis (INT-01).
  # A push that moves the tag or sends the same digest again sets it too.
  before_validation(on: :create) { self.pushed_at ||= Time.current }

  # Keep Manifest#untagged_at (the start of the tagless-manifest GC grace)
  # in step on every path that attaches, moves or removes a tag.
  after_create { Manifest.mark_tagged(manifest_id) }
  after_update :sync_manifest_untagged_at, if: :saved_change_to_manifest_id?
  after_destroy { Manifest.mark_untagged_if_tagless(manifest_id) }

  def to_param
    name
  end

  private

  def sync_manifest_untagged_at
    Manifest.mark_tagged(manifest_id)
    Manifest.mark_untagged_if_tagless(manifest_id_before_last_save)
  end
end
