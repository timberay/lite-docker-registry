require "test_helper"

migration_file = Dir[Rails.root.join("db/migrate/*_allow_duplicate_layers_per_manifest.rb")].first
raise "AllowDuplicateLayersPerManifest migration is missing" unless migration_file
require migration_file

# Runs the migration against a private in-memory SQLite database so the shared
# (parallel) test databases keep their schema.
class AllowDuplicateLayersPerManifestTest < ActiveSupport::TestCase
  PAIR_INDEX = "index_layers_on_manifest_id_and_blob_id"
  POSITION_INDEX = "index_layers_on_manifest_id_and_position"

  class IsolatedDatabase < ActiveRecord::Base
    self.abstract_class = true
  end

  setup do
    IsolatedDatabase.establish_connection(adapter: "sqlite3", database: ":memory:")
    @connection = IsolatedDatabase.lease_connection
    @connection.create_table :layers do |t|
      t.integer :blob_id, null: false
      t.integer :manifest_id, null: false
      t.integer :position, null: false
    end
    @connection.add_index :layers, :blob_id
    @connection.add_index :layers, :manifest_id
    @connection.add_index :layers, [ :manifest_id, :position ], unique: true, name: POSITION_INDEX
    @migration = AllowDuplicateLayersPerManifest.new
    @migration.verbose = false
  end

  teardown do
    IsolatedDatabase.remove_connection
  end

  test "down refuses to restore the pair index while duplicate layers exist and keeps every row" do
    insert_layers([ 1, 7, 0 ], [ 1, 7, 1 ], [ 2, 8, 0 ])

    error = assert_raises(ActiveRecord::IrreversibleMigration) do
      @migration.exec_migration(@connection, :down)
    end

    assert_match(/duplicate layer/i, error.message)
    assert_match(/1 manifest\/blob pair/, error.message)
    assert_equal 3, @connection.select_value("SELECT COUNT(*) FROM layers")
    refute @connection.index_name_exists?(:layers, PAIR_INDEX)
  end

  test "down restores the unique pair index when there are no duplicate layers, and up removes it again" do
    insert_layers([ 1, 7, 0 ], [ 1, 8, 1 ], [ 2, 7, 0 ])

    @migration.exec_migration(@connection, :down)

    pair_index = @connection.indexes(:layers).find { |index| index.name == PAIR_INDEX }
    assert pair_index, "down must restore #{PAIR_INDEX}"
    assert pair_index.unique
    assert_equal %w[manifest_id blob_id], pair_index.columns

    @migration.exec_migration(@connection, :up)

    refute @connection.index_name_exists?(:layers, PAIR_INDEX)
    assert @connection.index_name_exists?(:layers, POSITION_INDEX)
  end

  private

  def insert_layers(*rows)
    rows.each do |manifest_id, blob_id, position|
      @connection.execute("INSERT INTO layers (manifest_id, blob_id, position) VALUES (#{manifest_id}, #{blob_id}, #{position})")
    end
  end
end
