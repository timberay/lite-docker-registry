class V2::BlobsController < V2::BaseController
  before_action :validate_digest_param!, only: [ :show, :destroy ]
  before_action :set_repository_for_delete_authz, only: [ :destroy ]

  def show
    find_repository!
    blob = Blob.find_by!(digest: params[:digest])
    blob_store = BlobStore.new

    raise Registry::BlobUnknown, "blob '#{params[:digest]}' not found" unless blob_store.exists?(params[:digest])

    # Re-reference for GC: a HEAD/GET on an existing blob signals an in-flight
    # push (docker checks the blob before PUTting the manifest). Bump updated_at
    # (at most once per Blob::ACCESS_REFRESH_INTERVAL) so CleanupOrphanedBlobsJob's
    # grace window keeps it alive. See G5.
    blob.touch_access!

    response.headers["Docker-Content-Digest"] = blob.digest
    response.headers["Content-Length"] = blob.size.to_s
    response.headers["Content-Type"] = blob.content_type || "application/octet-stream"

    if request.head?
      head :ok
    else
      send_file blob_store.path_for(blob.digest), type: "application/octet-stream", disposition: "inline"
    end
  rescue ActiveRecord::RecordNotFound
    raise Registry::BlobUnknown, "blob '#{params[:digest]}' not found"
  end

  def destroy
    blob = Blob.find_by!(digest: params[:digest])

    if blob.referenced?
      raise Registry::BlobReferenced,
            "blob '#{blob.digest}' is still referenced by a manifest (layer or config)"
    end

    # Same grace as CleanupOrphanedBlobsJob: a blob used within the last hour
    # may belong to an in-flight push that has not PUT its manifest yet.
    # Re-read so a HEAD/mount since the lookup above is not missed.
    unless blob.reload.grace_expired?
      raise Registry::BlobInGracePeriod,
            "blob '#{blob.digest}' was used within the last #{Blob::GRACE_PERIOD.inspect}; " \
            "it can be deleted once it has been unused for that long"
    end

    BlobStore.new.delete(blob.digest)
    blob.destroy!
    head :accepted
  rescue ActiveRecord::RecordNotFound
    raise Registry::BlobUnknown, "blob '#{params[:digest]}' not found"
  end

  private

  def validate_digest_param!
    validate_digest!(params[:digest])
  end

  def set_repository_for_delete_authz
    @repository = find_repository!
    authorize_for!(:delete)
  end
end
