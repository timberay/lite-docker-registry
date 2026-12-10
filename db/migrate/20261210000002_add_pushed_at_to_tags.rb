class AddPushedAtToTags < ActiveRecord::Migration[8.1]
  # A tag's own last push time, which retention compares with
  # RETENTION_DAYS_WITHOUT_PULL (INT-01). Earlier releases did not record a
  # same-digest re-push, so an existing tag's real last push is unknown: every
  # existing tag gets the upgrade time and a full retention window.
  # created_at and updated_at are left as they are. The database default
  # fills the column for code from before it (a rollback, or an old process
  # still running during a deploy), which inserts tags without it.
  def up
    add_column :tags, :pushed_at, :datetime
    execute("UPDATE tags SET pushed_at = #{connection.quote(Time.current)}")
    change_column_default :tags, :pushed_at, -> { "CURRENT_TIMESTAMP" }
    change_column_null :tags, :pushed_at, false
  end

  def down
    remove_column :tags, :pushed_at
  end
end
