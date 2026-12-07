# Injection seam for the stale-upload cleanup (write-path.R3): makes the
# recursive delete of a moved-away session fail part way, after it has
# removed the data file. FileUtils.rm_r is FileUtils' own singleton method, so
# the original is put back rather than the override removed.
module UploadCleanupHelpers
  private

  def fail_partial_session_delete
    original_rm_r = FileUtils.method(:rm_r)
    failed = false
    FileUtils.define_singleton_method(:rm_r) do |path, **opts|
      if !failed && File.basename(path.to_s).start_with?(".deleting-")
        failed = true
        data = File.join(path, "data")
        File.delete(data) if File.exist?(data)
        raise Errno::EACCES, path.to_s
      end
      original_rm_r.call(path, **opts)
    end
    result = yield
    assert failed, "the cleanup never deleted a moved session: the seam was not reached"
    result
  ensure
    FileUtils.define_singleton_method(:rm_r, original_rm_r) if original_rm_r
  end
end
