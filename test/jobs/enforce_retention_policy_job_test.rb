require "test_helper"

class EnforceRetentionPolicyJobTest < ActiveJob::TestCase
  include TagDeleteHelpers
  include ManifestDeleteHelpers

  def setup
    @repo = Repository.create!(name: "test-repo", owner_identity: identities(:tonny_google))
    @manifest = Manifest.create!(
      repository: @repo,
      digest: "sha256:stale",
      media_type: "application/vnd.docker.distribution.manifest.v2+json",
      payload: "{}",
      size: 100,
      pull_count: 0,
      last_pulled_at: 100.days.ago
    )
  end

  # --- retention disabled (default) ---

  test "perform does nothing when retention is disabled" do
    old_tag("old-tag")

    EnforceRetentionPolicyJob.perform_now

    assert Tag.find_by(name: "old-tag").present?
  end

  # --- retention enabled ---

  test "perform with retention enabled deletes stale tags" do
    with_retention_enabled do
      old_tag("old-tag")

      EnforceRetentionPolicyJob.perform_now

      assert_nil Tag.find_by(name: "old-tag")
    end
  end

  test "perform with retention enabled protects latest tag by default" do
    with_retention_enabled do
      old_tag("latest")

      EnforceRetentionPolicyJob.perform_now

      assert Tag.find_by(name: "latest").present?
    end
  end

  # --- retention enabled + tag_protection_policy=semver ---

  test "perform with retention enabled and semver policy does NOT delete the protected v1.0.0 tag" do
    with_retention_enabled do
      @repo.update!(tag_protection_policy: "semver")
      tag = old_tag("v1.0.0")

      EnforceRetentionPolicyJob.perform_now

      assert Tag.find_by(id: tag.id).present?
    end
  end

  test "perform with retention enabled and semver policy does NOT record a tag_event for the skipped protected tag" do
    with_retention_enabled do
      @repo.update!(tag_protection_policy: "semver")
      old_tag("v1.0.0")

      assert_no_difference -> { TagEvent.where(tag_name: "v1.0.0").count } do
        EnforceRetentionPolicyJob.perform_now
      end
    end
  end

  test "perform with retention enabled and semver policy still preserves latest" do
    with_retention_enabled do
      @repo.update!(tag_protection_policy: "semver")
      old_tag("latest")

      EnforceRetentionPolicyJob.perform_now

      assert Tag.find_by(name: "latest").present?
    end
  end

  # --- retention enabled + tag_protection_policy=all_except_latest ---

  test "perform with retention enabled and all_except_latest policy preserves v1.0.0" do
    with_retention_enabled do
      @repo.update!(tag_protection_policy: "all_except_latest")
      tag = old_tag("v1.0.0")

      EnforceRetentionPolicyJob.perform_now

      assert Tag.find_by(id: tag.id).present?
    end
  end

  # --- protection judged per tag on the committed policy ---

  test "perform honors a custom regex changed while it works through one manifest's tags" do
    with_retention_enabled do
      @repo.update!(tag_protection_policy: "custom_regex", tag_protection_pattern: "^keep-")
      first = old_tag("rel-a")
      second = old_tag("rel-b")

      on_first_tag_destroy(after: -> { @repo.update!(tag_protection_pattern: "^rel-") }) do
        EnforceRetentionPolicyJob.perform_now
      end

      assert_not Tag.exists?(first.id)
      assert Tag.exists?(second.id), "a tag protected before its check must be skipped"
      assert_equal [ "rel-a" ], TagEvent.where(repository: @repo, action: "delete").pluck(:tag_name)
    end
  end

  test "perform keeps a tag that a push moved to another manifest before its check" do
    with_retention_enabled do
      fresh = Manifest.create!(repository: @repo, digest: "sha256:fresh", media_type: @manifest.media_type,
                               payload: "{}", size: 1, pull_count: 10, last_pulled_at: Time.current)
      first = old_tag("old-a")
      moved = old_tag("old-b")

      on_first_tag_destroy(after: -> { moved.update!(manifest: fresh) }) do
        EnforceRetentionPolicyJob.perform_now
      end

      assert_not Tag.exists?(first.id)
      assert_equal fresh.id, moved.reload.manifest_id, "a tag now naming a fresh manifest must survive"
      assert_equal [ "old-a" ], TagEvent.where(repository: @repo, action: "delete").pluck(:tag_name)
    end
  end

  test "perform rolls back the audit row when the tag deletion fails, and the next run deletes the tag" do
    with_retention_enabled do
      tag = old_tag("old-tag")

      on_first_tag_destroy(raise_error: RuntimeError.new("injected failure after the audit row")) do
        assert_raises(RuntimeError) { EnforceRetentionPolicyJob.perform_now }
      end

      assert Tag.exists?(tag.id)
      assert_equal 0, TagEvent.where(repository: @repo, tag_name: "old-tag").count, "no audit row without the delete"

      EnforceRetentionPolicyJob.perform_now

      assert_not Tag.exists?(tag.id)
      assert_equal 1, TagEvent.where(repository: @repo, tag_name: "old-tag", action: "delete").count
    end
  end

  # --- INT-01: a tag is judged on its own last push time ---

  test "perform keeps a tag pushed just now on a manifest that was never pulled" do
    with_retention_enabled do
      with_blob_store do |store|
        push_manifest(store, @repo.name, [ store_layer(store, 10) ], tag: "v-new")

        EnforceRetentionPolicyJob.perform_now

        assert @repo.tags.exists?(name: "v-new"), "a tag pushed inside the window must survive"
      end
    end
  end

  test "perform keeps a new tag pushed onto an old, rarely pulled manifest and deletes its old tag" do
    with_retention_enabled do
      with_blob_store do |store|
        layers = [ store_layer(store, 10) ]
        manifest = push_manifest(store, @repo.name, layers, tag: "old")
        age_tag("old", 120.days.ago)
        manifest.update_columns(last_pulled_at: 100.days.ago, pull_count: 1)

        push_manifest(store, @repo.name, layers, tag: "fresh")
        EnforceRetentionPolicyJob.perform_now

        assert @repo.tags.exists?(name: "fresh"), "a tag pushed inside the window must survive"
        assert_not @repo.tags.exists?(name: "old"), "a tag pushed before the window is still deleted"
      end
    end
  end

  test "perform keeps an old tag re-pushed with the same digest" do
    with_retention_enabled do
      with_blob_store do |store|
        layers = [ store_layer(store, 10) ]
        manifest = push_manifest(store, @repo.name, layers, tag: "v1")
        age_tag("v1", 120.days.ago)
        manifest.update_columns(last_pulled_at: 100.days.ago, pull_count: 1)

        updated_at = @repo.tags.find_by!(name: "v1").updated_at
        assert_no_difference -> { TagEvent.where(repository: @repo, tag_name: "v1").count } do
          push_manifest(store, @repo.name, layers, tag: "v1")
        end
        tag = @repo.tags.find_by!(name: "v1")
        assert_operator tag.pushed_at, :>, 1.minute.ago, "a re-push must record the tag's push time"
        assert_equal updated_at, tag.updated_at, "a same-digest re-push leaves updated_at alone"

        EnforceRetentionPolicyJob.perform_now

        assert @repo.tags.exists?(name: "v1"), "a re-pushed tag must survive"
      end
    end
  end

  test "a push that moves a tag to another manifest records the tag's push time" do
    with_blob_store do |store|
      push_manifest(store, @repo.name, [ store_layer(store, 10) ], tag: "stable")
      age_tag("stable", 120.days.ago)

      push_manifest(store, @repo.name, [ store_layer(store, 20) ], tag: "stable")

      assert_operator @repo.tags.find_by!(name: "stable").pushed_at, :>, 1.minute.ago
    end
  end

  test "perform judges the push time, not updated_at: an upgraded tag with an old updated_at survives" do
    with_retention_enabled do
      # The state the AddPushedAtToTags backfill leaves: push time = upgrade time.
      tag = Tag.create!(repository: @repo, manifest: @manifest, name: "upgraded",
                        created_at: 1.year.ago, updated_at: 1.year.ago, pushed_at: Time.current)

      EnforceRetentionPolicyJob.perform_now

      assert Tag.exists?(tag.id), "an existing tag must get a full window after the upgrade"
    end
  end

  test "perform keeps a tag re-pushed after the job selected its manifest" do
    with_retention_enabled do
      tag = old_tag("old-tag")

      on_first_lock(@repo, -> { tag.update_columns(pushed_at: Time.current) }) do
        EnforceRetentionPolicyJob.perform_now
      end

      assert Tag.exists?(tag.id), "a tag pushed again before its check must survive"
      assert_equal 0, TagEvent.where(repository: @repo, action: "delete").count
    end
  end

  private

  def old_tag(name, at: 100.days.ago)
    Tag.create!(repository: @repo, manifest: @manifest, name: name, pushed_at: at)
  end

  def age_tag(name, at)
    @repo.tags.find_by!(name: name).update_columns(pushed_at: at)
  end

  def with_blob_store
    dir = Dir.mktmpdir
    yield BlobStore.new(dir)
  ensure
    FileUtils.rm_rf(dir)
  end

  # Runs +hook+ once, right before the job takes the repository lock for
  # its first tag, so a change it commits is seen by the in-lock check.
  def on_first_lock(repository, hook)
    fired = false
    original = Repository.instance_method(:with_fresh_lock)
    Repository.define_method(:with_fresh_lock) do |&block|
      unless fired
        fired = true
        hook.call
      end
      original.bind_call(self, &block)
    end
    yield
    assert fired, "the job never took the repository lock: the seam was not reached"
  ensure
    Repository.define_method(:with_fresh_lock, original) if original
  end

  def with_retention_enabled
    keys = %w[RETENTION_ENABLED RETENTION_DAYS_WITHOUT_PULL RETENTION_MIN_PULL_COUNT]
    original = keys.index_with { |k| ENV[k] }
    ENV["RETENTION_ENABLED"] = "true"
    ENV["RETENTION_DAYS_WITHOUT_PULL"] = "90"
    ENV["RETENTION_MIN_PULL_COUNT"] = "5"
    yield
  ensure
    keys.each { |k| original[k] ? ENV[k] = original[k] : ENV.delete(k) }
  end
end
