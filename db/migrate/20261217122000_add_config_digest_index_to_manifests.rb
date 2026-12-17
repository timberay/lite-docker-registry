class AddConfigDigestIndexToManifests < ActiveRecord::Migration[8.1]
  # An image config blob has no reference count, so blob cleanup looks each one
  # up by config_digest on every run.
  def change
    add_index :manifests, :config_digest
  end
end
