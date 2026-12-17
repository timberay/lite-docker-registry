class ManifestProcessor
  # The one cap for both the manifest body and the config blob it references
  # (4 MiB). Layers are not capped.
  MAX_DOCUMENT_SIZE = 4_194_304

  # The one place that classifies a manifest reference. A reference with a
  # colon is a digest candidate and must be the canonical form the calculator
  # produces; anything else with a colon (other algorithms, uppercase hex,
  # "foo:bar") is refused instead of being treated as a tag. A colon-free
  # reference is a tag; nil (a service call without a reference) is neither.
  def self.digest_reference?(reference)
    return false unless reference.to_s.include?(":")
    raise Registry::DigestInvalid, "digest '#{reference}' is malformed" unless DigestCalculator::CANONICAL_FORMAT.match?(reference)

    true
  end

  def initialize(blob_store = BlobStore.new)
    @blob_store = blob_store
  end

  def call(repo_name, reference, content_type, payload, actor:, owner_identity: nil)
    payload = payload.dup.force_encoding(Encoding::UTF_8)
    raise Registry::ManifestInvalid, "manifest is not valid UTF-8" unless payload.valid_encoding?

    # Checked before anything is written: a digest reference must name the
    # exact bytes being stored.
    digest_reference = self.class.digest_reference?(reference)
    DigestCalculator.verify!(payload, reference) if digest_reference

    parsed = parse_manifest!(payload)
    validate_schema!(parsed)

    config_digest = parsed["config"]["digest"]
    raise Registry::ManifestInvalid, "config blob not found" unless @blob_store.exists?(config_digest)

    layer_digests = parsed["layers"].map { |l| l["digest"] }
    layer_digests.each do |d|
      raise Registry::ManifestInvalid, "layer blob not found: #{d}" unless @blob_store.exists?(d)
    end

    # Read before the fallback repository create below, so an oversized config
    # writes nothing. A blob's bytes never change, so reading it outside the
    # repository lock sees the same content.
    config_data = extract_config(config_digest)

    # First-pusher-owner: a repository created here is owned by the caller's
    # identity (the authenticated pusher), never an admin. The controller
    # normally creates the repo before reaching this point, so this branch is a
    # fallback for direct service callers; owner_identity must be present then.
    # Losing the first-write race returns the winner's repository unchanged.
    repository = Repository.find_or_create_by_name!(repo_name, owner_identity_id: owner_identity&.id)
    digest = DigestCalculator.compute(payload)

    tag_name = reference if reference.present? && !digest_reference

    # Decision 1-A + OV-1: enforce tag protection at the ENTRY of the service,
    # inside a row-lock on the repository, BEFORE any manifest.save! or blob
    # references_count increments. This prevents orphan manifest rows,
    # leaked blob refs, and concurrent-push races on the same tag.
    repository.with_lock do
      if tag_name
        existing_tag = repository.tags.find_by(name: tag_name)
        repository.enforce_tag_protection!(tag_name, new_digest: digest, existing_tag: existing_tag)
      end

      manifest = repository.manifests.find_or_initialize_by(digest: digest)

      manifest.assign_attributes(
        media_type: content_type,
        payload: payload,
        size: payload.bytesize,
        config_digest: config_digest,
        architecture: config_data[:architecture],
        os: config_data[:os],
        docker_config: config_data[:config_json]
      )
      # A digest-only push of a tagless manifest restarts its GC grace from
      # this store time (INT-05).
      manifest.untagged_at = Time.current if tag_name.nil? && manifest.persisted? && manifest.tags.none?
      manifest.save!

      create_layers!(manifest, parsed["layers"])

      assign_tag!(repository, tag_name, manifest, actor: actor) if tag_name

      repository.refresh_total_size!

      manifest
    end
  end

  private

  # Map a non-JSON manifest body to a spec-shaped MANIFEST_INVALID (400) instead
  # of letting JSON::ParserError bubble up as a 500. (extract_config has its own
  # rescue for the config blob's JSON, so this only guards the manifest body.)
  def parse_manifest!(payload)
    JSON.parse(payload)
  rescue JSON::ParserError
    raise Registry::ManifestInvalid, "manifest is not valid JSON"
  end

  def validate_schema!(parsed)
    unless parsed["schemaVersion"] == 2
      raise Registry::ManifestInvalid, "unsupported schema version"
    end

    unless parsed["config"].is_a?(Hash) && parsed["config"]["digest"].present?
      raise Registry::ManifestInvalid, "missing config"
    end

    unless parsed["layers"].is_a?(Array)
      raise Registry::ManifestInvalid, "missing layers"
    end

    unless parsed["layers"].all?(Hash)
      raise Registry::ManifestInvalid, "layers must be descriptor objects"
    end

    # Digests in the body become blob-store paths (exists?, extract_config, GC
    # delete), so they get the same format check as digests in the URL.
    digests = [ parsed["config"]["digest"], *parsed["layers"].map { |l| l["digest"] } ]
    unless digests.all? { |d| BlobStore.valid_digest?(d) }
      raise Registry::ManifestInvalid, "manifest references a malformed digest"
    end
  end

  # The opened file's real size is judged before any byte is read; the size
  # the manifest declares for the config is not trusted.
  def extract_config(config_digest)
    config_io = @blob_store.get(config_digest)
    if config_io.size > MAX_DOCUMENT_SIZE
      raise Registry::ManifestInvalid,
        "config blob #{config_digest} is #{config_io.size} bytes, over the #{MAX_DOCUMENT_SIZE}-byte limit"
    end
    config_json = config_io.read
    parsed = JSON.parse(config_json)

    {
      architecture: parsed["architecture"],
      os: parsed["os"],
      config_json: (parsed["config"] || {}).to_json
    }
  rescue JSON::ParserError
    { architecture: nil, os: nil, config_json: nil }
  ensure
    config_io&.close
  end

  def create_layers!(manifest, layers_data)
    # Release the references held by the manifest's current layers before
    # rebuilding them, so re-pushing the same manifest does not leak +1 per
    # layer. Runs inside the caller's repository.with_lock, so it is atomic.
    manifest.layers.includes(:blob).each { |layer| layer.blob.decrement!(:references_count) }
    manifest.layers.destroy_all

    layers_data.each_with_index do |layer_data, index|
      blob = Blob.find_or_create_by!(digest: layer_data["digest"]) do |b|
        b.size = layer_data["size"]
        b.content_type = layer_data["mediaType"]
      end
      blob.increment!(:references_count)

      Layer.create!(manifest: manifest, blob: blob, position: index)
    end
  end

  def assign_tag!(repository, tag_name, manifest, actor:)
    existing_tag = repository.tags.find_by(name: tag_name)

    if existing_tag
      old_digest = existing_tag.manifest.digest
      if old_digest == manifest.digest
        # Same digest again: no audit row and updated_at unchanged, but the
        # push time is recorded so retention judges the tag on its latest push
        # (INT-01).
        existing_tag.update_column(:pushed_at, Time.current)
      else
        existing_tag.update!(manifest: manifest, pushed_at: Time.current)
        TagEvent.create!(
          repository: repository,
          tag_name: tag_name,
          action: "update",
          previous_digest: old_digest,
          new_digest: manifest.digest,
          actor: actor,
          occurred_at: Time.current
        )
      end
    else
      Tag.create!(repository: repository, name: tag_name, manifest: manifest)
      TagEvent.create!(
        repository: repository,
        tag_name: tag_name,
        action: "create",
        new_digest: manifest.digest,
        actor: actor,
        occurred_at: Time.current
      )
    end
  end
end
