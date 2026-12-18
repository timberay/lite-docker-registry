class BlobStore
  CHUNK_SIZE = 64 * 1024 # 64KB

  # Idle time after which an upload session is reclaimed. Distinct from the
  # 1-hour grace for published blobs (Blob::GRACE_PERIOD).
  UPLOAD_TTL = 24.hours

  # Prefix of a session directory the cleanup has moved out of its live path.
  DISCARDED_UPLOAD_PREFIX = ".deleting-"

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

  def upload_exists?(uuid)
    Dir.exist?(upload_dir(uuid))
  end

  # Removes upload session directories idle for longer than max_age and returns
  # the uuids whose directories are now gone. Activity is the data file's mtime
  # (last chunk) or, before any chunk, the time recorded in startedat. A
  # directory whose activity cannot be determined is left for the operator.
  # Each candidate is re-checked right before deletion so a chunk that lands
  # during the scan keeps the session alive. Residue of an earlier failed
  # delete is unreachable, so it is removed again without an activity check
  # and never reported.
  def cleanup_stale_uploads(max_age: UPLOAD_TTL)
    uploads_root = File.join(@root_path, "uploads")
    return [] unless Dir.exist?(uploads_root)

    residue, uuids = Dir.children(uploads_root).partition { |name| name.start_with?(DISCARDED_UPLOAD_PREFIX) }
    residue.each { |name| remove_discarded(File.join(uploads_root, name)) }

    candidates = uuids.select { |uuid| stale_dir?(upload_dir(uuid), max_age) }
    candidates.select do |uuid|
      stale_dir?(upload_dir(uuid), max_age) && discard_upload_dir(uuid, max_age)
    end
  end

  # Removes blob temporary files older than max_age and returns the count deleted.
  def cleanup_stale_temp_files(max_age: UPLOAD_TTL)
    cutoff = max_age.ago
    Dir.glob("blobs/*/*/*.tmp", base: @root_path).count do |relative_path|
      path = File.join(@root_path, relative_path)
      stat = File.lstat(path)
      next false unless stat.file? && stat.mtime < cutoff

      File.delete(path)
      true
    rescue Errno::ENOENT
      false
    rescue SystemCallError => e
      Rails.logger.warn("BlobStore: could not remove stale temp file #{path}: #{e.message}")
      false
    end
  end

  private

  def upload_dir(uuid)
    File.join(@root_path, "uploads", uuid)
  end

  # Moves the session out of its path in one rename before deleting it, so a
  # concurrent PATCH/PUT sees the whole session vanish (ENOENT) instead of a
  # half-deleted directory it could refill. A chunk or finalize that reached
  # the session before the move refreshed its activity, so the moved copy is
  # checked again and, still untouched, put back if it is no longer stale.
  # Once deletion has started the session is never put back: a failed delete
  # leaves its residue out of reach for a later run. Returns whether the
  # session is gone from its live path.
  def discard_upload_dir(uuid, max_age)
    doomed = File.join(@root_path, "uploads", "#{DISCARDED_UPLOAD_PREFIX}#{uuid}-#{SecureRandom.hex(4)}")
    begin
      File.rename(upload_dir(uuid), doomed)
    rescue SystemCallError
      return false
    end
    return restore_upload_dir(doomed, uuid) unless stale_dir?(doomed, max_age)

    remove_discarded(doomed)
    true
  end

  def remove_discarded(path)
    FileUtils.rm_r(path)
  rescue SystemCallError => e
    Rails.logger.warn("BlobStore: could not remove discarded upload #{path}, a later cleanup retries: #{e.message}")
  end

  def restore_upload_dir(doomed, uuid)
    File.rename(doomed, upload_dir(uuid))
    false
  rescue SystemCallError => e
    Rails.logger.warn("BlobStore: could not restore upload #{uuid} from #{doomed}: #{e.message}")
    false
  end

  def stale_dir?(dir, max_age)
    activity_at = upload_activity_at(dir)
    !activity_at.nil? && activity_at < max_age.ago
  end

  def upload_activity_at(dir)
    data_path = File.join(dir, "data")
    return File.mtime(data_path) if File.exist?(data_path)

    startedat_path = File.join(dir, "startedat")
    return unless File.exist?(startedat_path)

    Time.iso8601(File.read(startedat_path).strip)
  rescue ArgumentError, SystemCallError
    # Corrupt or unreadable startedat, or the session vanished mid-check
    # (finished upload or another cleanup run): nothing to judge, so keep this
    # one and let the cleanup carry on with the others.
    nil
  end
end
