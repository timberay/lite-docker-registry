require "test_helper"

migration_file = Dir[Rails.root.join("db/migrate/*_add_config_digest_index_to_manifests.rb")].first
raise "AddConfigDigestIndexToManifests migration is missing" unless migration_file
require migration_file

# Runs the migration against a private in-memory SQLite database so the shared
# (parallel) test databases keep their schema.
class AddConfigDigestIndexToManifestsTest < ActiveSupport::TestCase
  class IsolatedDatabase < ActiveRecord::Base
    self.abstract_class = true
  end

  setup do
    IsolatedDatabase.establish_connection(adapter: "sqlite3", database: ":memory:")
    @connection = IsolatedDatabase.lease_connection
    @connection.create_table(:manifests) { |t| t.string :config_digest }
    @migration = AddConfigDigestIndexToManifests.new
    @migration.verbose = false
  end

  teardown do
    IsolatedDatabase.remove_connection
  end

  test "up indexes manifests.config_digest" do
    refute @connection.index_exists?(:manifests, :config_digest)

    @migration.exec_migration(@connection, :up)

    assert @connection.index_exists?(:manifests, :config_digest)
  end

  test "down removes the index" do
    @migration.exec_migration(@connection, :up)
    @migration.exec_migration(@connection, :down)

    refute @connection.index_exists?(:manifests, :config_digest)
  end
end
