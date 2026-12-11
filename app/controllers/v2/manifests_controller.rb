class V2::ManifestsController < V2::BaseController
  # Single-platform v2 schema 2 manifests, in either Docker or OCI flavor.
  # Both formats are byte-compatible JSON for our supported subset; we store
  # whichever the client uploaded and return it verbatim on GET, gated by the
  # client's Accept header (Docker Registry V2 spec §manifest-content-type).
  SUPPORTED_MEDIA_TYPES = [
    "application/vnd.docker.distribution.manifest.v2+json",
    "application/vnd.oci.image.manifest.v1+json"
  ].freeze

  before_action :set_repository_for_authz, only: [ :destroy ]

  # 413 for a body over the cap (OCI distribution spec, pushing manifests);
  # the MANIFEST_INVALID code keeps SIZE_INVALID for length mismatches.
  rescue_from Registry::ManifestTooLarge, with: ->(e) { render_error("MANIFEST_INVALID", e.message, 413) }

  # Runs before the framework logs the request parameters. With a
  # Transfer-Encoding header, that logging calls request.content_length,
  # which reads the whole body before #update can cap it. Dropping the
  # header here does what Puma does after de-chunking; the body stays in
  # rack.input and #read_manifest_body! reads it with its bounded read.
  def process_action(*)
    request.delete_header("HTTP_TRANSFER_ENCODING") if action_name == "update"
    super
  end

  def show
    repository = find_repository!
    manifest = find_manifest!(repository, params[:reference])

    unless accept_includes?(manifest.media_type)
      head :not_acceptable
      return
    end

    response.headers["Docker-Content-Digest"] = manifest.digest
    response.headers["Content-Type"] = manifest.media_type
    response.headers["Content-Length"] = manifest.size.to_s

    if request.head?
      head :ok
    else
      record_pull_event(manifest)
      render json: manifest.payload, content_type: manifest.media_type
    end
  end

  def update
    unless SUPPORTED_MEDIA_TYPES.include?(request.content_type)
      raise Registry::Unsupported,
        "Unsupported manifest media type: #{request.content_type}. " \
        "This registry supports single-platform V2 Schema 2 (Docker or OCI) manifests only. " \
        "Use: docker build --platform linux/amd64 --provenance=false --sbom=false -t <image> . " \
        "Attestations make even a single-platform image an image index. Plain docker build adds " \
        "them on Docker with the containerd image store, and docker buildx build --push adds them " \
        "with a builder such as the docker-container driver; pass --provenance=false --sbom=false to both. " \
        "If docker build rejects these flags as unknown (DOCKER_BUILDKIT=0, or Docker CLI before 23.0), " \
        "it adds no attestations; leave them out."
    end

    payload = read_manifest_body!

    # One transaction, so a first write the service refuses (an oversized
    # config among others) does not leave the repository it just created.
    manifest = Repository.transaction do
      ensure_writable_repository!

      ManifestProcessor.new.call(
        repo_name,
        params[:reference],
        request.content_type,
        payload,
        actor: current_user.email,
        owner_identity: current_user.primary_identity
      )
    end

    response.headers["Docker-Content-Digest"] = manifest.digest
    response.headers["Location"] = "/v2/#{repo_name}/manifests/#{manifest.digest}"
    head :created
  end

  # A digest reference deletes the manifest and every tag on it; a tag
  # reference deletes only that tag (OCI distribution spec, "Deleting tags"),
  # and a manifest left without tags is collected by GC after its grace.
  def destroy
    # Protection is judged on a freshly loaded repository under the row lock
    # a push takes, against the current tags, and in the same transaction as
    # the audit events, tag removal, blob ref decrements, the manifest delete
    # and the repository size: a policy change or a tag attached before the
    # check is honored, and a mid-sequence failure must not leak ref counts,
    # leave dangling tag/event rows or a stale size.
    @repository.with_fresh_lock do |repository|
      if ManifestProcessor.digest_reference?(params[:reference])
        delete_manifest!(repository, find_manifest!(repository, params[:reference]))
      else
        delete_tag!(repository, params[:reference])
      end
    end

    head :accepted
  rescue ActiveRecord::RecordNotFound
    # The repository was deleted after authorization, before the fresh
    # re-read (find_manifest! maps its own misses to MANIFEST_UNKNOWN).
    raise Registry::NameUnknown, "repository '#{repo_name}' not found"
  end

  private

  def delete_manifest!(repository, manifest)
    manifest.tags.each { |tag| repository.enforce_tag_protection!(tag.name) }

    manifest.tags.each do |tag|
      TagEvent.create!(
        repository: repository,
        tag_name: tag.name,
        action: "delete",
        previous_digest: manifest.digest,
        actor: current_user.email,
        actor_identity_id: current_user.primary_identity_id,
        occurred_at: Time.current
      )
    end

    manifest.tags.destroy_all

    manifest.layers.each do |layer|
      layer.blob.decrement!(:references_count)
    end

    manifest.destroy!
    repository.refresh_total_size!
  end

  def delete_tag!(repository, name)
    tag = repository.tags.find_by(name: name)
    raise Registry::ManifestUnknown, "manifest '#{name}' not found" if tag.nil?

    repository.enforce_tag_protection!(tag.name)

    TagEvent.create!(
      repository: repository,
      tag_name: tag.name,
      action: "delete",
      previous_digest: tag.manifest.digest,
      actor: current_user.email,
      actor_identity_id: current_user.primary_identity_id,
      occurred_at: Time.current
    )
    tag.destroy!
  end

  def set_repository_for_authz
    @repository = find_repository!
    authorize_for!(:delete)
  end

  # Reads at most MAX_DOCUMENT_SIZE + 1 bytes. Only the raw CONTENT_LENGTH
  # header is consulted: request.content_length reads the whole body when a
  # Transfer-Encoding header is present, and a length may be missing or
  # understated, so the bounded read is what actually enforces the cap.
  def read_manifest_body!
    limit = ManifestProcessor::MAX_DOCUMENT_SIZE
    declared = request.get_header("CONTENT_LENGTH")
    too_large = "manifest body exceeds the #{limit}-byte limit"
    raise Registry::ManifestTooLarge, too_large if declared.present? && declared.to_i > limit

    payload = request.body.read(limit + 1).to_s.b
    raise Registry::ManifestTooLarge, too_large if payload.bytesize > limit

    payload
  end

  # First-pusher-owner pattern, mirroring V2::BlobUploadsController#ensure_repository!.
  # A manifest PUT can be the first write to a repository when docker has already
  # pushed or mounted every referenced blob (so no blob-upload POST created the
  # repo first). If the repository does not exist, the authenticated pusher
  # becomes its owner; if it exists, write access is enforced. The first-write
  # race is handled exactly as the blob-upload path does: the losing racer gets
  # the winner's row from Repository.find_or_create_by_name! and re-runs the
  # same write authz (no bypass).
  def ensure_writable_repository!
    identity_id = current_user.primary_identity_id
    @repository = Repository.find_or_create_by_name!(repo_name, owner_identity_id: identity_id)
    authorize_for!(:write) unless @repository.owner_identity_id == identity_id
  end

  # True when the client's Accept header is empty/wildcard or explicitly lists
  # the stored manifest media type. Quality (q=) parameters and parameters on
  # the wildcard (e.g. "*/*; q=0.5") are tolerated. We do NOT transcode between
  # Docker and OCI manifest formats, so a client that asks ONLY for the format
  # we did not store gets a 406.
  def accept_includes?(media_type)
    accept = request.headers["Accept"].to_s
    return true if accept.blank?

    accept.split(",").any? do |entry|
      token = entry.split(";").first.to_s.strip
      token == media_type || token == "*/*" || token == "application/*"
    end
  end

  def find_manifest!(repository, reference)
    if ManifestProcessor.digest_reference?(reference)
      repository.manifests.find_by!(digest: reference)
    else
      tag = repository.tags.find_by!(name: reference)
      tag.manifest
    end
  rescue ActiveRecord::RecordNotFound
    raise Registry::ManifestUnknown, "manifest '#{reference}' not found"
  end

  # Every successful GET bumps the aggregate counters in one statement; only
  # an authenticated pull adds a per-request detail row.
  def record_pull_event(manifest)
    now = Time.current
    Manifest.where(id: manifest.id).update_all(
      [ "pull_count = COALESCE(pull_count, 0) + 1, last_pulled_at = ?", now ]
    )
    return if current_user.nil?

    tag_name = ManifestProcessor.digest_reference?(params[:reference]) ? nil : params[:reference]
    PullEvent.create!(
      manifest: manifest,
      repository: manifest.repository,
      tag_name: tag_name,
      user_agent: request.user_agent,
      remote_ip: request.remote_ip,
      occurred_at: now
    )
  end
end
