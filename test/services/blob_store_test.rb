require "test_helper"

class BlobStoreTest < ActiveSupport::TestCase
  include UploadCleanupHelpers

  def storage_dir
    @storage_dir ||= Dir.mktmpdir
  end

  def store
    @store ||= BlobStore.new(storage_dir)
  end

  teardown do
    FileUtils.rm_rf(storage_dir)
  end

  test "put and get stores and retrieves a blob by digest" do
    content = "hello blob"
    digest = DigestCalculator.compute(content)

    store.put(digest, StringIO.new(content))
    io = store.get(digest)
    assert_equal content, io.read
  end

  test "put skips write if blob already exists" do
    content = "hello blob"
    digest = DigestCalculator.compute(content)

    store.put(digest, StringIO.new(content))
    path = store.path_for(digest)
    mtime_before = File.mtime(path)

    sleep 0.01
    store.put(digest, StringIO.new(content))
    assert_equal mtime_before, File.mtime(path)
  end

  test "exists? returns false for non-existent blob" do
    assert_equal false, store.exists?("sha256:#{"0" * 64}")
  end

  test "exists? returns true after storing" do
    content = "test"
    digest = DigestCalculator.compute(content)
    store.put(digest, StringIO.new(content))
    assert_equal true, store.exists?(digest)
  end

  test "delete removes blob from disk" do
    content = "test"
    digest = DigestCalculator.compute(content)
    store.put(digest, StringIO.new(content))
    store.delete(digest)
    assert_equal false, store.exists?(digest)
  end

  test "path_for uses sharded directory structure" do
    hex = "aabbccdd" + ("0" * 56)
    path = store.path_for("sha256:#{hex}")
    assert_includes path, "/blobs/sha256/aa/#{hex}"
  end

  test "size returns file size" do
    content = "hello blob"
    digest = DigestCalculator.compute(content)
    store.put(digest, StringIO.new(content))
    assert_equal content.bytesize, store.size(digest)
  end

  test "upload lifecycle creates, appends, and finalizes an upload" do
    uuid = SecureRandom.uuid

    store.create_upload(uuid)
    assert_equal 0, store.upload_size(uuid)

    chunk1 = "hello "
    chunk2 = "world"
    store.append_upload(uuid, StringIO.new(chunk1))
    assert_equal 6, store.upload_size(uuid)

    store.append_upload(uuid, StringIO.new(chunk2))
    assert_equal 11, store.upload_size(uuid)

    content = chunk1 + chunk2
    digest = DigestCalculator.compute(content)
    store.finalize_upload(uuid, digest)

    assert_equal true, store.exists?(digest)
    assert_equal content, store.get(digest).read
  end

  test "upload lifecycle raises DigestMismatch on finalize with wrong digest" do
    uuid = SecureRandom.uuid
    store.create_upload(uuid)
    store.append_upload(uuid, StringIO.new("hello"))

    assert_raises(Registry::DigestMismatch) do
      store.finalize_upload(uuid, "sha256:#{"0" * 64}")
    end
  end

  test "upload lifecycle cancels an upload and cleans up" do
    uuid = SecureRandom.uuid
    store.create_upload(uuid)
    store.append_upload(uuid, StringIO.new("data"))
    store.cancel_upload(uuid)

    assert_raises(Errno::ENOENT) { store.upload_size(uuid) }
  end

  test "cleanup_stale_uploads removes uploads older than max_age" do
    uuid = SecureRandom.uuid
    store.create_upload(uuid)
    store.append_upload(uuid, StringIO.new("data"))

    # Backdate both activity sources: the data file's mtime wins when present.
    startedat_path = File.join(storage_dir, "uploads", uuid, "startedat")
    File.write(startedat_path, 2.hours.ago.iso8601)
    File.utime(2.hours.ago.to_time, 2.hours.ago.to_time, File.join(storage_dir, "uploads", uuid, "data"))

    store.cleanup_stale_uploads(max_age: 1.hour)
    assert_equal false, Dir.exist?(File.join(storage_dir, "uploads", uuid))
  end

  # SEC-01: a digest is turned into a filesystem path, so anything other than
  # `<sha256|sha512>:<hex>` must be refused before it reaches File.join.
  test "path_for rejects malformed digests instead of building a path from them" do
    [ "sha256:../../production.sqlite3", "..:../../x", "sha256:abc", "sha256", nil ].each do |digest|
      assert_raises(Registry::DigestInvalid, "expected #{digest.inspect} to be rejected") do
        store.path_for(digest)
      end
    end
  end

  test "delete with a path-traversal digest never touches files outside the store" do
    name = "victim-#{SecureRandom.hex(4)}.sqlite3"
    outside = File.join(File.dirname(storage_dir), name)
    File.write(outside, "precious")

    # <root>/blobs/sha256/<"..">/../../<name> resolves to <root>/../<name>.
    assert_raises(Registry::DigestInvalid) { store.delete("sha256:../../#{name}") }
    assert File.exist?(outside)
  ensure
    FileUtils.rm_f(outside) if outside
  end

  # INT-09: a PATCH that lands on the same session while the upload is being
  # finalized must never end up inside a blob stored under the requested digest.
  # Simulated by appending bytes to the upload file every time it is re-opened
  # for reading after the first time.
  test "finalize_upload stores exactly the bytes it verified even if a chunk lands mid-finalize" do
    uuid = SecureRandom.uuid
    content = SecureRandom.random_bytes(4096)
    digest = DigestCalculator.compute(content)
    store.create_upload(uuid)
    store.append_upload(uuid, StringIO.new(content))
    data_path = File.join(storage_dir, "uploads", uuid, "data")

    reads = 0
    File.define_singleton_method(:open) do |*args, **kwargs, &block|
      if args[0] == data_path && args[1] == "rb"
        reads += 1
        File.binwrite(data_path, "INJECTED", mode: "ab") if reads > 1
      end
      super(*args, **kwargs, &block)
    end

    begin
      store.finalize_upload(uuid, digest)
    rescue Registry::DigestMismatch
      # Rejecting the finalize is an acceptable outcome; storing wrong bytes is not.
    ensure
      File.singleton_class.remove_method(:open)
    end

    if store.exists?(digest)
      assert_equal digest, DigestCalculator.compute(File.binread(store.path_for(digest)))
    end
  end

  # VAL-02: PUT with an empty body and no prior PATCH is a valid 0-byte blob.
  test "finalize_upload stores an empty blob when no data was ever appended" do
    uuid = SecureRandom.uuid
    digest = DigestCalculator.compute("")
    store.create_upload(uuid)

    store.finalize_upload(uuid, digest)

    assert_equal "", File.binread(store.path_for(digest))
  end

  test "finalize_upload does not leave temp files behind when the digest does not match" do
    uuid = SecureRandom.uuid
    store.create_upload(uuid)
    store.append_upload(uuid, StringIO.new("hello"))

    assert_raises(Registry::DigestMismatch) { store.finalize_upload(uuid, "sha256:#{"0" * 64}") }
    assert_empty Dir.glob(File.join(storage_dir, "blobs", "**", "*.tmp"))
  end

  # --- R3: 24-hour upload session expiry ---

  def upload_path(uuid, file = nil)
    File.join(*[ storage_dir, "uploads", uuid, file ].compact)
  end

  # A session whose activity time is `at`: `data:` sets the data file's mtime,
  # `started:` writes the startedat file (a Time is written as iso8601).
  def make_session(data: nil, started: nil)
    uuid = SecureRandom.uuid
    FileUtils.mkdir_p(upload_path(uuid))
    File.write(upload_path(uuid, "startedat"), started.is_a?(String) ? started : started.iso8601) unless started.nil?
    if data
      File.write(upload_path(uuid, "data"), "chunk")
      File.utime(data.to_time, data.to_time, upload_path(uuid, "data"))
    end
    uuid
  end

  test "UPLOAD_TTL is 24 hours and is the cleanup default" do
    assert_equal 24.hours, BlobStore::UPLOAD_TTL
    travel_to Time.utc(2026, 12, 7, 12) do
      stale = make_session(started: 25.hours.ago)
      fresh = make_session(started: 23.hours.ago)

      assert_equal [ stale ], store.cleanup_stale_uploads
      assert Dir.exist?(upload_path(fresh))
    end
  end

  test "cleanup_stale_uploads keeps an old session that received a recent chunk" do
    travel_to Time.utc(2026, 12, 7, 12) do
      uuid = make_session(started: 48.hours.ago, data: 1.minute.ago)

      assert_equal [], store.cleanup_stale_uploads
      assert Dir.exist?(upload_path(uuid))
    end
  end

  test "cleanup_stale_uploads uses the data file mtime over startedat" do
    travel_to Time.utc(2026, 12, 7, 12) do
      uuid = make_session(started: 1.minute.ago, data: 25.hours.ago)

      assert_equal [ uuid ], store.cleanup_stale_uploads
      assert_not Dir.exist?(upload_path(uuid))
    end
  end

  test "cleanup_stale_uploads keeps a session exactly 24 hours old and removes one a second older" do
    travel_to Time.utc(2026, 12, 7, 12) do
      started_exact = make_session(started: 24.hours.ago)
      data_exact = make_session(data: 24.hours.ago)
      started_over = make_session(started: 24.hours.ago - 1.second)
      data_over = make_session(data: 24.hours.ago - 1.second)

      assert_equal [ data_over, started_over ].sort, store.cleanup_stale_uploads.sort
      assert Dir.exist?(upload_path(started_exact))
      assert Dir.exist?(upload_path(data_exact))
    end
  end

  test "cleanup_stale_uploads judges a session with no chunks by startedat" do
    travel_to Time.utc(2026, 12, 7, 12) do
      uuid = SecureRandom.uuid
      store.create_upload(uuid)
      File.write(upload_path(uuid, "startedat"), 25.hours.ago.iso8601)

      assert_equal [ uuid ], store.cleanup_stale_uploads
    end
  end

  test "cleanup_stale_uploads keeps sessions whose activity time cannot be determined" do
    travel_to Time.utc(2026, 12, 7, 12) do
      missing = make_session
      corrupt = make_session(started: "not-a-timestamp")
      empty = make_session(started: "")
      File.write(File.join(storage_dir, "uploads", "stray-file"), "x")

      assert_equal [], store.cleanup_stale_uploads
      [ missing, corrupt, empty ].each { |uuid| assert Dir.exist?(upload_path(uuid)) }
    end
  end

  test "cleanup_stale_uploads is repeatable" do
    travel_to Time.utc(2026, 12, 7, 12) do
      uuid = make_session(started: 25.hours.ago)

      assert_equal [ uuid ], store.cleanup_stale_uploads
      assert_equal [], store.cleanup_stale_uploads
    end
  end

  test "cleanup_stale_uploads returns [] when there is no uploads directory" do
    assert_equal [], store.cleanup_stale_uploads
  end

  def make_temp_blob(at:)
    digest = "sha256:ab#{'0' * 62}"
    path = "#{store.path_for(digest)}.#{SecureRandom.hex(8)}.tmp"
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, "partial blob")
    File.utime(at.to_time, at.to_time, path)
    path
  end

  test "cleanup_stale_temp_files removes and counts a 25-hour-old temp file" do
    travel_to Time.utc(2026, 12, 7, 12) do
      stale = make_temp_blob(at: 25.hours.ago)

      assert_equal 1, store.cleanup_stale_temp_files
      assert_not File.exist?(stale)
    end
  end

  test "cleanup_stale_temp_files keeps a new temp file" do
    travel_to Time.utc(2026, 12, 7, 12) do
      fresh = make_temp_blob(at: Time.current)

      assert_equal 0, store.cleanup_stale_temp_files
      assert File.exist?(fresh)
    end
  end

  test "cleanup_stale_temp_files preserves an old published blob and its contents" do
    travel_to Time.utc(2026, 12, 7, 12) do
      content = "published blob"
      digest = DigestCalculator.compute(content)
      store.put(digest, StringIO.new(content))
      path = store.path_for(digest)
      File.utime(25.hours.ago.to_time, 25.hours.ago.to_time, path)

      assert_equal 0, store.cleanup_stale_temp_files
      assert_equal content, File.binread(path)
    end
  end

  test "cleanup_stale_temp_files keeps a temp file exactly 24 hours old and removes one a second older" do
    travel_to Time.utc(2026, 12, 7, 12) do
      exact = make_temp_blob(at: 24.hours.ago)
      stale = make_temp_blob(at: 24.hours.ago - 1.second)

      assert_equal 1, store.cleanup_stale_temp_files
      assert File.exist?(exact)
      assert_not File.exist?(stale)
    end
  end

  test "cleanup_stale_temp_files returns 0 when there is no blobs directory" do
    travel_to Time.utc(2026, 12, 7, 12) do
      assert_equal 0, store.cleanup_stale_temp_files
    end
  end

  test "cleanup_stale_uploads re-checks activity right before deleting" do
    travel_to Time.utc(2026, 12, 7, 12) do
      uuid = make_session(started: 25.hours.ago)
      calls = 0
      # First read (scan) sees a stale session; the re-check sees a chunk that
      # landed in between.
      store.define_singleton_method(:upload_activity_at) do |_dir|
        calls += 1
        calls == 1 ? 25.hours.ago : Time.current
      end

      assert_equal [], store.cleanup_stale_uploads
      assert_equal 2, calls
      assert Dir.exist?(upload_path(uuid))
    end
  end

  test "cleanup_stale_uploads does not report a session whose directory could not be removed" do
    skip "root ignores directory permissions" if Process.uid.zero?

    travel_to Time.utc(2026, 12, 7, 12) do
      uuid = make_session(started: 25.hours.ago)
      uploads_root = File.join(storage_dir, "uploads")
      File.chmod(0o555, uploads_root)

      assert_equal [], store.cleanup_stale_uploads
      assert Dir.exist?(upload_path(uuid))
    ensure
      File.chmod(0o755, uploads_root) if uploads_root
    end
  end

  test "upload_exists? reports whether the session directory is present" do
    uuid = SecureRandom.uuid
    assert_not store.upload_exists?(uuid)

    store.create_upload(uuid)
    assert store.upload_exists?(uuid)
  end

  # Replaces File.<name> for the duration of the block; File's own singleton
  # methods must be put back, not removed.
  def override_file_method(name, replacement)
    original = File.method(name)
    File.define_singleton_method(name) { |*args, **kwargs| replacement.call(original, *args, **kwargs) }
    yield
  ensure
    File.define_singleton_method(name, original)
  end

  test "cleanup_stale_uploads skips a session whose data file vanishes mid-check and keeps going" do
    travel_to Time.utc(2026, 12, 7, 12) do
      vanishing = make_session(started: 25.hours.ago, data: 25.hours.ago)
      stale = make_session(started: 25.hours.ago)
      vanishing_data = upload_path(vanishing, "data")

      removed = override_file_method(:mtime, ->(original, path, **) {
        raise Errno::ENOENT, path if path == vanishing_data
        original.call(path)
      }) { store.cleanup_stale_uploads }

      assert_equal [ stale ], removed
      assert Dir.exist?(upload_path(vanishing))
    end
  end

  test "cleanup_stale_uploads skips a session whose startedat vanishes mid-check and keeps going" do
    travel_to Time.utc(2026, 12, 7, 12) do
      vanishing = make_session(started: 25.hours.ago)
      stale = make_session(started: 25.hours.ago)
      vanishing_startedat = upload_path(vanishing, "startedat")

      removed = override_file_method(:read, ->(original, path, *rest, **kwargs) {
        raise Errno::ENOENT, path if path == vanishing_startedat
        original.call(path, *rest, **kwargs)
      }) { store.cleanup_stale_uploads }

      assert_equal [ stale ], removed
    end
  end

  test "cleanup_stale_uploads never puts a partly deleted session back and retries its residue" do
    travel_to Time.utc(2026, 12, 7, 12) do
      uuid = make_session(started: 25.hours.ago, data: 25.hours.ago)
      uploads_root = File.join(storage_dir, "uploads")

      removed = fail_partial_session_delete { store.cleanup_stale_uploads }

      assert_equal [ uuid ], removed, "the session is gone from its live path"
      assert_not Dir.exist?(upload_path(uuid))
      residue = Dir.children(uploads_root)
      assert_equal 1, residue.size
      assert residue.first.start_with?(".deleting-#{uuid}-"), "the residue stays out of reach"

      assert_equal [], store.cleanup_stale_uploads, "residue is never reported as a session"
      assert_empty Dir.children(uploads_root), "a later run removes the residue"
    end
  end

  test "cleanup_stale_uploads keeps a session that saw activity between its last check and the move" do
    travel_to Time.utc(2026, 12, 7, 12) do
      uuid = make_session(started: 25.hours.ago, data: 25.hours.ago)
      chunk_landed = false

      removed = override_file_method(:rename, ->(original, from, to, **) {
        unless chunk_landed
          chunk_landed = true
          File.open(upload_path(uuid, "data"), "ab") { |f| f.write("late chunk") }
          File.utime(Time.current.to_time, Time.current.to_time, upload_path(uuid, "data"))
        end
        original.call(from, to)
      }) { store.cleanup_stale_uploads }

      assert_equal [], removed
      assert_equal "chunklate chunk", File.read(upload_path(uuid, "data"))
      assert_empty Dir.children(File.join(storage_dir, "uploads")) - [ uuid ]
    end
  end

  test "cleanup_stale_uploads keeps an unreadable session and still removes the expired ones" do
    skip "root ignores file permissions" if Process.uid.zero?

    travel_to Time.utc(2026, 12, 7, 12) do
      unreadable = make_session(started: 25.hours.ago)
      File.chmod(0o000, upload_path(unreadable, "startedat"))
      stale = make_session(started: 25.hours.ago)

      assert_equal [ stale ], store.cleanup_stale_uploads
      assert Dir.exist?(upload_path(unreadable))
    ensure
      File.chmod(0o644, upload_path(unreadable, "startedat")) if unreadable && File.exist?(upload_path(unreadable, "startedat"))
    end
  end
end
