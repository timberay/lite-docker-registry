class RestartTagPushTimes < ActiveRecord::Migration[8.1]
  # Retention now also requires a tag's own last push (tags.updated_at) to be
  # older than the window (INT-01). Before that change a same-digest re-push
  # did not refresh updated_at, so an existing tag's value may be older than
  # its real last push. The real time is unknowable, so every existing tag
  # restarts from the upgrade time and gets a full retention window.
  def up
    execute("UPDATE tags SET updated_at = #{connection.quote(Time.current)}")
  end

  # Nothing to undo: the earlier timestamps are not kept.
  def down
  end
end
