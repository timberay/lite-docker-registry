require "test_helper"

class BlobStoreTest < ActiveSupport::TestCase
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

    # Backdate the startedat file
    startedat_path = File.join(storage_dir, "uploads", uuid, "startedat")
    File.write(startedat_path, 2.hours.ago.iso8601)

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
end
