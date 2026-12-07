require "test_helper"

class ManifestProcessorTest < ActiveSupport::TestCase
  include RepositoryRaceHelpers

  def store_dir
    @store_dir ||= Dir.mktmpdir
  end

  def blob_store
    @blob_store ||= BlobStore.new(store_dir)
  end

  def processor
    @processor ||= ManifestProcessor.new(blob_store)
  end

  def config_content
    @config_content ||= File.read(Rails.root.join("test/fixtures/configs/image_config.json"))
  end

  def config_digest
    @config_digest ||= DigestCalculator.compute(config_content)
  end

  def layer1_content
    @layer1_content ||= SecureRandom.random_bytes(1024)
  end

  def layer1_digest
    @layer1_digest ||= DigestCalculator.compute(layer1_content)
  end

  def layer2_content
    @layer2_content ||= SecureRandom.random_bytes(2048)
  end

  def layer2_digest
    @layer2_digest ||= DigestCalculator.compute(layer2_content)
  end

  def manifest_json
    @manifest_json ||= {
      schemaVersion: 2,
      mediaType: "application/vnd.docker.distribution.manifest.v2+json",
      config: { mediaType: "application/vnd.docker.container.image.v1+json", size: config_content.bytesize, digest: config_digest },
      layers: [
        { mediaType: "application/vnd.docker.image.rootfs.diff.tar.gzip", size: layer1_content.bytesize, digest: layer1_digest },
        { mediaType: "application/vnd.docker.image.rootfs.diff.tar.gzip", size: layer2_content.bytesize, digest: layer2_digest }
      ]
    }.to_json
  end

  setup do
    blob_store.put(config_digest, StringIO.new(config_content))
    blob_store.put(layer1_digest, StringIO.new(layer1_content))
    blob_store.put(layer2_digest, StringIO.new(layer2_content))
  end

  teardown do
    FileUtils.rm_rf(store_dir)
  end

  test "call creates repository, manifest, tag, layers, and blobs" do
    result = processor.call("test-repo", "v1.0.0", "application/vnd.docker.distribution.manifest.v2+json", manifest_json, actor: "anonymous", owner_identity: identities(:tonny_google))

    assert_kind_of Manifest, result
    assert Repository.find_by(name: "test-repo").present?
    assert Tag.find_by(name: "v1.0.0").present?
    assert_equal 2, result.layers.count
    assert_equal "amd64", result.architecture
    assert_equal "linux", result.os
    assert_includes result.docker_config, "Cmd"
  end

  test "call creates a tag_event on new tag" do
    processor.call("test-repo", "v1.0.0", "application/vnd.docker.distribution.manifest.v2+json", manifest_json, actor: "anonymous", owner_identity: identities(:tonny_google))

    event = TagEvent.last
    assert_equal "create", event.action
    assert_equal "v1.0.0", event.tag_name
    assert_nil event.previous_digest
  end

  test "call creates an update tag_event when tag is reassigned" do
    result1 = processor.call("test-repo", "latest", "application/vnd.docker.distribution.manifest.v2+json", manifest_json, actor: "anonymous", owner_identity: identities(:tonny_google))
    old_digest = result1.digest

    # Push a different manifest to same tag
    new_layer = SecureRandom.random_bytes(512)
    new_layer_digest = DigestCalculator.compute(new_layer)
    blob_store.put(new_layer_digest, StringIO.new(new_layer))

    new_manifest_json = {
      schemaVersion: 2,
      mediaType: "application/vnd.docker.distribution.manifest.v2+json",
      config: { mediaType: "application/vnd.docker.container.image.v1+json", size: config_content.bytesize, digest: config_digest },
      layers: [
        { mediaType: "application/vnd.docker.image.rootfs.diff.tar.gzip", size: new_layer.bytesize, digest: new_layer_digest }
      ]
    }.to_json

    processor.call("test-repo", "latest", "application/vnd.docker.distribution.manifest.v2+json", new_manifest_json, actor: "anonymous", owner_identity: identities(:tonny_google))

    event = TagEvent.where(action: "update").last
    assert_equal old_digest, event.previous_digest
  end

  test "call raises ManifestInvalid for missing referenced blob" do
    bad_json = {
      schemaVersion: 2,
      mediaType: "application/vnd.docker.distribution.manifest.v2+json",
      config: { mediaType: "application/vnd.docker.container.image.v1+json", size: 100, digest: "sha256:#{"0" * 64}" },
      layers: []
    }.to_json

    err = assert_raises(Registry::ManifestInvalid) do
      processor.call("test-repo", "v1", "application/vnd.docker.distribution.manifest.v2+json", bad_json, actor: "anonymous")
    end
    assert_match(/config blob not found/, err.message)
  end

  # SEC-01: digests inside the manifest body become filesystem paths (exists?,
  # extract_config, GC delete), so they must be validated like URL digests.
  test "call rejects a path-traversal layer digest without creating a blob row" do
    name = "production-#{SecureRandom.hex(4)}.sqlite3"
    outside = File.join(File.dirname(store_dir), name)
    File.write(outside, "precious")
    evil = "sha256:../../#{name}"
    payload = JSON.parse(manifest_json).tap { |m| m["layers"][0]["digest"] = evil }.to_json

    assert_raises(Registry::ManifestInvalid) do
      processor.call("test-repo", "v1", "application/vnd.docker.distribution.manifest.v2+json", payload, actor: "anonymous", owner_identity: identities(:tonny_google))
    end
    assert_nil Blob.find_by(digest: evil)
  ensure
    FileUtils.rm_f(outside) if outside
  end

  test "call rejects a path-traversal config digest pointing at an existing outside file" do
    name = "secret-#{SecureRandom.hex(4)}.json"
    outside = File.join(File.dirname(store_dir), name)
    File.write(outside, { architecture: "LEAKED" }.to_json)
    payload = JSON.parse(manifest_json).tap { |m| m["config"]["digest"] = "sha256:../../#{name}" }.to_json

    assert_raises(Registry::ManifestInvalid) do
      processor.call("test-repo", "v1", "application/vnd.docker.distribution.manifest.v2+json", payload, actor: "anonymous", owner_identity: identities(:tonny_google))
    end
    assert_equal 0, Manifest.count
  ensure
    FileUtils.rm_f(outside) if outside
  end

  test "call rejects layers that are not descriptor objects" do
    payload = JSON.parse(manifest_json).tap { |m| m["layers"] = [ 5 ] }.to_json

    assert_raises(Registry::ManifestInvalid) do
      processor.call("test-repo", "v1", "application/vnd.docker.distribution.manifest.v2+json", payload, actor: "anonymous", owner_identity: identities(:tonny_google))
    end
  end

  test "call handles digest reference instead of tag name" do
    result = processor.call("test-repo", nil, "application/vnd.docker.distribution.manifest.v2+json", manifest_json, actor: "anonymous", owner_identity: identities(:tonny_google))
    assert_kind_of Manifest, result
    assert_equal 0, Tag.count
  end

  test "call increments blob references_count" do
    processor.call("test-repo", "v1", "application/vnd.docker.distribution.manifest.v2+json", manifest_json, actor: "anonymous", owner_identity: identities(:tonny_google))

    layer1_blob = Blob.find_by(digest: layer1_digest)
    assert_equal 1, layer1_blob.references_count
  end

  # Tag protection tests

  test "call with tag protection same digest re-push succeeds" do
    repo = Repository.create!(name: "test-repo", owner_identity: identities(:tonny_google))
    processor.call("test-repo", "v1.0.0", "application/vnd.docker.distribution.manifest.v2+json", manifest_json, actor: "anonymous", owner_identity: identities(:tonny_google))
    repo.update!(tag_protection_policy: "semver")
    repo.reload

    assert_nothing_raised do
      processor.call("test-repo", "v1.0.0", "application/vnd.docker.distribution.manifest.v2+json", manifest_json, actor: "anonymous", owner_identity: identities(:tonny_google))
    end
  end

  test "call with tag protection different digest push on protected tag raises Registry::TagProtected" do
    repo = Repository.create!(name: "test-repo", owner_identity: identities(:tonny_google))
    processor.call("test-repo", "v1.0.0", "application/vnd.docker.distribution.manifest.v2+json", manifest_json, actor: "anonymous", owner_identity: identities(:tonny_google))
    repo.update!(tag_protection_policy: "semver")
    repo.reload

    different_manifest_json = build_different_manifest_json

    assert_raises(Registry::TagProtected) do
      processor.call("test-repo", "v1.0.0", "application/vnd.docker.distribution.manifest.v2+json", different_manifest_json, actor: "anonymous", owner_identity: identities(:tonny_google))
    end
  end

  test "call with tag protection different digest push does NOT create a new manifest row" do
    repo = Repository.create!(name: "test-repo", owner_identity: identities(:tonny_google))
    processor.call("test-repo", "v1.0.0", "application/vnd.docker.distribution.manifest.v2+json", manifest_json, actor: "anonymous", owner_identity: identities(:tonny_google))
    repo.update!(tag_protection_policy: "semver")
    repo.reload

    different_manifest_json = build_different_manifest_json

    assert_no_difference -> { Manifest.count } do
      begin
        processor.call("test-repo", "v1.0.0", "application/vnd.docker.distribution.manifest.v2+json", different_manifest_json, actor: "anonymous", owner_identity: identities(:tonny_google))
      rescue Registry::TagProtected
      end
    end
  end

  test "call with tag protection different digest push does NOT increment layer blob references_count" do
    repo = Repository.create!(name: "test-repo", owner_identity: identities(:tonny_google))
    processor.call("test-repo", "v1.0.0", "application/vnd.docker.distribution.manifest.v2+json", manifest_json, actor: "anonymous", owner_identity: identities(:tonny_google))
    repo.update!(tag_protection_policy: "semver")
    repo.reload

    layer_blob = Blob.find_by(digest: layer1_digest)
    before_refs = layer_blob.references_count

    different_manifest_json = build_different_manifest_json

    begin
      processor.call("test-repo", "v1.0.0", "application/vnd.docker.distribution.manifest.v2+json", different_manifest_json, actor: "anonymous", owner_identity: identities(:tonny_google))
    rescue Registry::TagProtected
    end
    assert_equal before_refs, layer_blob.reload.references_count
  end

  test "call with tag protection unprotected tag (latest with semver policy) permits push" do
    repo = Repository.create!(name: "test-repo", owner_identity: identities(:tonny_google))
    processor.call("test-repo", "v1.0.0", "application/vnd.docker.distribution.manifest.v2+json", manifest_json, actor: "anonymous", owner_identity: identities(:tonny_google))
    repo.update!(tag_protection_policy: "semver")
    repo.reload

    assert_nothing_raised do
      processor.call("test-repo", "latest", "application/vnd.docker.distribution.manifest.v2+json", manifest_json, actor: "anonymous", owner_identity: identities(:tonny_google))
    end
  end

  test "call with tag protection digest reference bypasses protection check" do
    repo = Repository.create!(name: "test-repo", owner_identity: identities(:tonny_google))
    processor.call("test-repo", "v1.0.0", "application/vnd.docker.distribution.manifest.v2+json", manifest_json, actor: "anonymous", owner_identity: identities(:tonny_google))
    repo.update!(tag_protection_policy: "semver")
    repo.reload

    r = Repository.find_by!(name: "test-repo")
    r.update!(tag_protection_policy: "all_except_latest")

    assert_nothing_raised do
      processor.call("test-repo", DigestCalculator.compute(manifest_json), "application/vnd.docker.distribution.manifest.v2+json", manifest_json, actor: "anonymous", owner_identity: identities(:tonny_google))
    end
  end

  test "call without actor: raises ArgumentError" do
    err = assert_raises(ArgumentError) do
      ManifestProcessor.new.call(
        "repo-no-actor",
        "v1",
        "application/vnd.docker.distribution.manifest.v2+json",
        "{}"
      )
    end
    assert_match(/missing keyword: :actor/, err.message)
  end

  test "call with actor: 'anonymous' writes TagEvent.actor = 'anonymous'" do
    assert_difference -> { TagEvent.where(actor: "anonymous").count }, +1 do
      processor.call(
        "repo-actor-kwarg",
        "v1",
        "application/vnd.docker.distribution.manifest.v2+json",
        manifest_json,
        actor: "anonymous",
        owner_identity: identities(:tonny_google)
      )
    end
  end

  # ---------------------------------------------------------------------------
  # UC-MODEL-009 .e7 — malformed config JSON in the config blob.
  # ManifestProcessor#extract_config rescues JSON::ParserError and returns
  # {architecture: nil, os: nil, config_json: nil}; the call still succeeds
  # and the resulting Manifest row records the nil fallbacks.
  # ---------------------------------------------------------------------------
  test "call with malformed config JSON falls back to nil arch/os/docker_config and still succeeds" do
    bad_config = "this-is-not-json"
    bad_config_digest = DigestCalculator.compute(bad_config)
    blob_store.put(bad_config_digest, StringIO.new(bad_config))

    bad_layer = SecureRandom.random_bytes(256)
    bad_layer_digest = DigestCalculator.compute(bad_layer)
    blob_store.put(bad_layer_digest, StringIO.new(bad_layer))

    payload = {
      schemaVersion: 2,
      mediaType: "application/vnd.docker.distribution.manifest.v2+json",
      config: { mediaType: "application/vnd.docker.container.image.v1+json", size: bad_config.bytesize, digest: bad_config_digest },
      layers: [
        { mediaType: "application/vnd.docker.image.rootfs.diff.tar.gzip", size: bad_layer.bytesize, digest: bad_layer_digest }
      ]
    }.to_json

    result = processor.call("repo-bad-config", "v1.0.0", "application/vnd.docker.distribution.manifest.v2+json", payload, actor: "anonymous", owner_identity: identities(:tonny_google))

    assert_kind_of Manifest, result
    assert_nil result.architecture
    assert_nil result.os
    assert_nil result.docker_config
  end

  # ---------------------------------------------------------------------------
  # UC-MODEL-009 .e10 — superseded by G4: the processor no longer looks up an
  # admin User to own a new repository (that raised RecordNotFound 500 on a
  # fresh deploy and assigned ownership to the wrong identity). Ownership now
  # comes from the caller-supplied owner_identity; see the "assigns a new
  # repository's owner to the provided owner_identity" test above.
  # ---------------------------------------------------------------------------

  # ---------------------------------------------------------------------------
  # UC-MODEL-009 .e12 — payload bytesize stored as Manifest#size.
  # ---------------------------------------------------------------------------
  test "call stores payload bytesize as manifest.size" do
    result = processor.call("repo-size-check", "v1.0.0", "application/vnd.docker.distribution.manifest.v2+json", manifest_json, actor: "anonymous", owner_identity: identities(:tonny_google))

    assert_equal manifest_json.bytesize, result.size
  end

  # ---------------------------------------------------------------------------
  # UC-MODEL-009 .e13 — tag retry idempotency.
  # CI re-pushes the SAME (manifest, tag) pair after a network glitch. The
  # second call must NOT create a duplicate Manifest row and must NOT emit a
  # spurious TagEvent (no digest change ⇒ no "update" event). Since the
  # repository starts without a protection policy and the push is idempotent
  # at the tag level (existing_tag.manifest.digest == new_digest), the second
  # call's assign_tag! short-circuits without creating a TagEvent.
  # ---------------------------------------------------------------------------
  test "call is idempotent on retry and does not emit a spurious TagEvent" do
    processor.call("repo-retry-idemp", "v1.0.0", "application/vnd.docker.distribution.manifest.v2+json", manifest_json, actor: "anonymous", owner_identity: identities(:tonny_google))

    manifest_count_before = Manifest.count
    tag_event_count_before = TagEvent.count

    processor.call("repo-retry-idemp", "v1.0.0", "application/vnd.docker.distribution.manifest.v2+json", manifest_json, actor: "anonymous", owner_identity: identities(:tonny_google))

    assert_equal manifest_count_before, Manifest.count,
      "second push of identical (tag, digest) should not create a new Manifest row"
    assert_equal tag_event_count_before, TagEvent.count,
      "second push of identical (tag, digest) should not emit a spurious TagEvent"
  end

  # Re-pushing the same manifest must not inflate layer blob reference counts.
  # create_layers! destroy_all'd the old Layer rows without decrementing their
  # blobs first, so each re-push leaked +1 per layer → blobs never reach 0 → GC
  # never reclaims them.
  test "call does not double-count blob references on manifest re-push" do
    processor.call("repo-recount", "v1.0.0", "application/vnd.docker.distribution.manifest.v2+json", manifest_json, actor: "anonymous", owner_identity: identities(:tonny_google))

    assert_equal 1, Blob.find_by!(digest: layer1_digest).references_count
    assert_equal 1, Blob.find_by!(digest: layer2_digest).references_count

    processor.call("repo-recount", "v1.0.0", "application/vnd.docker.distribution.manifest.v2+json", manifest_json, actor: "anonymous", owner_identity: identities(:tonny_google))

    assert_equal 1, Blob.find_by!(digest: layer1_digest).references_count,
      "re-pushing the identical manifest must not inflate references_count"
    assert_equal 1, Blob.find_by!(digest: layer2_digest).references_count,
      "re-pushing the identical manifest must not inflate references_count"
  end

  # A manifest may list the same layer blob at more than one position. Each
  # position is its own Layer row, holds its own reference, and counts toward
  # the repository's logical size.
  test "call stores a manifest that lists the same layer blob twice" do
    layer = { mediaType: "application/vnd.docker.image.rootfs.diff.tar.gzip", size: layer1_content.bytesize, digest: layer1_digest }
    payload = {
      schemaVersion: 2,
      mediaType: "application/vnd.docker.distribution.manifest.v2+json",
      config: { mediaType: "application/vnd.docker.container.image.v1+json", size: config_content.bytesize, digest: config_digest },
      layers: [ layer, layer ]
    }.to_json

    2.times do
      manifest = processor.call("repo-dup-layer", "v1", "application/vnd.docker.distribution.manifest.v2+json", payload, actor: "anonymous", owner_identity: identities(:tonny_google))

      blob = Blob.find_by!(digest: layer1_digest)
      assert_equal [ [ 0, blob.id ], [ 1, blob.id ] ], manifest.layers.order(:position).pluck(:position, :blob_id)
      assert_equal 2, blob.references_count
      assert_equal 2 * layer1_content.bytesize, Repository.find_by!(name: "repo-dup-layer").total_size
    end
  end

  test "layers keep one row per position within a manifest" do
    manifest = processor.call("repo-layer-position", "v1", "application/vnd.docker.distribution.manifest.v2+json", manifest_json, actor: "anonymous", owner_identity: identities(:tonny_google))
    blob = Blob.find_by!(digest: layer1_digest)

    assert_raises(ActiveRecord::RecordNotUnique) do
      Layer.insert_all!([ { manifest_id: manifest.id, blob_id: blob.id, position: 0 } ])
    end
  end

  # G4 — first push assigns ownership to the authenticated pusher, not an admin.
  # The processor no longer looks up an admin User; the new repository's owner
  # is the identity passed by the caller. This succeeds even when no admin User
  # exists (admin_email points at a non-existent user).
  test "call assigns a new repository's owner to the provided owner_identity (no admin lookup)" do
    pusher = identities(:tonny_google)
    Rails.configuration.x.registry.admin_email = "no-such-admin-#{SecureRandom.hex(4)}@example.invalid"

    result = processor.call(
      "owner-from-pusher-repo",
      "v1.0.0",
      "application/vnd.docker.distribution.manifest.v2+json",
      manifest_json,
      actor: "tonny@timberay.com",
      owner_identity: pusher
    )

    assert_kind_of Manifest, result
    assert_equal pusher, Repository.find_by!(name: "owner-from-pusher-repo").owner_identity
  end

  # write-path.R2b — the service's repository-creation fallback uses the same
  # first-write race judgement as the controllers. A direct caller keeps the
  # call contract (returns the Manifest) and never takes over the winner's
  # ownership.
  test "call keeps an existing repository's owner when the caller passes a different owner_identity" do
    Repository.create!(name: "race-svc", owner_identity: identities(:carol_google))

    result = call_as_tonny("race-svc")

    assert_kind_of Manifest, result
    assert_equal identities(:carol_google), Repository.find_by!(name: "race-svc").owner_identity
  end

  test "call returns the manifest on the winner's repository after losing the race on model uniqueness" do
    winner = Repository.create!(name: "race-svc", owner_identity: identities(:carol_google))

    result = miss_first_find_by { call_as_tonny("race-svc") }

    assert_kind_of Manifest, result
    assert_equal winner.id, result.repository_id
    assert_equal identities(:carol_google).id, winner.reload.owner_identity_id
    assert_equal 1, Repository.where(name: "race-svc").count
  end

  test "call returns the manifest on the winner's repository after losing the race on the unique index" do
    winner = Repository.create!(name: "race-svc", owner_identity: identities(:carol_google))

    result = miss_first_find_by do
      raise_on_create(ActiveRecord::RecordNotUnique.new("race")) { call_as_tonny("race-svc") }
    end

    assert_kind_of Manifest, result
    assert_equal winner.id, result.repository_id
    assert_equal identities(:carol_google).id, winner.reload.owner_identity_id
  end

  test "call still fails to create a new repository without an owner_identity" do
    assert_raises(ActiveRecord::RecordInvalid) do
      processor.call("race-svc", "v1", "application/vnd.docker.distribution.manifest.v2+json", manifest_json, actor: "anonymous")
    end
    assert_not Repository.exists?(name: "race-svc")
  end

  # --- Reference classification (write-path.R7) ---

  test "digest_reference? treats a colon-free reference or nil as a tag" do
    assert_equal false, ManifestProcessor.digest_reference?("v1.0.0")
    assert_equal false, ManifestProcessor.digest_reference?(nil)
  end

  test "digest_reference? accepts only the canonical lowercase sha256 form" do
    assert_equal true, ManifestProcessor.digest_reference?("sha256:#{"a" * 64}")
  end

  test "digest_reference? rejects any other colon reference as DigestInvalid" do
    [
      "sha512:#{"a" * 128}",
      "sha256:#{"A" * 64}",
      "sha256:#{"a" * 63}",
      "foo:bar"
    ].each do |reference|
      assert_raises(Registry::DigestInvalid, reference) { ManifestProcessor.digest_reference?(reference) }
    end
  end

  test "call stores a manifest under a matching digest reference without a tag" do
    digest = DigestCalculator.compute(manifest_json)

    result = call_with_reference("digest-repo", digest)

    assert_equal digest, result.digest
    assert_equal 0, Tag.count
  end

  test "call rejects a digest reference that does not match the payload before any write" do
    wrong = "sha256:#{"0" * 64}"

    assert_raises(Registry::DigestMismatch) { call_with_reference("mismatch-repo", wrong) }

    assert_not Repository.exists?(name: "mismatch-repo")
    assert_equal 0, Manifest.count
    assert_equal 0, Tag.count
    assert_equal 0, Layer.count
    assert_equal 0, TagEvent.count
  end

  test "call rejects an unsupported or malformed digest reference without creating a tag or manifest" do
    [ "sha512:#{"a" * 128}", "sha256:#{"A" * 64}", "foo:bar" ].each do |reference|
      assert_raises(Registry::DigestInvalid, reference) { call_with_reference("bad-ref-repo", reference) }
    end

    assert_equal 0, Tag.count
    assert_equal 0, Manifest.count
  end

  # write-path.D3 — the config file's real size is judged before it is read,
  # the file is closed on the refusal, and nothing is written.
  test "call refuses a config file over the limit without reading it and closes it" do
    big_config = "a" * (ManifestProcessor::MAX_DOCUMENT_SIZE + 1)
    big_digest = DigestCalculator.compute(big_config)
    blob_store.put(big_digest, StringIO.new(big_config))
    payload = JSON.parse(manifest_json).tap { |m| m["config"].merge!("digest" => big_digest, "size" => 10) }.to_json

    opened = []
    reads = 0
    real_get = blob_store.method(:get)
    blob_store.define_singleton_method(:get) do |digest|
      real_get.call(digest).tap do |file|
        opened << file
        file.define_singleton_method(:read) { |*args| reads += 1; super(*args) }
      end
    end

    error = assert_raises(Registry::ManifestInvalid) do
      processor.call("big-config-repo", "v1", "application/vnd.docker.distribution.manifest.v2+json", payload,
                     actor: "anonymous", owner_identity: identities(:tonny_google))
    end

    assert_includes error.message, "config blob"
    assert_equal 1, opened.size
    assert opened.first.closed?, "the config file must be closed on the refusal"
    assert_equal 0, reads
    assert_not Repository.exists?(name: "big-config-repo")
  end

  private

  def call_with_reference(repo_name, reference)
    processor.call(repo_name, reference, "application/vnd.docker.distribution.manifest.v2+json", manifest_json,
                   actor: "anonymous", owner_identity: identities(:tonny_google))
  end

  def call_as_tonny(repo_name)
    processor.call(repo_name, "v1", "application/vnd.docker.distribution.manifest.v2+json", manifest_json,
                   actor: "tonny@timberay.com", owner_identity: identities(:tonny_google))
  end

  def build_different_manifest_json
    new_layer = SecureRandom.random_bytes(512)
    new_layer_digest = DigestCalculator.compute(new_layer)
    blob_store.put(new_layer_digest, StringIO.new(new_layer))
    {
      schemaVersion: 2,
      mediaType: "application/vnd.docker.distribution.manifest.v2+json",
      config: { mediaType: "application/vnd.docker.container.image.v1+json", size: config_content.bytesize, digest: config_digest },
      layers: [
        { mediaType: "application/vnd.docker.image.rootfs.diff.tar.gzip", size: new_layer.bytesize, digest: new_layer_digest }
      ]
    }.to_json
  end
end
