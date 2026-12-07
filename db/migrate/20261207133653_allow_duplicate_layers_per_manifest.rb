class AllowDuplicateLayersPerManifest < ActiveRecord::Migration[8.1]
  # An image may list the same layer blob at more than one position. The
  # (manifest_id, blob_id) unique index turned such a push into a 500, so it
  # goes; (manifest_id, position) stays unique. Rolling back never deletes
  # layer rows: with duplicates present it stops and says why.
  INDEX_NAME = "index_layers_on_manifest_id_and_blob_id"

  def up
    remove_index :layers, name: INDEX_NAME
  end

  def down
    duplicate_pairs = select_value(<<~SQL).to_i
      SELECT COUNT(*) FROM (
        SELECT 1 FROM layers GROUP BY manifest_id, blob_id HAVING COUNT(*) > 1
      )
    SQL

    if duplicate_pairs.positive?
      raise ActiveRecord::IrreversibleMigration,
        "Cannot restore #{INDEX_NAME}: #{duplicate_pairs} manifest/blob pair(s) have duplicate layer rows. " \
        "Those manifests list the same layer more than once; no rows were changed."
    end

    add_index :layers, [ :manifest_id, :blob_id ], unique: true, name: INDEX_NAME
  end
end
