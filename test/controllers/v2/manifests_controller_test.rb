require "test_helper"

class V2::ManifestsControllerTest < ActionDispatch::IntegrationTest
  include RepositoryRaceHelpers
  include ManifestDeleteHelpers
  include TagDeleteHelpers
  include AdminEmailHelpers

  def config_content
    @config_content ||= File.read(Rails.root.join("test/fixtures/configs/image_config.json"))
  end

  setup do
    @storage_dir = Dir.mktmpdir
    Rails.configuration.storage_path = @storage_dir

    @blob_store = BlobStore.new(@storage_dir)
    @repo_name = "test-repo"
    @repo = Repository.create!(name: @repo_name, owner_identity: identities(:tonny_google))

    @config_digest = DigestCalculator.compute(config_content)
    @layer_content = SecureRandom.random_bytes(1024)
    @layer_digest = DigestCalculator.compute(@layer_content)

    @manifest_payload = {
      schemaVersion: 2,
      mediaType: "application/vnd.docker.distribution.manifest.v2+json",
      config: { mediaType: "application/vnd.docker.container.image.v1+json", size: config_content.bytesize, digest: @config_digest },
      layers: [ { mediaType: "application/vnd.docker.image.rootfs.diff.tar.gzip", size: @layer_content.bytesize, digest: @layer_digest } ]
    }.to_json

    @blob_store.put(@config_digest, StringIO.new(config_content))
    @blob_store.put(@layer_digest, StringIO.new(@layer_content))
    Blob.create!(digest: @config_digest, size: config_content.bytesize)
    Blob.create!(digest: @layer_digest, size: @layer_content.bytesize)
  end

  teardown do
    FileUtils.rm_rf(@storage_dir)
  end

  test "PUT /v2/:name/manifests/:reference creates manifest and tag" do
    put "/v2/#{@repo_name}/manifests/v1.0.0",
        params: @manifest_payload,
        headers: { "CONTENT_TYPE" => "application/vnd.docker.distribution.manifest.v2+json" }.merge(basic_auth_for)

    assert_response 201
    assert_match(/\Asha256:/, response.headers["Docker-Content-Digest"])
  end

  test "PUT /v2/:name/manifests/:reference accepts OCI image manifest media type" do
    put "/v2/#{@repo_name}/manifests/v1.0.0",
        params: @manifest_payload,
        headers: { "CONTENT_TYPE" => "application/vnd.oci.image.manifest.v1+json" }.merge(basic_auth_for)

    assert_response 201
    assert_match(/\Asha256:/, response.headers["Docker-Content-Digest"])
    assert_equal "application/vnd.oci.image.manifest.v1+json", Manifest.last.media_type
  end

  test "GET /v2/:name/manifests/:reference returns OCI media type when stored as OCI and Accept matches" do
    put "/v2/#{@repo_name}/manifests/v1.0.0",
        params: @manifest_payload,
        headers: { "CONTENT_TYPE" => "application/vnd.oci.image.manifest.v1+json" }.merge(basic_auth_for)

    get "/v2/#{@repo_name}/manifests/v1.0.0",
        headers: { "HTTP_ACCEPT" => "application/vnd.oci.image.manifest.v1+json" }

    assert_response 200
    assert_equal "application/vnd.oci.image.manifest.v1+json", response.headers["Content-Type"]
  end

  test "GET /v2/:name/manifests/:reference returns Docker media type when stored as Docker and Accept matches" do
    put "/v2/#{@repo_name}/manifests/v1.0.0",
        params: @manifest_payload,
        headers: { "CONTENT_TYPE" => "application/vnd.docker.distribution.manifest.v2+json" }.merge(basic_auth_for)

    get "/v2/#{@repo_name}/manifests/v1.0.0",
        headers: { "HTTP_ACCEPT" => "application/vnd.docker.distribution.manifest.v2+json" }

    assert_response 200
    assert_equal "application/vnd.docker.distribution.manifest.v2+json", response.headers["Content-Type"]
  end

  test "GET /v2/:name/manifests/:reference returns 200 when Accept header is missing or */*" do
    put "/v2/#{@repo_name}/manifests/v1.0.0",
        params: @manifest_payload,
        headers: { "CONTENT_TYPE" => "application/vnd.oci.image.manifest.v1+json" }.merge(basic_auth_for)

    get "/v2/#{@repo_name}/manifests/v1.0.0", headers: { "HTTP_ACCEPT" => "*/*" }
    assert_response 200
    assert_equal "application/vnd.oci.image.manifest.v1+json", response.headers["Content-Type"]
  end

  test "GET /v2/:name/manifests/:reference returns 406 when Accept does not include the stored media type" do
    put "/v2/#{@repo_name}/manifests/v1.0.0",
        params: @manifest_payload,
        headers: { "CONTENT_TYPE" => "application/vnd.docker.distribution.manifest.v2+json" }.merge(basic_auth_for)

    get "/v2/#{@repo_name}/manifests/v1.0.0",
        headers: { "HTTP_ACCEPT" => "text/plain" }

    assert_response 406
  end

  test "PUT /v2/:name/manifests/:reference rejects unsupported media type" do
    put "/v2/#{@repo_name}/manifests/v1",
        params: "{}",
        headers: { "CONTENT_TYPE" => "application/vnd.docker.distribution.manifest.list.v2+json" }.merge(basic_auth_for)

    assert_response 415
    assert_equal "UNSUPPORTED", JSON.parse(response.body)["errors"][0]["code"]
  end

  # OPS-03: BuildKit attaches provenance by default, so even a single-platform
  # build pushes an image index; the 415 must name the flags that turn it off.
  # Plain docker build does this too on the containerd image store.
  test "PUT /v2/:name/manifests/:reference 415 message names the provenance flags" do
    put "/v2/#{@repo_name}/manifests/v1",
        params: "{}",
        headers: { "CONTENT_TYPE" => "application/vnd.oci.image.index.v1+json" }.merge(basic_auth_for)

    assert_response 415
    message = JSON.parse(response.body)["errors"][0]["message"]
    assert_includes message, "docker build --platform linux/amd64 --provenance=false --sbom=false -t <image> ."
    assert_includes message, "containerd image store"
    assert_includes message, "If docker build rejects these flags as unknown"
    assert_includes message, "DOCKER_BUILDKIT=0"
    assert_includes message, "Docker CLI before 23.0"
  end

  test "GET /v2/:name/manifests/:reference returns manifest by tag" do
    put "/v2/#{@repo_name}/manifests/v1.0.0",
        params: @manifest_payload,
        headers: { "CONTENT_TYPE" => "application/vnd.docker.distribution.manifest.v2+json" }.merge(basic_auth_for)

    get "/v2/#{@repo_name}/manifests/v1.0.0"

    assert_response 200
    assert_match(/\Asha256:/, response.headers["Docker-Content-Digest"])
    assert_equal "application/vnd.docker.distribution.manifest.v2+json", response.headers["Content-Type"]
    assert_equal 2, JSON.parse(response.body)["schemaVersion"]
  end

  test "GET /v2/:name/manifests/:reference returns manifest by digest" do
    put "/v2/#{@repo_name}/manifests/v1.0.0",
        params: @manifest_payload,
        headers: { "CONTENT_TYPE" => "application/vnd.docker.distribution.manifest.v2+json" }.merge(basic_auth_for)
    digest = response.headers["Docker-Content-Digest"]

    get "/v2/#{@repo_name}/manifests/#{digest}"
    assert_response 200
  end

  test "GET /v2/:name/manifests/:reference increments pull_count on GET" do
    put "/v2/#{@repo_name}/manifests/v1.0.0",
        params: @manifest_payload,
        headers: { "CONTENT_TYPE" => "application/vnd.docker.distribution.manifest.v2+json" }.merge(basic_auth_for)

    get "/v2/#{@repo_name}/manifests/v1.0.0"
    assert_equal 1, Manifest.last.pull_count
  end

  test "authenticated GET /v2/:name/manifests/:reference creates one PullEvent and bumps both counters" do
    put_manifest_ref("v1.0.0")

    freeze_time do
      get "/v2/#{@repo_name}/manifests/v1.0.0", headers: basic_auth_for
      assert_response 200
      assert_equal [ [ 1, Time.current ] ], Manifest.pluck(:pull_count, :last_pulled_at)
    end
    assert_equal 1, PullEvent.count
    assert_equal "v1.0.0", PullEvent.last.tag_name
  end

  # delete-auth.DA6: an anonymous pull keeps the aggregate counters, written
  # in one statement, and leaves no per-request detail row.
  test "anonymous GET /v2/:name/manifests/:reference records no PullEvent and updates both counters in one statement" do
    put_manifest_ref("v1.0.0")

    updates = nil
    freeze_time do
      updates = manifest_update_statements { get "/v2/#{@repo_name}/manifests/v1.0.0" }
      assert_response 200
      assert_equal [ [ 1, Time.current ] ], Manifest.pluck(:pull_count, :last_pulled_at)
    end
    assert_equal 1, updates.size, "expected one UPDATE of manifests, got: #{updates.inspect}"
    assert_equal 0, PullEvent.count
  end

  test "HEAD /v2/:name/manifests/:reference creates no PullEvent, anonymous or authenticated" do
    put_manifest_ref("v1.0.0")

    head "/v2/#{@repo_name}/manifests/v1.0.0"
    assert_response 200
    head "/v2/#{@repo_name}/manifests/v1.0.0", headers: basic_auth_for
    assert_response 200

    assert_equal 0, PullEvent.count
    assert_equal [ [ 0, nil ] ], Manifest.pluck(:pull_count, :last_pulled_at)
  end

  # E-38: PullEvent must capture the request's User-Agent header so we can
  # report on which clients (docker, podman, ci runners) are pulling images.
  test "GET /v2/:name/manifests/:reference records request user_agent on PullEvent" do
    put "/v2/#{@repo_name}/manifests/v1.0.0",
        params: @manifest_payload,
        headers: { "CONTENT_TYPE" => "application/vnd.docker.distribution.manifest.v2+json" }.merge(basic_auth_for)

    user_agent = "docker/24.0.0 (linux)"
    get "/v2/#{@repo_name}/manifests/v1.0.0", headers: { "HTTP_USER_AGENT" => user_agent }.merge(basic_auth_for)

    assert_response :ok
    assert_equal user_agent, PullEvent.last.user_agent
  end

  # E-39: pull_count must increment atomically when concurrent pulls hit the
  # same manifest. The controller uses Manifest#increment! which translates
  # into a single SQL UPDATE … SET pull_count = pull_count + 1, so N
  # concurrent GETs must yield exactly pull_count == N (no lost updates).
  #
  # Implementation note: the integration-test session is single-threaded, so
  # we exercise the increment path at the model level — the same code the
  # controller calls on line 95 of v2/manifests_controller.rb. SQLite's
  # write serialization plus the timeout make this safe to assert.
  test "Manifest#increment!(:pull_count) is atomic across N concurrent threads" do
    put "/v2/#{@repo_name}/manifests/v1.0.0",
        params: @manifest_payload,
        headers: { "CONTENT_TYPE" => "application/vnd.docker.distribution.manifest.v2+json" }.merge(basic_auth_for)

    manifest = Manifest.last
    assert_equal 0, manifest.pull_count

    n = 10
    barrier = Queue.new
    threads = Array.new(n) do
      Thread.new do
        # Wait until main thread releases the barrier, so all threads race together.
        barrier.pop
        ActiveRecord::Base.connection_pool.with_connection do
          Manifest.find(manifest.id).increment!(:pull_count)
        end
      end
    end
    n.times { barrier << :go }
    threads.each(&:join)

    assert_equal n, manifest.reload.pull_count, "concurrent increments must not lose updates"
  end

  test "GET /v2/:name/manifests/:reference returns 404 for unknown tag" do
    get "/v2/#{@repo_name}/manifests/nonexistent"
    assert_response 404
  end

  test "HEAD /v2/:name/manifests/:reference returns headers without body" do
    put "/v2/#{@repo_name}/manifests/v1.0.0",
        params: @manifest_payload,
        headers: { "CONTENT_TYPE" => "application/vnd.docker.distribution.manifest.v2+json" }.merge(basic_auth_for)

    head "/v2/#{@repo_name}/manifests/v1.0.0"

    assert_response 200
    assert_match(/\Asha256:/, response.headers["Docker-Content-Digest"])
    assert_empty response.body
  end

  test "HEAD /v2/:name/manifests/:reference does NOT increment pull_count" do
    put "/v2/#{@repo_name}/manifests/v1.0.0",
        params: @manifest_payload,
        headers: { "CONTENT_TYPE" => "application/vnd.docker.distribution.manifest.v2+json" }.merge(basic_auth_for)

    head "/v2/#{@repo_name}/manifests/v1.0.0"
    assert_equal 0, Manifest.last.pull_count
  end

  test "DELETE /v2/:name/manifests/:digest deletes manifest and associated tags" do
    put "/v2/#{@repo_name}/manifests/v1.0.0",
        params: @manifest_payload,
        headers: { "CONTENT_TYPE" => "application/vnd.docker.distribution.manifest.v2+json" }.merge(basic_auth_for)

    digest = Manifest.last.digest
    repo = Repository.find_by!(name: @repo_name)
    delete "/v2/#{@repo_name}/manifests/#{digest}", headers: basic_auth_for

    assert_response 202
    assert_nil Manifest.find_by(digest: digest)
    assert_equal 0, repo.tags.count
  end

  # --- INT-06: a tag reference deletes only that tag (OCI "Deleting tags") ---

  test "DELETE by tag removes only that tag, records its delete event and keeps the manifest" do
    layer = store_layer(@blob_store, 10)
    manifest = push_manifest(@blob_store, @repo_name, [ layer ], tag: "v1")
    push_manifest(@blob_store, @repo_name, [ layer ], tag: "latest")

    delete "/v2/#{@repo_name}/manifests/v1", headers: basic_auth_for

    assert_response 202
    assert_equal [ "latest" ], @repo.tags.pluck(:name)
    assert Manifest.exists?(manifest.id), "a tag delete must not delete the manifest"
    assert_equal 1, references_count(layer)
    event = TagEvent.where(repository: @repo, tag_name: "v1", action: "delete").sole
    assert_equal manifest.digest, event.previous_digest
    assert_equal "tonny@timberay.com", event.actor
    assert_equal identities(:tonny_google).id, event.actor_identity_id
    assert_equal 0, TagEvent.where(repository: @repo, tag_name: "latest", action: "delete").count
  end

  test "DELETE of the last tag leaves the manifest tagless, pullable by digest, with its GC grace started" do
    manifest = push_manifest(@blob_store, @repo_name, [ store_layer(@blob_store, 10) ], tag: "v1")

    freeze_time do
      delete "/v2/#{@repo_name}/manifests/v1", headers: basic_auth_for

      assert_response 202
      assert_equal Time.current, manifest.reload.untagged_at
    end

    get "/v2/#{@repo_name}/manifests/#{manifest.digest}", headers: basic_auth_for
    assert_response 200
    get "/v2/#{@repo_name}/manifests/v1", headers: basic_auth_for
    assert_response 404
  end

  test "DELETE by an unknown tag answers MANIFEST_UNKNOWN and changes nothing" do
    push_manifest(@blob_store, @repo_name, [ store_layer(@blob_store, 10) ], tag: "v1")
    before = delete_state(@repo)

    delete "/v2/#{@repo_name}/manifests/nope", headers: basic_auth_for

    assert_response 404
    assert_equal "MANIFEST_UNKNOWN", JSON.parse(response.body)["errors"].first["code"]
    assert_equal before, delete_state(@repo)
  end

  test "DELETE by tag judges only that tag's protection" do
    @repo.update!(tag_protection_policy: "semver")
    layer = store_layer(@blob_store, 10)
    push_manifest(@blob_store, @repo_name, [ layer ], tag: "v1.0.0")
    push_manifest(@blob_store, @repo_name, [ layer ], tag: "dev")

    delete "/v2/#{@repo_name}/manifests/dev", headers: basic_auth_for

    assert_response 202
    assert_equal [ "v1.0.0" ], @repo.tags.pluck(:name)
  end

  test "DELETE by tag honors a protection policy changed after the request loaded the repository" do
    @repo.update!(tag_protection_policy: "custom_regex", tag_protection_pattern: "^keep-")
    push_manifest(@blob_store, @repo_name, [ store_layer(@blob_store, 10) ], tag: "release-1")
    before = delete_state(@repo)

    on_delete_authorization(-> { @repo.update!(tag_protection_pattern: "^release-") }) do
      delete "/v2/#{@repo_name}/manifests/release-1", headers: basic_auth_for
    end

    assert_response 409
    assert_equal "release-1", JSON.parse(response.body)["errors"].first["detail"]["tag"]
    assert_equal before, delete_state(@repo), "a refused delete must leave no audit row or partial delete"
  end

  test "DELETE by tag by a non-member returns 403 and keeps the tag" do
    push_manifest(@blob_store, @repo_name, [ store_layer(@blob_store, 10) ], tag: "v1")

    delete "/v2/#{@repo_name}/manifests/v1",
           headers: basic_auth_for(pat_raw: CAROL_CLI_RAW, email: "carol@timberay.com")

    assert_response 403
    assert @repo.tags.exists?(name: "v1")
  end

  test "PUT stores a manifest with the same layer twice and DELETE releases both references" do
    layer = { mediaType: "application/vnd.docker.image.rootfs.diff.tar.gzip", size: @layer_content.bytesize, digest: @layer_digest }
    payload = JSON.parse(@manifest_payload).merge("layers" => [ layer, layer ]).to_json
    blob = Blob.find_by!(digest: @layer_digest)

    2.times do
      put "/v2/#{@repo_name}/manifests/v1",
          params: payload,
          headers: { "CONTENT_TYPE" => "application/vnd.docker.distribution.manifest.v2+json" }.merge(basic_auth_for)

      assert_response 201
      manifest = @repo.manifests.find_by!(digest: response.headers["Docker-Content-Digest"])
      assert_equal [ [ 0, blob.id ], [ 1, blob.id ] ], manifest.layers.order(:position).pluck(:position, :blob_id)
      assert_equal 2, blob.reload.references_count
      assert_equal 2 * @layer_content.bytesize, @repo.reload.total_size
    end

    delete "/v2/#{@repo_name}/manifests/#{response.headers["Docker-Content-Digest"]}", headers: basic_auth_for

    assert_response 202
    assert_equal 0, blob.reload.references_count
    assert_equal 0, Layer.where(blob_id: blob.id).count
  end

  test "DELETE manifest is atomic: a failure mid-delete rolls back tag and ref decrements" do
    repo = Repository.create!(name: "atomic-del-#{SecureRandom.hex(4)}", owner_identity: identities(:tonny_google))
    manifest = repo.manifests.create!(
      digest: "sha256:#{"c" * 64}",
      media_type: "application/vnd.docker.distribution.manifest.v2+json",
      payload: "{}", size: 2
    )
    blob = Blob.create!(digest: "sha256:#{"d" * 64}", size: 10, references_count: 1)
    Layer.create!(manifest: manifest, blob: blob, position: 0)
    repo.tags.create!(name: "v1", manifest: manifest)

    # Force the final manifest.destroy! to fail, simulating a mid-delete error.
    Manifest.class_eval do
      alias_method :__orig_destroy_bang_atomic, :destroy!
      def destroy!
        raise "boom"
      end
    end
    begin
      delete "/v2/#{repo.name}/manifests/#{manifest.digest}", headers: basic_auth_for
    rescue RuntimeError
      # may surface as a raised error or a 500 depending on env; either way the
      # transaction must have rolled back.
    ensure
      Manifest.class_eval do
        alias_method :destroy!, :__orig_destroy_bang_atomic
        remove_method :__orig_destroy_bang_atomic
      end
    end

    assert Manifest.exists?(id: manifest.id), "manifest must survive a rolled-back delete"
    assert_equal 1, blob.reload.references_count, "blob ref decrement must roll back"
    assert repo.tags.exists?(name: "v1"), "tag destroy must roll back"
    assert_equal 0, TagEvent.where(repository: repo, tag_name: "v1", action: "delete").count,
      "delete TagEvent must roll back"
  end

  # --- delete-auth.DA2: manifest delete and repository size ---

  test "DELETE leaves the repository size equal to the remaining layers, down to the last manifest" do
    a, b, c = store_layer(@blob_store, 100), store_layer(@blob_store, 20), store_layer(@blob_store, 3)
    one = push_manifest(@blob_store, @repo_name, [ a, a, b ], tag: "one")
    two = push_manifest(@blob_store, @repo_name, [ b, c ], tag: "two")
    assert_equal 2 * 100 + 20 + 20 + 3, @repo.reload.total_size

    delete "/v2/#{@repo_name}/manifests/#{one.digest}", headers: basic_auth_for

    assert_response 202
    assert_equal [ 0, 1, 1 ], [ a, b, c ].map { |layer| references_count(layer) }
    assert_equal 20 + 3, @repo.reload.total_size

    delete "/v2/#{@repo_name}/manifests/#{two.digest}", headers: basic_auth_for

    assert_response 202
    assert_equal [ 0, 0, 0 ], [ a, b, c ].map { |layer| references_count(layer) }
    assert_equal 0, @repo.reload.total_size
  end

  # delete-auth.DA6: pull detail rows go in one set-based statement inside
  # the manifest delete transaction.
  test "DELETE removes every pull event of the manifest in one statement" do
    a = store_layer(@blob_store, 100)
    one = push_manifest(@blob_store, @repo_name, [ a ], tag: "one")
    two = push_manifest(@blob_store, @repo_name, [ a, a ], tag: "two")
    assert_not_equal one.id, two.id
    3.times { add_pull_event(one) }
    kept = add_pull_event(two)

    deletes = pull_event_delete_statements do
      delete "/v2/#{@repo_name}/manifests/#{one.digest}", headers: basic_auth_for
    end

    assert_response 202
    assert_equal 1, deletes.size, "expected one DELETE of pull_events, got: #{deletes.inspect}"
    assert_equal [ kept.id ], PullEvent.pluck(:id)
  end

  test "DELETE keeps the pull events when the delete fails, and a retry removes them" do
    a = store_layer(@blob_store, 100)
    one = push_manifest(@blob_store, @repo_name, [ a ], tag: "one")
    events = Array.new(2) { add_pull_event(one) }

    fail_after_size_refresh do
      assert_raises(RuntimeError) { delete "/v2/#{@repo_name}/manifests/#{one.digest}", headers: basic_auth_for }
    end
    assert_equal events.map(&:id).sort, PullEvent.where(manifest_id: one.id).order(:id).pluck(:id)

    delete "/v2/#{@repo_name}/manifests/#{one.digest}", headers: basic_auth_for
    assert_response 202
    assert_equal 0, PullEvent.count
  end

  test "DELETE rolls back counts, manifest, tags, audit rows and size when it fails, and a retry succeeds" do
    a, b = store_layer(@blob_store, 100), store_layer(@blob_store, 20)
    one = push_manifest(@blob_store, @repo_name, [ a, a, b ], tag: "one")
    push_manifest(@blob_store, @repo_name, [ b ], tag: "two")
    before = delete_state(@repo)

    fail_after_size_refresh do
      assert_raises(RuntimeError) { delete "/v2/#{@repo_name}/manifests/#{one.digest}", headers: basic_auth_for }
    end

    assert_equal before, delete_state(@repo)

    delete "/v2/#{@repo_name}/manifests/#{one.digest}", headers: basic_auth_for

    assert_response 202
    assert_not Manifest.exists?(one.id)
    assert_equal [ 0, 1 ], [ a, b ].map { |layer| references_count(layer) }
    assert_equal 1, TagEvent.where(repository: @repo, tag_name: "one", action: "delete").count
    assert_equal 20, @repo.reload.total_size
  end

  # Tag protection tests — protected_repo and its tag set up inline in each test

  test "a protected tag can be created and re-pushed with the same digest, but not replaced or deleted" do
    @repo.update!(tag_protection_policy: "semver")
    headers = { "CONTENT_TYPE" => "application/vnd.docker.distribution.manifest.v2+json" }.merge(basic_auth_for)

    put "/v2/#{@repo_name}/manifests/v1.0.0", params: @manifest_payload, headers: headers
    assert_response 201, "first creation of a protected tag must succeed"
    digest = response.headers["Docker-Content-Digest"]

    put "/v2/#{@repo_name}/manifests/v1.0.0", params: @manifest_payload, headers: headers
    assert_response 201, "an equal-digest retry must succeed"

    replacement = push_manifest(@blob_store, @repo_name, [ store_layer(@blob_store, 10) ])
    put "/v2/#{@repo_name}/manifests/v1.0.0", params: replacement.payload, headers: headers
    assert_response 409
    assert_equal "DENIED", JSON.parse(response.body)["errors"].first["code"]

    delete "/v2/#{@repo_name}/manifests/v1.0.0", headers: basic_auth_for
    assert_response 409
    assert_equal digest, @repo.tags.find_by!(name: "v1.0.0").manifest.digest
  end

  test "registry DELETE honors a custom regex changed after the request loaded the repository" do
    @repo.update!(tag_protection_policy: "custom_regex", tag_protection_pattern: "^keep-")
    manifest = push_manifest(@blob_store, @repo_name, [ store_layer(@blob_store, 10) ], tag: "release-1")
    before = delete_state(@repo)

    on_delete_authorization(-> { @repo.update!(tag_protection_pattern: "^release-") }) do
      delete "/v2/#{@repo_name}/manifests/#{manifest.digest}", headers: basic_auth_for
    end

    assert_response 409
    assert_equal "release-1", JSON.parse(response.body)["errors"].first["detail"]["tag"]
    assert_equal before, delete_state(@repo), "a refused delete must leave no audit row or partial delete"
  end

  # Guard: the manifest's tags are read at the in-transaction check, so a
  # protected tag attached before it blocks the delete of every tag.
  test "registry DELETE refuses when a protected tag is attached to the manifest before the check" do
    @repo.update!(tag_protection_policy: "semver")
    manifest = push_manifest(@blob_store, @repo_name, [ store_layer(@blob_store, 10) ], tag: "latest")
    before = nil
    attach = lambda do
      @repo.tags.create!(name: "v1.0.0", manifest: manifest)
      before = delete_state(@repo)
    end

    on_delete_authorization(attach) do
      delete "/v2/#{@repo_name}/manifests/#{manifest.digest}", headers: basic_auth_for
    end

    assert_response 409
    assert_equal "v1.0.0", JSON.parse(response.body)["errors"].first["detail"]["tag"]
    assert_equal before, delete_state(@repo), "the unprotected tag and its audit must not be deleted either"
  end

  test "registry DELETE answers NAME_UNKNOWN when the repository is deleted after the request loaded it" do
    manifest = push_manifest(@blob_store, @repo_name, [ store_layer(@blob_store, 10) ], tag: "x")

    on_delete_authorization(-> { Repository.find(@repo.id).destroy! }) do
      delete "/v2/#{@repo_name}/manifests/#{manifest.digest}", headers: basic_auth_for
    end

    assert_response 404
    assert_equal "NAME_UNKNOWN", JSON.parse(response.body)["errors"].first["code"]
  end

  test "DELETE /v2/:name/manifests/:digest when connected tag is protected returns 409 Conflict with DENIED envelope" do
    repo = Repository.create!(name: "example", tag_protection_policy: "semver", owner_identity: identities(:tonny_google))
    manifest = repo.manifests.create!(digest: "sha256:#{"a" * 64}", media_type: "application/vnd.docker.distribution.manifest.v2+json", payload: "{}", size: 2)
    repo.tags.create!(name: "v1.0.0", manifest: manifest)

    delete "/v2/#{repo.name}/manifests/#{manifest.digest}", headers: basic_auth_for
    assert_response :conflict
    body = JSON.parse(response.body)
    assert_includes body["errors"].first["code"], "DENIED"
    assert_equal "v1.0.0", body["errors"].first["detail"]["tag"]
    assert_equal "semver", body["errors"].first["detail"]["policy"]
  end

  test "DELETE /v2/:name/manifests/:reference returns 409 even when called with tag reference" do
    repo = Repository.create!(name: "example", tag_protection_policy: "semver", owner_identity: identities(:tonny_google))
    manifest = repo.manifests.create!(digest: "sha256:#{"a" * 64}", media_type: "application/vnd.docker.distribution.manifest.v2+json", payload: "{}", size: 2)
    repo.tags.create!(name: "v1.0.0", manifest: manifest)

    delete "/v2/#{repo.name}/manifests/v1.0.0", headers: basic_auth_for
    assert_response :conflict
  end

  test "DELETE /v2/:name/manifests/:digest when connected tag is protected does NOT destroy the manifest" do
    repo = Repository.create!(name: "example", tag_protection_policy: "semver", owner_identity: identities(:tonny_google))
    manifest = repo.manifests.create!(digest: "sha256:#{"a" * 64}", media_type: "application/vnd.docker.distribution.manifest.v2+json", payload: "{}", size: 2)
    repo.tags.create!(name: "v1.0.0", manifest: manifest)

    delete "/v2/#{repo.name}/manifests/#{manifest.digest}", headers: basic_auth_for
    assert Manifest.find_by(id: manifest.id).present?
  end

  test "DELETE /v2/:name/manifests/:digest when no connected tag is protected returns 202 Accepted" do
    repo = Repository.create!(name: "open", owner_identity: identities(:tonny_google))
    manifest = repo.manifests.create!(
      digest: "sha256:#{"d" * 64}",
      media_type: "application/vnd.docker.distribution.manifest.v2+json",
      payload: "{}", size: 2
    )
    delete "/v2/#{repo.name}/manifests/#{manifest.digest}", headers: basic_auth_for
    assert_response :accepted
  end

  # --- Task 2.5: actor 실명화 (current_user.email) ---

  test "authenticated PUT records TagEvent.actor = current_user.email" do
    repo_name = "actor-realname-put-repo"
    Repository.create!(name: repo_name, owner_identity: identities(:tonny_google))
    headers = { "CONTENT_TYPE" => "application/vnd.docker.distribution.manifest.v2+json" }.merge(basic_auth_for)

    assert_difference -> { TagEvent.where(actor: "tonny@timberay.com").count }, +1 do
      put "/v2/#{repo_name}/manifests/v1", params: @manifest_payload, headers: headers
    end
    assert_response :created
  end

  test "authenticated DELETE records TagEvent.actor = current_user.email for each tag" do
    repo = Repository.create!(name: "actor-realname-delete-repo", owner_identity: identities(:tonny_google))
    manifest = repo.manifests.create!(
      digest: "sha256:#{SecureRandom.hex(32)}",
      media_type: "application/vnd.docker.distribution.manifest.v2+json",
      payload: "{}",
      size: 2
    )
    repo.tags.create!(name: "v1-realname", manifest: manifest)

    assert_difference -> { TagEvent.where(actor: "tonny@timberay.com", action: "delete").count }, +1 do
      delete "/v2/#{repo.name}/manifests/#{manifest.digest}", headers: basic_auth_for
    end
  end

  # ---------------------------------------------------------------------------
  # Stage 2: authorization
  # ---------------------------------------------------------------------------

  test "PUT /v2/:name/manifests/:ref by non-member returns 403" do
    # carol is a non-admin, non-owner, non-member of tonny's repo
    repo = Repository.create!(
      name: "authz-mfst-#{SecureRandom.hex(4)}",
      owner_identity: identities(:tonny_google)
    )
    put "/v2/#{repo.name}/manifests/v1",
        params: @manifest_payload,
        headers: { "CONTENT_TYPE" => "application/vnd.docker.distribution.manifest.v2+json" }
              .merge(basic_auth_for(pat_raw: CAROL_CLI_RAW, email: "carol@timberay.com"))
    assert_response 403
    assert_equal "DENIED", JSON.parse(response.body)["errors"][0]["code"]
  end

  test "PUT /v2/:name/manifests/:ref by owner returns 201" do
    repo = Repository.create!(
      name: "authz-owner-push-#{SecureRandom.hex(4)}",
      owner_identity: identities(:tonny_google)
    )
    put "/v2/#{repo.name}/manifests/v1",
        params: @manifest_payload,
        headers: { "CONTENT_TYPE" => "application/vnd.docker.distribution.manifest.v2+json" }
              .merge(basic_auth_for)
    assert_response 201
  end

  test "DELETE /v2/:name/manifests/:ref by non-member returns 403" do
    repo = Repository.create!(
      name: "authz-del-#{SecureRandom.hex(4)}",
      owner_identity: identities(:tonny_google)
    )
    # seed a manifest
    put "/v2/#{repo.name}/manifests/v1",
        params: @manifest_payload,
        headers: { "CONTENT_TYPE" => "application/vnd.docker.distribution.manifest.v2+json" }
              .merge(basic_auth_for)
    digest = response.headers["Docker-Content-Digest"]

    delete "/v2/#{repo.name}/manifests/#{digest}",
           headers: basic_auth_for(pat_raw: CAROL_CLI_RAW, email: "carol@timberay.com")
    assert_response 403
  end

  # G7 — admin break-glass: REGISTRY_ADMIN_EMAIL may write/delete ANY repository
  # (so orphaned/misowned repos can be repaired without a member record), while
  # a regular non-admin non-member is still denied.
  test "admin (break-glass) PUT manifest on another user's repo returns 201" do
    repo = Repository.create!(
      name: "breakglass-put-#{SecureRandom.hex(4)}",
      owner_identity: identities(:tonny_google)
    )
    put "/v2/#{repo.name}/manifests/v1",
        params: @manifest_payload,
        headers: { "CONTENT_TYPE" => "application/vnd.docker.distribution.manifest.v2+json" }
              .merge(basic_auth_for(pat_raw: ADMIN_CLI_RAW, email: "admin@timberay.com"))
    assert_response 201
  end

  test "admin (break-glass) DELETE manifest on another user's repo returns 202" do
    repo = Repository.create!(
      name: "breakglass-del-#{SecureRandom.hex(4)}",
      owner_identity: identities(:tonny_google)
    )
    put "/v2/#{repo.name}/manifests/v1",
        params: @manifest_payload,
        headers: { "CONTENT_TYPE" => "application/vnd.docker.distribution.manifest.v2+json" }
              .merge(basic_auth_for)
    digest = response.headers["Docker-Content-Digest"]

    delete "/v2/#{repo.name}/manifests/#{digest}",
           headers: basic_auth_for(pat_raw: ADMIN_CLI_RAW, email: "admin@timberay.com")
    assert_response 202
  end

  # AUTH-01 / ADR-0009 — PAT break-glass follows the current REGISTRY_ADMIN_EMAIL
  # on every request, so an existing PAT gains or loses it without a new sign-in.
  # Owner and member permissions are judged as before.
  def auth01_put(repo, pat_raw:, email:)
    put "/v2/#{repo.name}/manifests/v1",
        params: @manifest_payload,
        headers: { "CONTENT_TYPE" => "application/vnd.docker.distribution.manifest.v2+json" }
              .merge(basic_auth_for(pat_raw: pat_raw, email: email))
  end

  def auth01_seeded_repo(prefix, owner: identities(:tonny_google))
    repo = Repository.create!(name: "#{prefix}-#{SecureRandom.hex(4)}", owner_identity: owner)
    owner_auth = owner == identities(:admin_google) ? { pat_raw: ADMIN_CLI_RAW, email: "admin@timberay.com" } : { pat_raw: TONNY_CLI_RAW, email: "tonny@timberay.com" }
    auth01_put(repo, **owner_auth)
    assert_response 201
    [ repo, response.headers["Docker-Content-Digest"] ]
  end

  test "PAT: a user named by REGISTRY_ADMIN_EMAIL later gets break-glass on an existing PAT" do
    repo, digest = auth01_seeded_repo("auth01-pat-grant")
    Rails.configuration.x.registry.admin_email = "carol@timberay.com"

    auth01_put(repo, pat_raw: CAROL_CLI_RAW, email: "carol@timberay.com")
    assert_response 201

    delete "/v2/#{repo.name}/manifests/#{digest}",
           headers: basic_auth_for(pat_raw: CAROL_CLI_RAW, email: "carol@timberay.com")
    assert_response 202
  end

  test "PAT: the previous admin's existing PAT loses break-glass when REGISTRY_ADMIN_EMAIL changes" do
    repo, digest = auth01_seeded_repo("auth01-pat-revoke")
    Rails.configuration.x.registry.admin_email = "boss@timberay.com"

    auth01_put(repo, pat_raw: ADMIN_CLI_RAW, email: "admin@timberay.com")
    assert_response 403

    delete "/v2/#{repo.name}/manifests/#{digest}",
           headers: basic_auth_for(pat_raw: ADMIN_CLI_RAW, email: "admin@timberay.com")
    assert_response 403
  end

  test "PAT: no break-glass when REGISTRY_ADMIN_EMAIL is unset" do
    repo, digest = auth01_seeded_repo("auth01-pat-unset")
    Rails.configuration.x.registry.admin_email = nil

    auth01_put(repo, pat_raw: ADMIN_CLI_RAW, email: "admin@timberay.com")
    assert_response 403

    delete "/v2/#{repo.name}/manifests/#{digest}",
           headers: basic_auth_for(pat_raw: ADMIN_CLI_RAW, email: "admin@timberay.com")
    assert_response 403
  end

  test "PAT: the previous admin keeps owner and member permissions after revocation" do
    Rails.configuration.x.registry.admin_email = "boss@timberay.com"
    admin_auth = { headers: basic_auth_for(pat_raw: ADMIN_CLI_RAW, email: "admin@timberay.com") }

    # writer member: write allowed, delete denied
    writer_repo, writer_digest = auth01_seeded_repo("auth01-pat-writer")
    writer_repo.repository_members.create!(identity: identities(:admin_google), role: "writer")
    auth01_put(writer_repo, pat_raw: ADMIN_CLI_RAW, email: "admin@timberay.com")
    assert_response 201
    delete "/v2/#{writer_repo.name}/manifests/#{writer_digest}", **admin_auth
    assert_response 403

    # admin member: delete allowed
    member_repo, member_digest = auth01_seeded_repo("auth01-pat-member")
    member_repo.repository_members.create!(identity: identities(:admin_google), role: "admin")
    delete "/v2/#{member_repo.name}/manifests/#{member_digest}", **admin_auth
    assert_response 202

    # owner: delete allowed
    own_repo, own_digest = auth01_seeded_repo("auth01-pat-owner", owner: identities(:admin_google))
    delete "/v2/#{own_repo.name}/manifests/#{own_digest}", **admin_auth
    assert_response 202
  end

  test "PAT: no break-glass when the setting names a stale users.email" do
    repo, digest = auth01_seeded_repo("auth01-pat-stale", owner: identities(:admin_google))
    sign_in_with_taken_email!(identities(:tonny_google), "carol@timberay.com")
    Rails.configuration.x.registry.admin_email = "tonny@timberay.com"

    auth01_put(repo, pat_raw: TONNY_CLI_RAW, email: "tonny@timberay.com")
    assert_response 403

    delete "/v2/#{repo.name}/manifests/#{digest}",
           headers: basic_auth_for(pat_raw: TONNY_CLI_RAW, email: "tonny@timberay.com")
    assert_response 403
  end

  test "PAT: no break-glass when two accounts match the setting ignoring case" do
    repo, digest = auth01_seeded_repo("auth01-pat-dup")
    create_case_variant_user!("CAROL@timberay.com")
    Rails.configuration.x.registry.admin_email = "carol@timberay.com"

    auth01_put(repo, pat_raw: CAROL_CLI_RAW, email: "carol@timberay.com")
    assert_response 403

    delete "/v2/#{repo.name}/manifests/#{digest}",
           headers: basic_auth_for(pat_raw: CAROL_CLI_RAW, email: "carol@timberay.com")
    assert_response 403
  end

  test "PAT: an old identity's PAT gets no break-glass after a new identity joins on the stale email" do
    repo, digest = auth01_seeded_repo("auth01-pat-multi", owner: identities(:admin_google))
    sign_in_with_taken_email!(identities(:tonny_google), "carol@timberay.com")
    sign_in_new_identity!("tonny@timberay.com")
    Rails.configuration.x.registry.admin_email = "tonny@timberay.com"

    # TONNY_CLI_RAW belongs to the old identity (now carol@timberay.com).
    auth01_put(repo, pat_raw: TONNY_CLI_RAW, email: "tonny@timberay.com")
    assert_response 403

    delete "/v2/#{repo.name}/manifests/#{digest}",
           headers: basic_auth_for(pat_raw: TONNY_CLI_RAW, email: "tonny@timberay.com")
    assert_response 403
  end

  test "DELETE /v2/:name/manifests/:ref records actor_identity_id" do
    repo = Repository.create!(
      name: "authz-actid-#{SecureRandom.hex(4)}",
      owner_identity: identities(:tonny_google)
    )
    put "/v2/#{repo.name}/manifests/v1",
        params: @manifest_payload,
        headers: { "CONTENT_TYPE" => "application/vnd.docker.distribution.manifest.v2+json" }
              .merge(basic_auth_for)
    digest = response.headers["Docker-Content-Digest"]

    delete "/v2/#{repo.name}/manifests/#{digest}", headers: basic_auth_for
    assert_response 202

    event = TagEvent.order(:occurred_at).last
    assert_equal identities(:tonny_google).id, event.actor_identity_id
  end

  # write-path.R2b — first-write race on the manifest PUT entry point. A PUT is
  # the first write when every referenced blob was already pushed or mounted.
  test "PUT succeeds for the same pusher after losing the first-write race on model uniqueness" do
    name = "race-mfst-#{SecureRandom.hex(4)}"
    Repository.create!(name: name, owner_identity: identities(:tonny_google))

    miss_first_find_by { put_manifest(name, basic_auth_for) }

    assert_response 201
    repo = Repository.find_by!(name: name)
    assert_equal 1, Repository.where(name: name).count
    assert_equal identities(:tonny_google).id, repo.owner_identity_id
    assert_equal 1, repo.manifests.count
  end

  test "PUT succeeds for the same pusher after losing the first-write race on the unique index" do
    name = "race-mfst-#{SecureRandom.hex(4)}"
    Repository.create!(name: name, owner_identity: identities(:tonny_google))

    miss_first_find_by do
      raise_on_create(ActiveRecord::RecordNotUnique.new("race")) { put_manifest(name, basic_auth_for) }
    end

    assert_response 201
    assert_equal 1, Repository.where(name: name).count
    assert_equal 1, Repository.find_by!(name: name).manifests.count
  end

  test "PUT lets a writer member through after the race and keeps the winner as owner" do
    name = "race-mfst-#{SecureRandom.hex(4)}"
    winner = Repository.create!(name: name, owner_identity: identities(:carol_google))
    RepositoryMember.create!(repository: winner, identity: identities(:tonny_google), role: "writer")

    miss_first_find_by { put_manifest(name, basic_auth_for) }

    assert_response 201
    assert_equal identities(:carol_google).id, winner.reload.owner_identity_id
  end

  test "PUT denies a non-member who loses the race and keeps the owner" do
    name = "race-mfst-#{SecureRandom.hex(4)}"
    winner = Repository.create!(name: name, owner_identity: identities(:tonny_google))
    carol = basic_auth_for(pat_raw: CAROL_CLI_RAW, email: "carol@timberay.com")

    miss_first_find_by { put_manifest(name, carol) }
    assert_response 403
    assert_equal "DENIED", JSON.parse(response.body)["errors"][0]["code"]

    miss_first_find_by do
      raise_on_create(ActiveRecord::RecordNotUnique.new("race")) { put_manifest(name, carol) }
    end
    assert_response 403

    assert_equal identities(:tonny_google).id, winner.reload.owner_identity_id
    assert_equal 0, winner.manifests.count
  end

  test "PUT propagates a repository validation failure that is not only name :taken" do
    name = "race-mfst-#{SecureRandom.hex(4)}"
    record = Repository.new(name: name)
    record.errors.add(:name, :taken)
    record.errors.add(:owner_identity, :blank)

    raise_on_create(ActiveRecord::RecordInvalid.new(record)) { put_manifest(name, basic_auth_for) }

    assert_response 422
    assert_not Repository.exists?(name: name)
  end

  # --- Reference classification (write-path.R7) ---

  INVALID_REFERENCES = [
    "sha512:#{"a" * 128}",
    "sha256:#{"A" * 64}",
    "foo:bar"
  ].freeze

  test "PUT by a matching digest reference stores the manifest without a tag" do
    digest = DigestCalculator.compute(@manifest_payload)

    put_manifest_ref(digest)

    assert_response 201
    assert_equal digest, response.headers["Docker-Content-Digest"]
    assert_equal 0, @repo.tags.count
  end

  test "PUT by a digest reference that does not match the body returns 400 DIGEST_INVALID and stores nothing" do
    put_manifest_ref("sha256:#{"0" * 64}")

    assert_response 400
    assert_equal "DIGEST_INVALID", JSON.parse(response.body)["errors"][0]["code"]
    assert_equal 0, @repo.manifests.count
    assert_equal 0, @repo.tags.count
  end

  test "PUT by an unsupported or malformed digest reference returns 400 DIGEST_INVALID and creates no tag" do
    INVALID_REFERENCES.each do |reference|
      put_manifest_ref(reference)

      assert_response 400, reference
      assert_equal "DIGEST_INVALID", JSON.parse(response.body)["errors"][0]["code"]
    end
    assert_equal 0, @repo.manifests.count
    assert_equal 0, @repo.tags.count
  end

  test "GET, HEAD and DELETE by an unsupported or malformed digest reference return 400" do
    put_manifest_ref("v1")

    INVALID_REFERENCES.each do |reference|
      get "/v2/#{@repo_name}/manifests/#{reference}", headers: basic_auth_for
      assert_response 400, "GET #{reference}"
      assert_equal "DIGEST_INVALID", JSON.parse(response.body)["errors"][0]["code"]

      head "/v2/#{@repo_name}/manifests/#{reference}", headers: basic_auth_for
      assert_response 400, "HEAD #{reference}"

      delete "/v2/#{@repo_name}/manifests/#{reference}", headers: basic_auth_for
      assert_response 400, "DELETE #{reference}"
      assert_equal "DIGEST_INVALID", JSON.parse(response.body)["errors"][0]["code"]
    end
    assert_equal 1, @repo.manifests.count
    assert_equal 0, PullEvent.count
  end

  test "authenticated pull history records the tag for a tag reference and none for a digest reference" do
    put_manifest_ref("v1")
    digest = response.headers["Docker-Content-Digest"]

    get "/v2/#{@repo_name}/manifests/v1", headers: basic_auth_for
    assert_response 200
    get "/v2/#{@repo_name}/manifests/#{digest}", headers: basic_auth_for
    assert_response 200

    assert_equal [ "v1", nil ], PullEvent.order(:id).pluck(:tag_name)
  end

  # --- RT-01: non-ASCII and invalid UTF-8 manifest payloads ---

  test "PUT /v2/:name/manifests/:reference stores and returns manifest with non-ASCII annotations verbatim" do
    payload = JSON.parse(@manifest_payload).merge(
      "mediaType" => "application/vnd.oci.image.manifest.v1+json",
      "annotations" => { "org.opencontainers.image.title" => "한국어 이미지" }
    ).to_json.b
    expected_digest = DigestCalculator.compute(payload)

    put "/v2/#{@repo_name}/manifests/v1.0.0",
        params: payload,
        headers: { "CONTENT_TYPE" => "application/vnd.oci.image.manifest.v1+json" }.merge(basic_auth_for)

    assert_response 201
    put_digest = response.headers["Docker-Content-Digest"]
    assert_equal expected_digest, put_digest

    get "/v2/#{@repo_name}/manifests/v1.0.0",
        headers: { "HTTP_ACCEPT" => "application/vnd.oci.image.manifest.v1+json" }

    assert_response 200
    assert_equal payload, response.body.b
    assert_equal put_digest, response.headers["Docker-Content-Digest"]
    assert_equal expected_digest, response.headers["Docker-Content-Digest"]
  end

  test "PUT /v2/:name/manifests/:reference rejects invalid UTF-8 bytes with 400 MANIFEST_INVALID" do
    invalid_payload = JSON.parse(@manifest_payload).merge(
      "mediaType" => "application/vnd.oci.image.manifest.v1+json",
      "annotations" => { "org.opencontainers.image.title" => "__INVALID_UTF8__" }
    ).to_json.b.sub("__INVALID_UTF8__".b, "\xFF".b)

    assert_no_difference "Manifest.count" do
      put "/v2/#{@repo_name}/manifests/v1.0.0",
          params: invalid_payload,
          headers: { "CONTENT_TYPE" => "application/vnd.oci.image.manifest.v1+json" }.merge(basic_auth_for)
    end

    assert_response 400
    assert_equal "MANIFEST_INVALID", JSON.parse(response.body)["errors"][0]["code"]
  end

  private

  def add_pull_event(manifest)
    PullEvent.create!(manifest: manifest, repository: manifest.repository, tag_name: "one", occurred_at: Time.current)
  end

  def pull_event_delete_statements
    statements = []
    subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
      statements << payload[:sql] if payload[:sql].match?(/\ADELETE FROM "pull_events"/i)
    end
    yield
    statements
  ensure
    ActiveSupport::Notifications.unsubscribe(subscriber)
  end

  def manifest_update_statements
    statements = []
    subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
      statements << payload[:sql] if payload[:sql].match?(/\AUPDATE "manifests"/i)
    end
    yield
    statements
  ensure
    ActiveSupport::Notifications.unsubscribe(subscriber)
  end

  def put_manifest_ref(reference)
    put "/v2/#{@repo_name}/manifests/#{reference}",
        params: @manifest_payload,
        headers: { "CONTENT_TYPE" => "application/vnd.docker.distribution.manifest.v2+json" }.merge(basic_auth_for)
  end

  def put_manifest(name, auth)
    put "/v2/#{name}/manifests/v1",
        params: @manifest_payload,
        headers: { "CONTENT_TYPE" => "application/vnd.docker.distribution.manifest.v2+json" }.merge(auth)
  end
end
