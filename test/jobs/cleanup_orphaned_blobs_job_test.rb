require "test_helper"

class CleanupOrphanedBlobsJobTest < ActiveJob::TestCase
  include UploadCleanupHelpers
  include ManifestDeleteHelpers

  def setup
    @store_dir = Dir.mktmpdir
    @original_storage_path = Rails.configuration.storage_path
    Rails.configuration.storage_path = @store_dir
    @blob_store = BlobStore.new(@store_dir)
  end

  def teardown
    Rails.configuration.storage_path = @original_storage_path
    FileUtils.rm_rf(@store_dir)
  end

  test "perform deletes blobs with references_count == 0" do
    content = "orphan blob"
    digest = DigestCalculator.compute(content)
    @blob_store.put(digest, StringIO.new(content))
    Blob.create!(digest: digest, size: content.bytesize, references_count: 0, created_at: 2.hours.ago, updated_at: 2.hours.ago)

    CleanupOrphanedBlobsJob.perform_now

    assert_nil Blob.find_by(digest: digest)
    assert_equal false, @blob_store.exists?(digest)
  end

  test "perform does NOT delete blobs with references_count > 0" do
    content = "referenced blob"
    digest = DigestCalculator.compute(content)
    @blob_store.put(digest, StringIO.new(content))
    Blob.create!(digest: digest, size: content.bytesize, references_count: 1)

    CleanupOrphanedBlobsJob.perform_now

    assert Blob.find_by(digest: digest).present?
    assert_equal true, @blob_store.exists?(digest)
  end

  # e1: simulate a concurrent ManifestProcessor incrementing references_count
  # between find_each yielding the row (count == 0) and the in-loop reload.
  # The `next if blob.references_count > 0` guard MUST prevent destruction.
  test "perform skips blob when references_count is incremented mid-loop" do
    content = "racy blob"
    digest = DigestCalculator.compute(content)
    @blob_store.put(digest, StringIO.new(content))
    Blob.create!(digest: digest, size: content.bytesize, references_count: 0, created_at: 2.hours.ago, updated_at: 2.hours.ago)

    # Stub Blob#reload globally to flip the in-memory references_count to 1
    # for any blob with this digest (we can't target a specific instance because
    # find_each materializes a fresh AR object inside the job).
    target_digest = digest
    Blob.class_eval do
      alias_method :__orig_reload_for_e1, :reload
      define_method(:reload) do |*args|
        result = __orig_reload_for_e1(*args)
        self.references_count = 1 if self.digest == target_digest
        result
      end
    end

    begin
      CleanupOrphanedBlobsJob.perform_now

      assert Blob.find_by(digest: digest).present?, "blob row should still exist (guard fired)"
      assert_equal true, @blob_store.exists?(digest), "blob file should still exist (guard fired)"
    ensure
      Blob.class_eval do
        alias_method :reload, :__orig_reload_for_e1
        remove_method :__orig_reload_for_e1
      end
    end
  end

  # e3: Blob row exists with references_count == 0 but the file is missing on disk.
  # FileUtils.rm_f is silent on missing files, so the job should destroy the row
  # without raising.
  test "perform deletes orphaned blob row even when file is missing on disk" do
    content = "ghost blob"
    digest = DigestCalculator.compute(content)
    Blob.create!(digest: digest, size: content.bytesize, references_count: 0, created_at: 2.hours.ago, updated_at: 2.hours.ago)
    assert_equal false, @blob_store.exists?(digest), "precondition: file should not exist"

    assert_nothing_raised do
      CleanupOrphanedBlobsJob.perform_now
    end

    assert_nil Blob.find_by(digest: digest)
    assert_equal false, @blob_store.exists?(digest)
  end

  # SEC-01: rows stored before digest validation existed may hold path-traversal
  # digests. GC must leave the target file alone and keep processing other rows.
  test "perform skips a blob row with a malformed digest and still collects the rest" do
    name = "victim-#{SecureRandom.hex(4)}.sqlite3"
    outside = File.join(File.dirname(@store_dir), name)
    File.write(outside, "precious")
    Blob.create!(digest: "sha256:../../#{name}", size: 1, references_count: 0, created_at: 2.hours.ago, updated_at: 2.hours.ago)

    content = "orphan after the bad row"
    digest = DigestCalculator.compute(content)
    @blob_store.put(digest, StringIO.new(content))
    Blob.create!(digest: digest, size: content.bytesize, references_count: 0, created_at: 2.hours.ago, updated_at: 2.hours.ago)

    assert_nothing_raised { CleanupOrphanedBlobsJob.perform_now }

    assert File.exist?(outside), "file outside the store must survive GC"
    assert Blob.find_by(digest: "sha256:../../#{name}").present?, "malformed row is left for the operator"
    assert_nil Blob.find_by(digest: digest)
  ensure
    FileUtils.rm_f(outside) if outside
  end

  # E-32: GC must preserve a blob that is shared across repositories.
  # Two repos each have a manifest referencing blob B (references_count = 2).
  # After deleting the manifest in repoA (which decrements references_count to 1),
  # the GC job MUST NOT delete B because it is still referenced by repoB.
  test "perform preserves blob shared across repos when one reference is removed" do
    content = "shared blob bytes"
    digest = DigestCalculator.compute(content)
    @blob_store.put(digest, StringIO.new(content))
    blob = Blob.create!(digest: digest, size: content.bytesize, references_count: 2)

    owner = identities(:tonny_google)
    repo_a = Repository.create!(name: "shared-blob-repo-a-#{SecureRandom.hex(4)}", owner_identity: owner)
    repo_b = Repository.create!(name: "shared-blob-repo-b-#{SecureRandom.hex(4)}", owner_identity: owner)

    manifest_a = repo_a.manifests.create!(
      digest: "sha256:shared-a-#{SecureRandom.hex(8)}",
      media_type: "application/vnd.docker.distribution.manifest.v2+json",
      payload: "{}", size: 2
    )
    manifest_b = repo_b.manifests.create!(
      digest: "sha256:shared-b-#{SecureRandom.hex(8)}",
      media_type: "application/vnd.docker.distribution.manifest.v2+json",
      payload: "{}", size: 2
    )
    Layer.create!(manifest: manifest_a, blob: blob, position: 0)
    Layer.create!(manifest: manifest_b, blob: blob, position: 0)
    # Tag both manifests so the orphan-manifest sweep does not destroy them.
    repo_a.tags.create!(name: "v1", manifest: manifest_a)
    repo_b.tags.create!(name: "v1", manifest: manifest_b)

    # Simulate the V2 destroy path on repoA: drop tags, decrement once
    # (references_count: 2 -> 1), then destroy the manifest in repoA.
    manifest_a.tags.destroy_all
    blob.decrement!(:references_count)
    manifest_a.destroy!

    CleanupOrphanedBlobsJob.perform_now

    assert Blob.exists?(digest: digest), "shared blob row must survive GC"
    assert_equal true, @blob_store.exists?(digest), "shared blob file must survive GC"
    assert_equal 1, blob.reload.references_count
    # Sanity: manifest in repoB still alive and still referencing the blob.
    assert Manifest.exists?(id: manifest_b.id)
  end

  # E-33: GC must remove orphan manifests (no tag pointing to them) and
  # decrement the references_count of every blob the manifest used. Blobs
  # whose only reference was the orphan manifest reach 0 and are deleted
  # on the next sweep.
  test "perform removes orphan manifests and decrements (then GCs) their blobs" do
    content = "orphan manifest blob"
    digest = DigestCalculator.compute(content)
    @blob_store.put(digest, StringIO.new(content))
    blob = Blob.create!(digest: digest, size: content.bytesize, references_count: 1, created_at: 2.hours.ago, updated_at: 2.hours.ago)

    repo = Repository.create!(
      name: "orphan-mfst-repo-#{SecureRandom.hex(4)}",
      owner_identity: identities(:tonny_google)
    )
    orphan_manifest = repo.manifests.create!(
      digest: "sha256:orphan-#{SecureRandom.hex(8)}",
      media_type: "application/vnd.docker.distribution.manifest.v2+json",
      payload: "{}", size: 2, untagged_at: 25.hours.ago
    )
    Layer.create!(manifest: orphan_manifest, blob: blob, position: 0)
    # Intentionally NO tag: this manifest is orphaned.

    assert_nil Tag.find_by(manifest_id: orphan_manifest.id), "precondition: no tag on orphan manifest"

    CleanupOrphanedBlobsJob.perform_now

    # Manifest is destroyed; its blob's references_count is decremented to 0.
    assert_nil Manifest.find_by(id: orphan_manifest.id), "orphan manifest must be destroyed"
    assert_equal 0, blob.reload.references_count, "blob references_count must be decremented"

    # Blob is still on disk because cleanup_orphaned_blobs ran BEFORE
    # cleanup_orphaned_manifests in this same pass — that's expected.
    # A second GC pass picks up the now-zero-ref blob.
    CleanupOrphanedBlobsJob.perform_now

    assert_nil Blob.find_by(digest: digest), "blob row must be GC'd on the next pass"
    assert_equal false, @blob_store.exists?(digest), "blob file must be GC'd on the next pass"
  end

  # A blob whose counter drifted negative (over-decrement bug) is still an
  # orphan and must be reclaimable. The `<= 0` selection self-heals it.
  test "perform GCs a blob whose references_count is negative and unreferenced" do
    content = "negative-count orphan"
    digest = DigestCalculator.compute(content)
    @blob_store.put(digest, StringIO.new(content))
    Blob.create!(digest: digest, size: content.bytesize, references_count: -1, created_at: 2.hours.ago, updated_at: 2.hours.ago)

    CleanupOrphanedBlobsJob.perform_now

    assert_nil Blob.find_by(digest: digest)
    assert_equal false, @blob_store.exists?(digest)
  end

  # Safety net: a blob a live Layer still points to must NEVER be deleted, even
  # if its counter is wrong (0 or negative). Without this guard, widening the
  # GC selection to `<= 0` would delete a referenced blob → data loss.
  test "perform never deletes a blob a live layer still references" do
    content = "referenced but mis-counted"
    digest = DigestCalculator.compute(content)
    @blob_store.put(digest, StringIO.new(content))
    blob = Blob.create!(digest: digest, size: content.bytesize, references_count: -1, created_at: 2.hours.ago, updated_at: 2.hours.ago)

    repo = Repository.create!(
      name: "guard-repo-#{SecureRandom.hex(4)}",
      owner_identity: identities(:tonny_google)
    )
    manifest = repo.manifests.create!(
      digest: "sha256:guard-#{SecureRandom.hex(8)}",
      media_type: "application/vnd.docker.distribution.manifest.v2+json",
      payload: "{}", size: 2
    )
    repo.tags.create!(name: "keep", manifest: manifest) # keep manifest non-orphan
    Layer.create!(manifest: manifest, blob: blob, position: 0)

    CleanupOrphanedBlobsJob.perform_now

    assert Blob.exists?(id: blob.id), "blob with a live layer must survive GC"
    assert_equal true, @blob_store.exists?(digest), "blob file with a live layer must survive GC"
  end

  # A freshly-created orphan blob (references_count 0, no manifest yet) is an
  # in-flight push: the client uploaded/mounted it and will PUT the manifest
  # that references it momentarily. GC must NOT delete it inside the grace
  # window, or a concurrent push fails with "layer blob not found".
  test "perform does NOT delete a recently-created unreferenced blob (grace window)" do
    content = "in-flight blob"
    digest = DigestCalculator.compute(content)
    @blob_store.put(digest, StringIO.new(content))
    Blob.create!(digest: digest, size: content.bytesize, references_count: 0) # created now

    CleanupOrphanedBlobsJob.perform_now

    assert Blob.exists?(digest: digest), "recently-created blob must survive the grace window"
    assert_equal true, @blob_store.exists?(digest)
  end

  # G5: a blob created long ago but RE-REFERENCED recently (its updated_at
  # bumped by an in-flight push HEAD / cross-repo mount / re-finalize) must
  # survive GC. The grace window keys on updated_at, not created_at, so a
  # long-lived briefly-unreferenced blob is not reclaimed out from under a push
  # that is about to reference it.
  test "perform does NOT delete a long-lived blob that was re-referenced recently" do
    content = "re-referenced blob"
    digest = DigestCalculator.compute(content)
    @blob_store.put(digest, StringIO.new(content))
    blob = Blob.create!(digest: digest, size: content.bytesize, references_count: 0,
                        created_at: 2.hours.ago, updated_at: 2.hours.ago)
    # An in-flight push touches the blob (HEAD/mount/finalize) just before GC runs.
    blob.touch

    CleanupOrphanedBlobsJob.perform_now

    assert Blob.exists?(digest: digest), "a recently re-referenced blob must survive GC"
    assert_equal true, @blob_store.exists?(digest), "its file must survive GC"
  end

  # A manifest's config blob is referenced via manifests.config_digest, NOT via
  # a Layer row, and never gets references_count incremented. GC must still
  # treat it as live, or every pushed image loses its config blob.
  test "perform never deletes a config blob referenced by a live manifest" do
    config = "image config json"
    config_digest = DigestCalculator.compute(config)
    @blob_store.put(config_digest, StringIO.new(config))
    config_blob = Blob.create!(digest: config_digest, size: config.bytesize, references_count: 0, created_at: 2.hours.ago, updated_at: 2.hours.ago)

    layer = "layer bytes"
    layer_digest = DigestCalculator.compute(layer)
    @blob_store.put(layer_digest, StringIO.new(layer))
    layer_blob = Blob.create!(digest: layer_digest, size: layer.bytesize, references_count: 1)

    repo = Repository.create!(name: "cfg-repo-#{SecureRandom.hex(4)}", owner_identity: identities(:tonny_google))
    manifest = repo.manifests.create!(
      digest: "sha256:cfg-#{SecureRandom.hex(8)}",
      media_type: "application/vnd.docker.distribution.manifest.v2+json",
      payload: "{}", size: 2, config_digest: config_digest
    )
    repo.tags.create!(name: "v1", manifest: manifest)
    Layer.create!(manifest: manifest, blob: layer_blob, position: 0)

    CleanupOrphanedBlobsJob.perform_now

    assert Blob.exists?(id: config_blob.id), "config blob of a live manifest must survive GC"
    assert_equal true, @blob_store.exists?(config_digest), "config blob file must survive GC"
  end

  # delete-auth.DA1 — the candidate is re-read after selection, so a change
  # made between the selection query and the delete keeps the blob.
  test "perform keeps a candidate touched after selection" do
    travel_to Time.zone.local(2026, 12, 7, 12, 0, 0) do
      blob, digest = old_orphan_blob("touched after selection")

      after_selection(blob) do
        travel 30.seconds
        Blob.where(id: blob.id).update_all(updated_at: Time.current)
      end

      assert Blob.exists?(id: blob.id), "a blob touched after selection must survive GC"
      assert_equal true, @blob_store.exists?(digest)
    end
  end

  test "perform keeps a candidate that gains a layer reference after selection" do
    blob, digest = old_orphan_blob("layer added after selection")

    after_selection(blob) do
      manifest = guard_manifest
      Layer.create!(manifest: manifest, blob: blob, position: 0) # counter stays 0
    end

    assert Blob.exists?(id: blob.id), "a blob referenced as a layer after selection must survive GC"
    assert_equal true, @blob_store.exists?(digest)
  end

  test "perform keeps a candidate that becomes a config blob after selection" do
    blob, digest = old_orphan_blob("config added after selection")

    after_selection(blob) { guard_manifest(config_digest: digest) }

    assert Blob.exists?(id: blob.id), "a blob referenced as a config after selection must survive GC"
    assert_equal true, @blob_store.exists?(digest)
  end

  test "perform keeps a blob touched exactly one hour ago" do
    travel_to Time.zone.local(2026, 12, 7, 12, 0, 0) do
      blob, digest = old_orphan_blob("exactly one hour", updated_at: 1.hour.ago)

      CleanupOrphanedBlobsJob.perform_now

      assert Blob.exists?(id: blob.id), "exactly one hour old is still inside the grace"
      assert_equal true, @blob_store.exists?(digest)
    end
  end

  test "perform removes a blob touched one hour and one second ago" do
    travel_to Time.zone.local(2026, 12, 7, 12, 0, 0) do
      blob, digest = old_orphan_blob("past one hour", updated_at: 1.hour.ago - 1.second)

      CleanupOrphanedBlobsJob.perform_now

      assert_not Blob.exists?(id: blob.id), "past the grace an unreferenced blob is collected"
      assert_equal false, @blob_store.exists?(digest)
    end
  end

  # --- INT-05: a tagless manifest gets a 24-hour grace ---

  test "perform keeps a manifest pushed by digest only until 24 hours after it was stored" do
    repo = orphan_repo
    manifest = push_manifest(@blob_store, repo.name, [ store_layer(@blob_store, 10) ])

    CleanupOrphanedBlobsJob.perform_now
    assert Manifest.exists?(manifest.id), "a digest-only push must survive the next GC"

    travel(24.hours - 1.minute) { CleanupOrphanedBlobsJob.perform_now }
    assert Manifest.exists?(manifest.id), "a digest-only push must survive inside the grace"

    travel(24.hours + 1.minute) { CleanupOrphanedBlobsJob.perform_now }
    assert_not Manifest.exists?(manifest.id), "a digest-only push is collected after the grace"
  end

  test "perform keeps an old manifest right after its tag moves to a new one, and removes it 24 hours later" do
    repo = orphan_repo
    old = push_manifest(@blob_store, repo.name, [ store_layer(@blob_store, 10) ], tag: "stable")
    old.update_columns(created_at: 30.days.ago, updated_at: 30.days.ago)
    new = push_manifest(@blob_store, repo.name, [ store_layer(@blob_store, 20) ], tag: "stable")

    CleanupOrphanedBlobsJob.perform_now
    assert Manifest.exists?(old.id), "an old manifest must survive the GC right after its tag moves"

    travel(24.hours + 1.minute) { CleanupOrphanedBlobsJob.perform_now }
    assert_not Manifest.exists?(old.id), "the old manifest is collected after the grace"
    assert Manifest.exists?(new.id)
  end

  test "perform keeps a manifest whose last tag was deleted until 24 hours later" do
    repo = orphan_repo
    manifest = push_manifest(@blob_store, repo.name, [ store_layer(@blob_store, 10) ], tag: "gone")
    manifest.update_columns(created_at: 30.days.ago, updated_at: 30.days.ago)
    repo.tags.find_by!(name: "gone").destroy!

    CleanupOrphanedBlobsJob.perform_now
    assert Manifest.exists?(manifest.id), "a manifest must survive the GC right after its last tag is deleted"

    travel(24.hours + 1.minute) { CleanupOrphanedBlobsJob.perform_now }
    assert_not Manifest.exists?(manifest.id)
  end

  test "perform keeps a candidate whose grace restarts after selection" do
    repo = orphan_repo
    candidate = push_manifest(@blob_store, repo.name, [ store_layer(@blob_store, 10) ])

    travel(24.hours + 1.minute) do
      # Tagged and untagged again after selection: its grace starts over.
      before_lock(repo) do
        tag = repo.tags.create!(name: "brief", manifest: candidate)
        tag.destroy!
      end
    end

    assert Manifest.exists?(candidate.id), "a manifest untagged again after selection must get a fresh grace"
  end

  # A release from before untagged_at (an old process during a deploy, or a
  # rollback) leaves it NULL on the tagless manifests it creates.
  test "perform starts the grace of a tagless manifest with no untagged_at, and removes it 24 hours later" do
    repo = orphan_repo
    manifest = push_manifest(@blob_store, repo.name, [ store_layer(@blob_store, 10) ])
    manifest.update_columns(untagged_at: nil, created_at: 30.days.ago, updated_at: 30.days.ago)

    freeze_time do
      CleanupOrphanedBlobsJob.perform_now

      assert Manifest.exists?(manifest.id), "a manifest whose grace was never started must not be deleted in the same run"
      assert_equal Time.current, manifest.reload.untagged_at
    end

    travel(24.hours + 1.minute) { CleanupOrphanedBlobsJob.perform_now }
    assert_not Manifest.exists?(manifest.id), "it is collected after the normal grace"
  end

  test "perform leaves untagged_at NULL on a tagged manifest" do
    repo = orphan_repo
    manifest = push_manifest(@blob_store, repo.name, [ store_layer(@blob_store, 10) ], tag: "kept")

    CleanupOrphanedBlobsJob.perform_now

    assert_nil manifest.reload.untagged_at
  end

  test "a digest-only push of an untagged manifest restarts its grace" do
    repo = orphan_repo
    layers = [ store_layer(@blob_store, 10) ]
    manifest = push_manifest(@blob_store, repo.name, layers)
    manifest.update_columns(untagged_at: 23.hours.ago)

    push_manifest(@blob_store, repo.name, layers)
    travel(2.hours) { CleanupOrphanedBlobsJob.perform_now }

    assert Manifest.exists?(manifest.id), "storing the manifest again restarts its grace"
  end

  # --- delete-auth.DA2: orphan manifests and repository size ---

  test "perform leaves the repository size equal to the remaining layers, down to the last manifest" do
    repo = orphan_repo
    a, b, c = store_layer(@blob_store, 100), store_layer(@blob_store, 20), store_layer(@blob_store, 3)
    orphan = age_untagged(push_manifest(@blob_store, repo.name, [ a, a, b ]))
    kept = push_manifest(@blob_store, repo.name, [ b, c ], tag: "kept")
    assert_equal 2 * 100 + 20 + 20 + 3, repo.reload.total_size

    CleanupOrphanedBlobsJob.perform_now

    assert_not Manifest.exists?(orphan.id)
    assert_equal [ 0, 1, 1 ], [ a, b, c ].map { |layer| references_count(layer) }
    assert_equal 20 + 3, repo.reload.total_size

    repo.tags.find_by!(name: "kept").destroy!
    age_untagged(kept)
    CleanupOrphanedBlobsJob.perform_now

    assert_not Manifest.exists?(kept.id)
    assert_equal [ 0, 0, 0 ], [ a, b, c ].map { |layer| references_count(layer) }
    assert_equal 0, repo.reload.total_size
  end

  test "perform rolls back an orphan manifest delete that fails, and the next run deletes it" do
    repo = orphan_repo
    a, b = store_layer(@blob_store, 100), store_layer(@blob_store, 20)
    orphan = age_untagged(push_manifest(@blob_store, repo.name, [ a, a, b ]))
    push_manifest(@blob_store, repo.name, [ b ], tag: "kept")
    before = delete_state(repo)

    fail_after_size_refresh do
      assert_raises(RuntimeError) { CleanupOrphanedBlobsJob.perform_now }
    end

    assert_equal before, delete_state(repo)

    CleanupOrphanedBlobsJob.perform_now

    assert_not Manifest.exists?(orphan.id)
    assert_equal [ 0, 1 ], [ a, b ].map { |layer| references_count(layer) }
    assert_equal 20, repo.reload.total_size
  end

  test "perform keeps an orphan manifest tagged after selection" do
    repo = orphan_repo
    a = store_layer(@blob_store, 100)
    candidate = age_untagged(push_manifest(@blob_store, repo.name, [ a, a ]))
    before = delete_state(repo)

    # A push tagging the candidate commits before the sweep takes the
    # repository lock it shares with the push path.
    before_lock(repo) { repo.tags.create!(name: "retagged", manifest: candidate) }

    assert Manifest.exists?(candidate.id), "a manifest tagged after selection must survive"
    assert_equal before.except(:tags), delete_state(repo).except(:tags)
    assert_equal 2, references_count(a)
  end

  test "perform skips an orphan whose repository is deleted before the job reads it, and finishes the rest" do
    gone = orphan_repo
    candidate = age_untagged(push_manifest(@blob_store, gone.name, [ store_layer(@blob_store, 10) ]))
    other, other_orphan, upload = rest_of_sweep

    before_repository_read(candidate) { gone.destroy! }

    assert_not Repository.exists?(gone.id)
    assert_rest_of_sweep_done(other, other_orphan, upload)
  end

  test "perform skips an orphan whose repository is deleted before the lock, and finishes the rest" do
    gone = orphan_repo
    age_untagged(push_manifest(@blob_store, gone.name, [ store_layer(@blob_store, 10) ]))
    other, other_orphan, upload = rest_of_sweep

    before_lock(gone) { gone.destroy! }

    assert_not Repository.exists?(gone.id)
    assert_rest_of_sweep_done(other, other_orphan, upload)
  end

  # cleanup_stale_uploads happy-path companion (older than UPLOAD_TTL -> deleted)
  test "perform removes upload dirs idle for more than 24 hours" do
    uuid = SecureRandom.uuid
    upload_dir = File.join(@store_dir, "uploads", uuid)
    FileUtils.mkdir_p(upload_dir)
    File.write(File.join(upload_dir, "startedat"), 25.hours.ago.iso8601)

    CleanupOrphanedBlobsJob.perform_now

    assert_equal false, Dir.exist?(upload_dir), "stale upload dir should be removed"
  end

  # The session TTL is 24 hours, not the 1-hour published-blob grace.
  test "perform keeps upload dirs idle for less than 24 hours" do
    uuid = SecureRandom.uuid
    upload_dir = File.join(@store_dir, "uploads", uuid)
    FileUtils.mkdir_p(upload_dir)
    File.write(File.join(upload_dir, "startedat"), 2.hours.ago.iso8601)

    CleanupOrphanedBlobsJob.perform_now

    assert Dir.exist?(upload_dir), "an upload idle for 2 hours is still live"
  end

  # cleanup_stale_uploads negative companion (younger than max_age -> kept)
  test "perform keeps upload dirs younger than 1 hour" do
    uuid = SecureRandom.uuid
    upload_dir = File.join(@store_dir, "uploads", uuid)
    FileUtils.mkdir_p(upload_dir)
    File.write(File.join(upload_dir, "startedat"), 5.minutes.ago.iso8601)

    CleanupOrphanedBlobsJob.perform_now

    assert Dir.exist?(upload_dir), "fresh upload dir should be preserved"
  end

  # e5: an unparseable startedat file. Per docs/qa-audit/TEST_PLAN.md (UC-JOB-001)
  # the spec expectation is that the dir is "skipped silently" and left in place.
  # NOTE: BlobStore#cleanup_stale_uploads (app/services/blob_store.rb:99) calls
  # Time.parse with no rescue, so this test asserts the spec — if it fails, that
  # signals a production-code gap to surface back to the caller.
  test "perform does not raise on unparseable startedat and leaves dir in place" do
    uuid = SecureRandom.uuid
    upload_dir = File.join(@store_dir, "uploads", uuid)
    FileUtils.mkdir_p(upload_dir)
    File.write(File.join(upload_dir, "startedat"), "not-a-timestamp")

    assert_nothing_raised do
      CleanupOrphanedBlobsJob.perform_now
    end

    assert Dir.exist?(upload_dir), "unparseable upload dir should be left in place"
  end

  # --- R3: upload session rows ---

  def upload_repo
    @upload_repo ||= Repository.create!(name: "upload-repo-#{SecureRandom.hex(4)}", owner_identity: identities(:tonny_google))
  end

  def session_dir(uuid)
    File.join(@store_dir, "uploads", uuid)
  end

  def write_session(uuid, started:)
    FileUtils.mkdir_p(session_dir(uuid))
    File.write(File.join(session_dir(uuid), "startedat"), started.is_a?(String) ? started : started.iso8601)
  end

  test "perform removes a stale session's directory and its row together" do
    upload = upload_repo.blob_uploads.create!(uuid: SecureRandom.uuid, created_at: 25.hours.ago)
    write_session(upload.uuid, started: 25.hours.ago)

    CleanupOrphanedBlobsJob.perform_now

    assert_not Dir.exist?(session_dir(upload.uuid))
    assert_not BlobUpload.exists?(upload.id)
  end

  test "perform keeps an old session row whose directory had recent activity" do
    upload = upload_repo.blob_uploads.create!(uuid: SecureRandom.uuid, created_at: 48.hours.ago)
    write_session(upload.uuid, started: 48.hours.ago)
    File.write(File.join(session_dir(upload.uuid), "data"), "chunk")

    CleanupOrphanedBlobsJob.perform_now

    assert Dir.exist?(session_dir(upload.uuid))
    assert BlobUpload.exists?(upload.id)
  end

  test "perform keeps the row of a session whose start time is corrupt" do
    upload = upload_repo.blob_uploads.create!(uuid: SecureRandom.uuid, created_at: 48.hours.ago)
    write_session(upload.uuid, started: "not-a-timestamp")

    CleanupOrphanedBlobsJob.perform_now

    assert Dir.exist?(session_dir(upload.uuid))
    assert BlobUpload.exists?(upload.id)
  end

  test "perform removes a row whose directory is gone once it is older than 24 hours" do
    old = upload_repo.blob_uploads.create!(uuid: SecureRandom.uuid, created_at: 25.hours.ago)
    young = upload_repo.blob_uploads.create!(uuid: SecureRandom.uuid, created_at: 1.hour.ago)

    CleanupOrphanedBlobsJob.perform_now

    assert_not BlobUpload.exists?(old.id), "a row with no directory for over 24 hours is reclaimed"
    assert BlobUpload.exists?(young.id), "a young row without a directory is left for the next run"
  end

  test "perform removes a stale directory that has no row (monolithic leftovers)" do
    uuid = SecureRandom.uuid
    write_session(uuid, started: 25.hours.ago)
    File.write(File.join(session_dir(uuid), "data"), "partial")
    File.utime(25.hours.ago.to_time, 25.hours.ago.to_time, File.join(session_dir(uuid), "data"))

    CleanupOrphanedBlobsJob.perform_now

    assert_not Dir.exist?(session_dir(uuid))
  end

  test "perform is repeatable over upload sessions" do
    upload = upload_repo.blob_uploads.create!(uuid: SecureRandom.uuid, created_at: 25.hours.ago)
    write_session(upload.uuid, started: 25.hours.ago)

    assert_nothing_raised do
      CleanupOrphanedBlobsJob.perform_now
      CleanupOrphanedBlobsJob.perform_now
    end
    assert_not BlobUpload.exists?(upload.id)
  end

  # A partly deleted session is never put back, so its row goes too: a later
  # PATCH/PUT then gets BLOB_UPLOAD_UNKNOWN instead of refilling a fresh data file.
  test "perform removes the row of a session it could only partly delete" do
    upload = upload_repo.blob_uploads.create!(uuid: SecureRandom.uuid, created_at: 25.hours.ago)
    write_session(upload.uuid, started: 25.hours.ago)

    fail_partial_session_delete { CleanupOrphanedBlobsJob.perform_now }

    assert_not Dir.exist?(session_dir(upload.uuid))
    assert_not BlobUpload.exists?(upload.id)
  end

  test "perform removes stale blob temp files and keeps new ones" do
    travel_to Time.utc(2026, 12, 7, 12) do
      target = @blob_store.path_for("sha256:ab#{'0' * 62}")
      stale = "#{target}.#{SecureRandom.hex(8)}.tmp"
      fresh = "#{target}.#{SecureRandom.hex(8)}.tmp"
      FileUtils.mkdir_p(File.dirname(target))
      File.write(stale, "partial blob")
      File.write(fresh, "partial blob")
      File.utime(25.hours.ago.to_time, 25.hours.ago.to_time, stale)
      File.utime(Time.current.to_time, Time.current.to_time, fresh)

      CleanupOrphanedBlobsJob.perform_now

      assert File.exist?(fresh), "fresh blob temp file should be preserved"
      assert_not File.exist?(stale), "stale blob temp file should be removed"
    end
  end

  private

  # Moves a tagless manifest's grace start past Manifest::UNTAGGED_GRACE_PERIOD.
  def age_untagged(manifest)
    manifest.tap { |m| m.update_columns(untagged_at: 25.hours.ago) }
  end

  def orphan_repo
    Repository.create!(name: "orphan-size-#{SecureRandom.hex(4)}", owner_identity: identities(:tonny_google))
  end

  # Work the sweep must still finish after skipping a vanished repository:
  # an orphan selected after it and a stale upload session.
  def rest_of_sweep
    other = orphan_repo
    other_orphan = age_untagged(push_manifest(@blob_store, other.name, [ store_layer(@blob_store, 20) ]))
    upload = upload_repo.blob_uploads.create!(uuid: SecureRandom.uuid, created_at: 25.hours.ago)
    write_session(upload.uuid, started: 25.hours.ago)
    [ other, other_orphan, upload ]
  end

  def assert_rest_of_sweep_done(other, other_orphan, upload)
    assert_not Manifest.exists?(other_orphan.id), "an orphan selected after the vanished repository is still deleted"
    assert_equal 0, other.reload.total_size
    assert_not BlobUpload.exists?(upload.id), "stale upload sessions are still cleaned"
  end

  # Runs the job, applying the block once after the selection query yielded
  # +candidate+ and before the job reads its repository.
  def before_repository_read(candidate)
    hook = -> { yield }
    target_id = candidate.id
    fired = false
    original = Manifest.instance_method(:repository)
    Manifest.define_method(:repository) do |*args|
      if id == target_id && !fired
        fired = true
        hook.call
      end
      original.bind_call(self, *args)
    end
    CleanupOrphanedBlobsJob.perform_now
    assert fired, "the sweep never read the candidate's repository: the seam was not reached"
  ensure
    Manifest.remove_method(:repository) if original
  end

  # Runs the job, applying the block once just before the job takes the
  # lock on +repository+.
  def before_lock(repository)
    hook = -> { yield }
    target_id = repository.id
    fired = false
    original = Repository.instance_method(:with_lock)
    Repository.define_method(:with_lock) do |*args, **kwargs, &block|
      if id == target_id && !fired
        fired = true
        hook.call
      end
      original.bind_call(self, *args, **kwargs, &block)
    end
    CleanupOrphanedBlobsJob.perform_now
    assert fired, "the sweep never locked the repository: the seam was not reached"
  ensure
    Repository.remove_method(:with_lock) if original
  end

  def old_orphan_blob(content, updated_at: 2.hours.ago)
    digest = DigestCalculator.compute(content)
    @blob_store.put(digest, StringIO.new(content))
    blob = Blob.create!(digest: digest, size: content.bytesize, references_count: 0,
                        created_at: updated_at, updated_at: updated_at)
    [ blob, digest ]
  end

  def guard_manifest(config_digest: nil)
    repo = Repository.create!(name: "grace-repo-#{SecureRandom.hex(4)}", owner_identity: identities(:tonny_google))
    manifest = repo.manifests.create!(
      digest: "sha256:grace-#{SecureRandom.hex(8)}",
      media_type: "application/vnd.docker.distribution.manifest.v2+json",
      payload: "{}", size: 2, config_digest: config_digest
    )
    repo.tags.create!(name: "keep", manifest: manifest) # keep manifest non-orphan
    manifest
  end

  # Runs the job, applying the block once to the target blob after the
  # selection query yielded it and before the job re-reads it.
  def after_selection(target)
    hook = -> { yield }
    target_id = target.id
    fired = false
    original = Blob.instance_method(:reload)
    owned = original.owner == Blob
    Blob.define_method(:reload) do |*args|
      if id == target_id && !fired
        fired = true
        hook.call
      end
      original.bind_call(self, *args)
    end
    CleanupOrphanedBlobsJob.perform_now
  ensure
    owned ? Blob.define_method(:reload, original) : Blob.remove_method(:reload)
  end
end
