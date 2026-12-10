class AddUntaggedAtToManifests < ActiveRecord::Migration[8.1]
  # When a manifest lost its last tag (or was stored without one); GC deletes
  # a tagless manifest only 24 hours after this time. A manifest that is
  # already tagless when this runs gets the migration time, so it is given
  # the full grace instead of being collected by the next GC run.
  def up
    add_column :manifests, :untagged_at, :datetime

    execute(<<~SQL)
      UPDATE manifests SET untagged_at = #{connection.quote(Time.current)}
      WHERE NOT EXISTS (SELECT 1 FROM tags WHERE tags.manifest_id = manifests.id)
    SQL
  end

  def down
    remove_column :manifests, :untagged_at
  end
end
