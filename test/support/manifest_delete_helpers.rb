# Fixtures and an injection seam for the manifest delete paths
# (delete-auth.DA2): registry DELETE and the orphan-manifest sweep.
module ManifestDeleteHelpers
  MANIFEST_MEDIA_TYPE = "application/vnd.docker.distribution.manifest.v2+json".freeze

  private

  # Stores a layer blob of +size+ random bytes and returns its descriptor.
  def store_layer(store, size)
    content = SecureRandom.random_bytes(size)
    digest = DigestCalculator.compute(content)
    store.put(digest, StringIO.new(content))
    { mediaType: "application/vnd.docker.image.rootfs.diff.tar.gzip", size: size, digest: digest }
  end

  # Pushes a manifest with +layers+ (repeats allowed) through the push
  # service, tagged +tag+, or untagged when +tag+ is nil.
  def push_manifest(store, repo_name, layers, tag: nil)
    config = { architecture: "amd64", os: "linux", layers: layers.size }.to_json
    config_digest = DigestCalculator.compute(config)
    store.put(config_digest, StringIO.new(config))
    payload = {
      schemaVersion: 2,
      mediaType: MANIFEST_MEDIA_TYPE,
      config: { mediaType: "application/vnd.docker.container.image.v1+json", size: config.bytesize, digest: config_digest },
      layers: layers
    }.to_json
    ManifestProcessor.new(store).call(repo_name, tag, MANIFEST_MEDIA_TYPE, payload,
                                      actor: "tonny@timberay.com", owner_identity: identities(:tonny_google))
  end

  def references_count(layer)
    Blob.find_by!(digest: layer[:digest]).references_count
  end

  # Everything a manifest delete changes, for before/after comparison.
  def delete_state(repository)
    {
      manifests: repository.manifests.order(:id).pluck(:id),
      layers: Layer.joins(:manifest).where(manifests: { repository_id: repository.id }).order(:id).pluck(:id),
      tags: repository.tags.order(:id).pluck(:name, :manifest_id),
      tag_events: TagEvent.where(repository: repository).order(:id).pluck(:id),
      references_counts: Blob.order(:id).pluck(:digest, :references_count),
      total_size: repository.reload.total_size
    }
  end

  # Makes the first repository size refresh raise right after it has written,
  # so every write of the delete sequence, the size included, must roll back.
  def fail_after_size_refresh
    original = Repository.instance_method(:refresh_total_size!)
    failed = false
    Repository.define_method(:refresh_total_size!) do
      original.bind_call(self)
      unless failed
        failed = true
        raise "injected failure after the size write"
      end
    end
    yield
    assert failed, "the delete never refreshed the repository size: the seam was not reached"
  ensure
    Repository.define_method(:refresh_total_size!, original) if original
  end
end
