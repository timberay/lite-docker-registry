require "test_helper"

migration_file = Dir[Rails.root.join("db/migrate/*_add_untagged_at_to_manifests.rb")].first
raise "AddUntaggedAtToManifests migration is missing" unless migration_file
require migration_file

# Runs the migration against a private in-memory SQLite database so the shared
# (parallel) test databases keep their schema.
class AddUntaggedAtToManifestsTest < ActiveSupport::TestCase
  class IsolatedDatabase < ActiveRecord::Base
    self.abstract_class = true
  end

  setup do
    IsolatedDatabase.establish_connection(adapter: "sqlite3", database: ":memory:")
    @connection = IsolatedDatabase.lease_connection
    @connection.create_table(:manifests) { |t| t.timestamps }
    @connection.create_table(:tags) { |t| t.integer :manifest_id, null: false }
    @migration = AddUntaggedAtToManifests.new
    @migration.verbose = false
  end

  teardown do
    IsolatedDatabase.remove_connection
  end

  test "up gives every existing untagged manifest the migration time, so it gets the full grace, and leaves tagged ones unset" do
    old = 1.year.ago
    tagged, untagged = 2.times.map do
      @connection.insert("INSERT INTO manifests (created_at, updated_at) VALUES (#{@connection.quote(old)}, #{@connection.quote(old)})")
    end
    @connection.execute("INSERT INTO tags (manifest_id) VALUES (#{tagged})")

    freeze_time do
      @migration.exec_migration(@connection, :up)

      assert_nil untagged_at(tagged)
      assert_equal Time.current, untagged_at(untagged)
    end
  end

  test "down removes the column" do
    @migration.exec_migration(@connection, :up)
    @migration.exec_migration(@connection, :down)

    refute @connection.column_exists?(:manifests, :untagged_at)
  end

  private

  def untagged_at(id)
    value = @connection.select_value("SELECT untagged_at FROM manifests WHERE id = #{id}")
    value && ActiveRecord::Type::DateTime.new.deserialize(value)
  end
end
