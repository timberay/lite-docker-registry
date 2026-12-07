class BlobStore
  CHUNK_SIZE = 64 * 1024 # 64KB

  # `<algorithm>:<hex>` with the algorithm-specific hex length. Digests become
  # filesystem paths, so anything else (e.g. `sha256:../../x`) is refused.
  DIGEST_FORMAT = /\A(?:sha256:\h{64}|sha512:\h{128})\z/

  def self.valid_digest?(digest)
    digest.is_a?(String) && DIGEST_FORMAT.match?(digest)
  end

  def initialize(root_path = Rails.configuration.storage_path)
    @root_path = root_path.to_s
  end

  # --- Blob management ---

  def get(digest)
    path = path_for(digest)
    File.open(path, "rb")
  end

  # Streams io into a private temp file while hashing it, and publishes the
  # temp file only if the hash matches. The bytes stored are exactly the bytes
  # verified, even if the source keeps growing (concurrent PATCH). Publishing
  # never replaces an existing blob: File.link fails with EEXIST instead.
  def put(digest, io)
    target = path_for(digest)
    FileUtils.mkdir_p(File.dirname(target))
    tmp = "#{target}.#{SecureRandom.hex(8)}.tmp"
    sha = Digest::SHA256.new

    File.open(tmp, "wb") do |f|
      io.rewind if io.respond_to?(:rewind)
      while (chunk = io.read(CHUNK_SIZE))
        sha.update(chunk)
        f.write(chunk)
      end
    end

    actual = "sha256:#{sha.hexdigest}"
    raise Registry::DigestMismatch, "digest mismatch: expected #{digest}, got #{actual}" unless actual == digest

    begin
      File.link(tmp, target)
    rescue Errno::EEXIST
      # Already stored; its content has the same digest.
    end
  ensure
    FileUtils.rm_f(tmp) if tmp
  end

  def exists?(digest)
    File.exist?(path_for(digest))
  end

  def delete(digest)
    FileUtils.rm_f(path_for(digest))
  end

  def path_for(digest)
    raise Registry::DigestInvalid, "digest '#{digest}' is malformed" unless self.class.valid_digest?(digest)

    algorithm, hex = digest.split(":")
    shard = hex[0..1]
    File.join(@root_path, "blobs", algorithm, shard, hex)
  end

  def size(digest)
    File.size(path_for(digest))
  end

  # --- Upload session management ---

  def create_upload(uuid)
    dir = upload_dir(uuid)
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, "startedat"), Time.current.iso8601)
  end

  def append_upload(uuid, io)
    data_path = File.join(upload_dir(uuid), "data")
    File.open(data_path, "ab") do |f|
      io.rewind if io.respond_to?(:rewind)
      while (chunk = io.read(CHUNK_SIZE))
        f.write(chunk)
      end
    end
  end

  def upload_size(uuid)
    dir = upload_dir(uuid)
    raise Errno::ENOENT, "upload #{uuid} not found" unless Dir.exist?(dir)

    data_path = File.join(dir, "data")
    File.exist?(data_path) ? File.size(data_path) : 0
  end

  def finalize_upload(uuid, digest)
    data_path = File.join(upload_dir(uuid), "data")
    FileUtils.touch(data_path) # PUT with no PATCH and an empty body is a 0-byte blob
    File.open(data_path, "rb") { |f| put(digest, f) }
    cancel_upload(uuid)
  end

  def cancel_upload(uuid)
    FileUtils.rm_rf(upload_dir(uuid))
  end

  def cleanup_stale_uploads(max_age: 1.hour)
    uploads_root = File.join(@root_path, "uploads")
    return unless Dir.exist?(uploads_root)

    Dir.each_child(uploads_root) do |uuid|
      dir = File.join(uploads_root, uuid)
      startedat_path = File.join(dir, "startedat")
      next unless File.exist?(startedat_path)

      started_at = begin
        Time.parse(File.read(startedat_path))
      rescue ArgumentError, TypeError
        # Corrupt startedat — leave the dir alone rather than crashing the
        # daily cron job. Operators can clean it up manually.
        next
      end
      FileUtils.rm_rf(dir) if started_at < max_age.ago
    end
  end

  private

  def upload_dir(uuid)
    File.join(@root_path, "uploads", uuid)
  end
end
