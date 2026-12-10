require "test_helper"

migration_file = Dir[Rails.root.join("db/migrate/*_add_pushed_at_to_tags.rb")].first
raise "AddPushedAtToTags migration is missing" unless migration_file
require migration_file

# Runs the migration against a private in-memory SQLite database so the shared
# (parallel) test databases keep their schema.
class AddPushedAtToTagsTest < ActiveSupport::TestCase
  class IsolatedDatabase < ActiveRecord::Base
    self.abstract_class = true
  end

  setup do
    IsolatedDatabase.establish_connection(adapter: "sqlite3", database: ":memory:")
    @connection = IsolatedDatabase.lease_connection
    @connection.create_table(:tags) { |t| t.string :name; t.timestamps }
    @migration = AddPushedAtToTags.new
    @migration.verbose = false
  end

  teardown do
    IsolatedDatabase.remove_connection
  end

  # Before INT-01 a same-digest re-push recorded nothing, so an existing tag's
  # real last push is unknown: each starts a full retention window at upgrade.
  test "up gives every existing tag the upgrade time as its push time and requires the column" do
    insert_tag("old", 1.year.ago)

    freeze_time do
      @migration.exec_migration(@connection, :up)

      assert_equal Time.current, read_time("old", :pushed_at)
    end
    refute @connection.columns(:tags).find { |c| c.name == "pushed_at" }.null
  end

  test "up leaves created_at and updated_at, and so the tag order, unchanged" do
    insert_tag("older", 2.years.ago)
    insert_tag("newer", 1.year.ago)
    before = @connection.select_rows("SELECT name, created_at, updated_at FROM tags ORDER BY updated_at DESC")

    @migration.exec_migration(@connection, :up)

    assert_equal before, @connection.select_rows("SELECT name, created_at, updated_at FROM tags ORDER BY updated_at DESC")
  end

  # A release from before this column (a rollback, or an old process still
  # running during a deploy) inserts tags without pushed_at.
  test "after up, an insert without pushed_at succeeds and gets the current time" do
    @migration.exec_migration(@connection, :up)

    @connection.execute("INSERT INTO tags (name, created_at, updated_at) VALUES ('legacy', #{@connection.quote(Time.current)}, #{@connection.quote(Time.current)})")

    assert_in_delta Time.current, read_time("legacy", :pushed_at), 5.seconds
  end

  test "down removes the column" do
    @migration.exec_migration(@connection, :up)
    @migration.exec_migration(@connection, :down)

    refute @connection.column_exists?(:tags, :pushed_at)
  end

  private

  def insert_tag(name, at)
    @connection.execute("INSERT INTO tags (name, created_at, updated_at) VALUES ('#{name}', #{@connection.quote(at)}, #{@connection.quote(at)})")
  end

  def read_time(name, column)
    ActiveRecord::Type::DateTime.new.deserialize(@connection.select_value("SELECT #{column} FROM tags WHERE name = '#{name}'"))
  end
end
