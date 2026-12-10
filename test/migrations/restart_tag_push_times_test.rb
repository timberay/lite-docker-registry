require "test_helper"

migration_file = Dir[Rails.root.join("db/migrate/*_restart_tag_push_times.rb")].first
raise "RestartTagPushTimes migration is missing" unless migration_file
require migration_file

# Before INT-01 a same-digest re-push did not refresh tags.updated_at, so an
# existing tag's timestamp may be older than its real last push. The upgrade
# restarts every existing tag's push time, giving it a full retention window.
class RestartTagPushTimesTest < ActiveSupport::TestCase
  setup do
    @repo = Repository.create!(name: "upgrade-repo", owner_identity: identities(:tonny_google))
    @manifest = @repo.manifests.create!(
      digest: "sha256:#{"e" * 64}", media_type: "application/vnd.docker.distribution.manifest.v2+json",
      payload: "{}", size: 2, pull_count: 0, last_pulled_at: 100.days.ago
    )
    @tag = @repo.tags.create!(name: "v1", manifest: @manifest, created_at: 1.year.ago, updated_at: 1.year.ago)
    @migration = RestartTagPushTimes.new
    @migration.verbose = false
  end

  test "up sets every existing tag's push time to the upgrade time and keeps created_at" do
    freeze_time do
      @migration.exec_migration(ActiveRecord::Base.connection, :up)

      @tag.reload
      assert_equal Time.current, @tag.updated_at
      assert_operator @tag.created_at, :<, 300.days.ago
    end
  end

  test "an old-timestamp tag survives the first retention run after the upgrade" do
    @migration.exec_migration(ActiveRecord::Base.connection, :up)

    with_env("RETENTION_ENABLED" => "true", "RETENTION_DAYS_WITHOUT_PULL" => "90", "RETENTION_MIN_PULL_COUNT" => "5") do
      EnforceRetentionPolicyJob.perform_now
    end

    assert Tag.exists?(@tag.id), "a tag whose real last push is unknown must get a full window after the upgrade"
  end

  private

  def with_env(values)
    original = values.keys.index_with { |k| ENV[k] }
    values.each { |k, v| ENV[k] = v }
    yield
  ensure
    original.each { |k, v| v ? ENV[k] = v : ENV.delete(k) }
  end
end
