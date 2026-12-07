require "test_helper"

class V2::BlobUploadsControllerTest < ActionDispatch::IntegrationTest
  include RepositoryRaceHelpers
  include UploadCleanupHelpers

  setup do
    @storage_dir = Dir.mktmpdir
    Rails.configuration.storage_path = @storage_dir
    @repo_name = "test-repo"
  end

  teardown do
    FileUtils.rm_rf(@storage_dir)
  end

  test "POST /v2/:name/blobs/uploads returns 202 with Location and upload UUID" do
    post "/v2/#{@repo_name}/blobs/uploads", headers: basic_auth_for

    assert_response 202
    assert_match %r{/v2/#{@repo_name}/blobs/uploads/.+}, response.headers["Location"]
    assert response.headers["Docker-Upload-UUID"].present?
    assert_equal "0-0", response.headers["Range"]
  end

  test "POST /v2/:name/blobs/uploads creates repository if not exists" do
    post "/v2/#{@repo_name}/blobs/uploads", headers: basic_auth_for
    assert Repository.find_by(name: @repo_name).present?
  end

  test "POST /v2/:name/blobs/uploads?digest= stores blob in single request" do
    content = "monolithic blob data"
    digest = DigestCalculator.compute(content)

    post "/v2/#{@repo_name}/blobs/uploads?digest=#{digest}",
         params: content,
         headers: { "CONTENT_TYPE" => "application/octet-stream" }.merge(basic_auth_for)

    assert_response 201
    assert_equal digest, response.headers["Docker-Content-Digest"]
  end

  test "PATCH /v2/:name/blobs/uploads/:uuid appends data and returns updated range" do
    post "/v2/#{@repo_name}/blobs/uploads", headers: basic_auth_for
    uuid = response.headers["Docker-Upload-UUID"]

    patch "/v2/#{@repo_name}/blobs/uploads/#{uuid}",
          params: "chunk data",
          headers: { "CONTENT_TYPE" => "application/octet-stream" }.merge(basic_auth_for)

    assert_response 202
    assert_equal "0-9", response.headers["Range"]
    assert_equal uuid, response.headers["Docker-Upload-UUID"]
  end

  test "PUT /v2/:name/blobs/uploads/:uuid?digest= finalizes upload and creates blob record" do
    content = "final blob content"
    digest = DigestCalculator.compute(content)

    post "/v2/#{@repo_name}/blobs/uploads", headers: basic_auth_for
    uuid = response.headers["Docker-Upload-UUID"]

    patch "/v2/#{@repo_name}/blobs/uploads/#{uuid}",
          params: content,
          headers: { "CONTENT_TYPE" => "application/octet-stream" }.merge(basic_auth_for)

    put "/v2/#{@repo_name}/blobs/uploads/#{uuid}?digest=#{digest}", headers: basic_auth_for

    assert_response 201
    assert_equal digest, response.headers["Docker-Content-Digest"]
    assert Blob.find_by(digest: digest).present?
  end

  test "PUT /v2/:name/blobs/uploads/:uuid?digest= rejects wrong digest" do
    post "/v2/#{@repo_name}/blobs/uploads", headers: basic_auth_for
    uuid = response.headers["Docker-Upload-UUID"]

    patch "/v2/#{@repo_name}/blobs/uploads/#{uuid}",
          params: "some data",
          headers: { "CONTENT_TYPE" => "application/octet-stream" }.merge(basic_auth_for)

    put "/v2/#{@repo_name}/blobs/uploads/#{uuid}?digest=sha256:wrong", headers: basic_auth_for

    assert_response 400
    assert_equal "DIGEST_INVALID", JSON.parse(response.body)["errors"][0]["code"]
  end

  test "POST /v2/:name/blobs/uploads?mount=&from= mounts existing blob from another repo" do
    content = "shared layer"
    digest = DigestCalculator.compute(content)
    source = Repository.create!(name: "source-repo", owner_identity: identities(:tonny_google))
    blob = Blob.create!(digest: digest, size: content.bytesize, references_count: 1)
    # The source repo must actually reference the blob (manifest -> layer -> blob).
    manifest = source.manifests.create!(
      digest: "sha256:src-#{SecureRandom.hex(8)}",
      media_type: "application/vnd.docker.distribution.manifest.v2+json",
      payload: "{}", size: 2
    )
    Layer.create!(manifest: manifest, blob: blob, position: 0)
    BlobStore.new(@storage_dir).put(digest, StringIO.new(content))

    post "/v2/#{@repo_name}/blobs/uploads?mount=#{digest}&from=source-repo", headers: basic_auth_for

    assert_response 201
    assert_equal digest, response.headers["Docker-Content-Digest"]
    # Mount does NOT bump references_count; the manifest PUT that references the
    # blob is what counts it (avoids double-count / abandoned-mount leak).
    assert_equal 1, blob.reload.references_count
  end

  test "POST mount falls back to 202 when the from-repo does not reference the digest" do
    content = "unowned layer"
    digest = DigestCalculator.compute(content)
    # source-repo exists but has no manifest/layer referencing the blob.
    Repository.create!(name: "source-repo", owner_identity: identities(:tonny_google))
    blob = Blob.create!(digest: digest, size: content.bytesize, references_count: 0)
    BlobStore.new(@storage_dir).put(digest, StringIO.new(content))

    post "/v2/#{@repo_name}/blobs/uploads?mount=#{digest}&from=source-repo", headers: basic_auth_for

    assert_response 202
    assert response.headers["Docker-Upload-UUID"].present?
    assert_equal 0, blob.reload.references_count, "ref count must not move on a failed mount"
  end

  test "POST mount falls back to 202 when the from-repo does not exist" do
    content = "no source layer"
    digest = DigestCalculator.compute(content)
    blob = Blob.create!(digest: digest, size: content.bytesize, references_count: 0)
    BlobStore.new(@storage_dir).put(digest, StringIO.new(content))

    post "/v2/#{@repo_name}/blobs/uploads?mount=#{digest}&from=ghost-repo", headers: basic_auth_for

    assert_response 202
    assert_equal 0, blob.reload.references_count
  end

  test "POST /v2/:name/blobs/uploads?mount=&from= falls back to regular upload if blob not found" do
    post "/v2/#{@repo_name}/blobs/uploads?mount=sha256:nonexistent&from=other-repo", headers: basic_auth_for

    assert_response 202
    assert response.headers["Docker-Upload-UUID"].present?
  end

  test "GET /v2/:name/blobs/uploads/:uuid returns 204 with current Range and Docker-Upload-UUID" do
    post "/v2/#{@repo_name}/blobs/uploads", headers: basic_auth_for
    uuid = response.headers["Docker-Upload-UUID"]

    patch "/v2/#{@repo_name}/blobs/uploads/#{uuid}",
          params: "chunk data", # 10 bytes
          headers: { "CONTENT_TYPE" => "application/octet-stream" }.merge(basic_auth_for)

    get "/v2/#{@repo_name}/blobs/uploads/#{uuid}", headers: basic_auth_for

    assert_response 204
    assert_equal "0-9", response.headers["Range"]
    assert_equal uuid, response.headers["Docker-Upload-UUID"]
  end

  test "GET /v2/:name/blobs/uploads/:uuid returns 0-0 for upload with no bytes received" do
    post "/v2/#{@repo_name}/blobs/uploads", headers: basic_auth_for
    uuid = response.headers["Docker-Upload-UUID"]

    get "/v2/#{@repo_name}/blobs/uploads/#{uuid}", headers: basic_auth_for

    assert_response 204
    assert_equal "0-0", response.headers["Range"]
    assert_equal uuid, response.headers["Docker-Upload-UUID"]
  end

  test "GET /v2/:name/blobs/uploads/:uuid returns 404 BLOB_UPLOAD_UNKNOWN for missing upload" do
    Repository.create!(name: @repo_name, owner_identity: identities(:tonny_google))
    get "/v2/#{@repo_name}/blobs/uploads/does-not-exist", headers: basic_auth_for
    assert_response 404
    assert_equal "BLOB_UPLOAD_UNKNOWN", JSON.parse(response.body)["errors"][0]["code"]
  end

  test "DELETE /v2/:name/blobs/uploads/:uuid cancels upload" do
    post "/v2/#{@repo_name}/blobs/uploads", headers: basic_auth_for
    uuid = response.headers["Docker-Upload-UUID"]

    delete "/v2/#{@repo_name}/blobs/uploads/#{uuid}", headers: basic_auth_for
    assert_response 204
    assert_nil BlobUpload.find_by(uuid: uuid)
  end

  # ---------------------------------------------------------------------------
  # Stage 2: first-pusher-owner + write authz
  # ---------------------------------------------------------------------------

  test "POST /v2/:name/blobs/uploads creates repo with current_user as owner" do
    repo_name = "fp-owner-#{SecureRandom.hex(4)}"
    refute Repository.exists?(name: repo_name)

    post "/v2/#{repo_name}/blobs/uploads", headers: basic_auth_for
    assert_response 202

    repo = Repository.find_by!(name: repo_name)
    assert_equal identities(:tonny_google).id, repo.owner_identity_id
  end

  test "POST /v2/:name/blobs/uploads by non-member of existing repo returns 403" do
    owner_identity = identities(:tonny_google)
    repo = Repository.create!(
      name: "fp-nonmember-#{SecureRandom.hex(4)}",
      owner_identity: owner_identity
    )

    post "/v2/#{repo.name}/blobs/uploads",
         headers: basic_auth_for(pat_raw: CAROL_CLI_RAW, email: "carol@timberay.com")
    assert_response 403
    assert_equal "DENIED", JSON.parse(response.body)["errors"][0]["code"]
  end

  test "POST /v2/:name/blobs/uploads by writer member of existing repo returns 202" do
    owner_identity = identities(:tonny_google)
    repo = Repository.create!(
      name: "fp-writer-#{SecureRandom.hex(4)}",
      owner_identity: owner_identity
    )
    RepositoryMember.create!(
      repository: repo,
      identity: identities(:carol_google),
      role: "writer"
    )

    post "/v2/#{repo.name}/blobs/uploads",
         headers: basic_auth_for(pat_raw: CAROL_CLI_RAW, email: "carol@timberay.com")
    assert_response 202
  end

  # ---------------------------------------------------------------------------
  # P1: upload UUIDs must be repo-scoped, and chunk/finalize/cancel must be
  # write-authorized (parity with `create`).
  # ---------------------------------------------------------------------------

  test "an upload UUID cannot be driven under a different repository path" do
    # Upload session is created under repo-a (owned by tonny).
    post "/v2/repo-a/blobs/uploads", headers: basic_auth_for
    uuid = response.headers["Docker-Upload-UUID"]

    # repo-b exists and is also owned by tonny (so write authz passes), but the
    # upload does not belong to it: the lookup must be scoped per-repository.
    Repository.create!(name: "repo-b", owner_identity: identities(:tonny_google))

    patch "/v2/repo-b/blobs/uploads/#{uuid}",
          params: "x",
          headers: { "CONTENT_TYPE" => "application/octet-stream" }.merge(basic_auth_for)
    assert_response 404
    assert_equal "BLOB_UPLOAD_UNKNOWN", JSON.parse(response.body)["errors"][0]["code"]

    delete "/v2/repo-b/blobs/uploads/#{uuid}", headers: basic_auth_for
    assert_response 404
    assert_equal "BLOB_UPLOAD_UNKNOWN", JSON.parse(response.body)["errors"][0]["code"]
  end

  test "PATCH/PUT/DELETE on an upload by a non-writer returns 403" do
    owner_identity = identities(:tonny_google)
    repo = Repository.create!(
      name: "authz-upload-#{SecureRandom.hex(4)}",
      owner_identity: owner_identity
    )
    upload = repo.blob_uploads.create!(uuid: SecureRandom.uuid)
    BlobStore.new(@storage_dir).create_upload(upload.uuid)

    non_member = basic_auth_for(pat_raw: CAROL_CLI_RAW, email: "carol@timberay.com")

    patch "/v2/#{repo.name}/blobs/uploads/#{upload.uuid}",
          params: "x",
          headers: { "CONTENT_TYPE" => "application/octet-stream" }.merge(non_member)
    assert_response 403

    put "/v2/#{repo.name}/blobs/uploads/#{upload.uuid}?digest=sha256:#{'a' * 64}",
        headers: non_member
    assert_response 403

    delete "/v2/#{repo.name}/blobs/uploads/#{upload.uuid}", headers: non_member
    assert_response 403
  end

  test "create still authorizes write after a find_or_create race (RecordNotUnique)" do
    repo = Repository.create!(
      name: "race-repo-#{SecureRandom.hex(4)}",
      owner_identity: identities(:tonny_google)
    )

    # Simulate losing the create race: the lookup misses and the insert hits
    # the unique index even though the repo already exists and is owned by
    # someone else.
    miss_first_find_by do
      raise_on_create(ActiveRecord::RecordNotUnique.new("race")) do
        post "/v2/#{repo.name}/blobs/uploads",
             headers: basic_auth_for(pat_raw: CAROL_CLI_RAW, email: "carol@timberay.com")
      end
    end

    assert_response 403
    assert_equal "DENIED", JSON.parse(response.body)["errors"][0]["code"]
  end

  # write-path.R2b — first-write race on the blob-upload start entry point.
  # docker pushes layers in parallel, so the same pusher commonly races itself
  # on a brand-new repository.
  test "create succeeds for the same pusher after losing the first-write race on model uniqueness" do
    name = "race-#{SecureRandom.hex(4)}"
    Repository.create!(name: name, owner_identity: identities(:tonny_google))

    miss_first_find_by { post "/v2/#{name}/blobs/uploads", headers: basic_auth_for }

    assert_response 202
    assert_equal 1, Repository.where(name: name).count
    assert_equal identities(:tonny_google).id, Repository.find_by!(name: name).owner_identity_id
  end

  test "create succeeds for the same pusher after losing the first-write race on the unique index" do
    name = "race-#{SecureRandom.hex(4)}"
    Repository.create!(name: name, owner_identity: identities(:tonny_google))

    miss_first_find_by do
      raise_on_create(ActiveRecord::RecordNotUnique.new("race")) do
        post "/v2/#{name}/blobs/uploads", headers: basic_auth_for
      end
    end

    assert_response 202
    assert_equal 1, Repository.where(name: name).count
  end

  test "create lets a writer member through after the race and keeps the winner as owner" do
    name = "race-#{SecureRandom.hex(4)}"
    winner = Repository.create!(name: name, owner_identity: identities(:carol_google))
    RepositoryMember.create!(repository: winner, identity: identities(:tonny_google), role: "writer")

    miss_first_find_by { post "/v2/#{name}/blobs/uploads", headers: basic_auth_for }

    assert_response 202
    assert_equal identities(:carol_google).id, winner.reload.owner_identity_id
  end

  test "create denies a non-member who loses the race on model uniqueness and keeps the owner" do
    name = "race-#{SecureRandom.hex(4)}"
    winner = Repository.create!(name: name, owner_identity: identities(:tonny_google))

    miss_first_find_by do
      post "/v2/#{name}/blobs/uploads",
           headers: basic_auth_for(pat_raw: CAROL_CLI_RAW, email: "carol@timberay.com")
    end

    assert_response 403
    assert_equal "DENIED", JSON.parse(response.body)["errors"][0]["code"]
    assert_equal identities(:tonny_google).id, winner.reload.owner_identity_id
  end

  test "create propagates a repository validation failure that is not only name :taken" do
    name = "race-#{SecureRandom.hex(4)}"
    record = Repository.new(name: name)
    record.errors.add(:name, :taken)
    record.errors.add(:owner_identity, :blank)

    raise_on_create(ActiveRecord::RecordInvalid.new(record)) do
      post "/v2/#{name}/blobs/uploads", headers: basic_auth_for
    end

    assert_response 422
    assert_not Repository.exists?(name: name)
  end

  # --- R3: an upload session reclaimed between the row lookup and file I/O ---

  def start_upload
    post "/v2/#{@repo_name}/blobs/uploads", headers: basic_auth_for
    assert_response 202
    response.headers["Docker-Upload-UUID"]
  end

  def session_dir(uuid)
    File.join(@storage_dir, "uploads", uuid)
  end

  # Ages the session past BlobStore::UPLOAD_TTL and runs the real cleanup job.
  def expire_and_clean_up(uuid)
    stale = 25.hours.ago.to_time
    File.write(File.join(session_dir(uuid), "startedat"), stale.iso8601)
    data = File.join(session_dir(uuid), "data")
    File.utime(stale, stale, data) if File.exist?(data)
    CleanupOrphanedBlobsJob.perform_now
  end

  # Runs `on_reach` with the upload uuid right before the controller's first
  # BlobStore#<method_name> call, i.e. after find_upload! has loaded the row.
  def intercept_blob_store(method_name, on_reach)
    original_new = BlobStore.method(:new)
    reached = false
    BlobStore.define_singleton_method(:new) do |*args|
      store = original_new.call(*args)
      store.define_singleton_method(method_name) do |uuid, *rest|
        unless reached
          reached = true
          on_reach.call(uuid)
        end
        super(uuid, *rest)
      end
      store
    end
    yield
    assert reached, "BlobStore##{method_name} was never called: the race seam was not reached"
  ensure
    BlobStore.singleton_class.send(:remove_method, :new)
  end

  def assert_blob_upload_unknown
    assert_response 404
    assert_equal "BLOB_UPLOAD_UNKNOWN", JSON.parse(response.body)["errors"][0]["code"]
  end

  test "PATCH returns 404 BLOB_UPLOAD_UNKNOWN when cleanup reclaims the session after the row lookup" do
    uuid = start_upload

    intercept_blob_store(:append_upload, ->(id) { expire_and_clean_up(id) }) do
      patch "/v2/#{@repo_name}/blobs/uploads/#{uuid}",
            params: "chunk",
            headers: { "CONTENT_TYPE" => "application/octet-stream" }.merge(basic_auth_for)
    end

    assert_blob_upload_unknown
    assert_not BlobUpload.exists?(uuid: uuid)
    assert_not Dir.exist?(session_dir(uuid))
  end

  test "PUT returns 404 BLOB_UPLOAD_UNKNOWN and stores no blob when cleanup reclaims the session after the row lookup" do
    uuid = start_upload
    digest = DigestCalculator.compute("")

    intercept_blob_store(:finalize_upload, ->(id) { expire_and_clean_up(id) }) do
      put "/v2/#{@repo_name}/blobs/uploads/#{uuid}?digest=#{digest}", headers: basic_auth_for
    end

    assert_blob_upload_unknown
    assert_not Blob.exists?(digest: digest)
    assert_not BlobStore.new(@storage_dir).exists?(digest)
  end

  test "PATCH completes normally when a cleanup run interleaves with a live session" do
    uuid = start_upload

    intercept_blob_store(:append_upload, ->(_id) { CleanupOrphanedBlobsJob.perform_now }) do
      patch "/v2/#{@repo_name}/blobs/uploads/#{uuid}",
            params: "chunk",
            headers: { "CONTENT_TYPE" => "application/octet-stream" }.merge(basic_auth_for)
    end

    assert_response 202
    assert_equal "0-4", response.headers["Range"]
  end

  test "every request on a reclaimed upload session returns 404 BLOB_UPLOAD_UNKNOWN" do
    uuid = start_upload
    expire_and_clean_up(uuid)
    url = "/v2/#{@repo_name}/blobs/uploads/#{uuid}"

    get url, headers: basic_auth_for
    assert_blob_upload_unknown

    patch url, params: "x", headers: { "CONTENT_TYPE" => "application/octet-stream" }.merge(basic_auth_for)
    assert_blob_upload_unknown

    put "#{url}?digest=#{DigestCalculator.compute("")}", headers: basic_auth_for
    assert_blob_upload_unknown

    delete url, headers: basic_auth_for
    assert_blob_upload_unknown
  end

  test "other file errors during PATCH are not turned into 404" do
    uuid = start_upload
    url = "/v2/#{@repo_name}/blobs/uploads/#{uuid}"
    headers = { "CONTENT_TYPE" => "application/octet-stream" }.merge(basic_auth_for)

    intercept_blob_store(:append_upload, ->(_id) { raise Errno::EACCES, "data" }) do
      assert_raises(Errno::EACCES) { patch url, params: "x", headers: headers }
    end

    # ENOENT while the session directory is still present is not a lost session.
    intercept_blob_store(:append_upload, ->(_id) { raise Errno::ENOENT, "data" }) do
      assert_raises(Errno::ENOENT) { patch url, params: "x", headers: headers }
    end
    assert Dir.exist?(session_dir(uuid))
  end

  # Pauses the cleanup's recursive delete of this session after it has removed
  # the data file but before the directory itself, and runs `request` there.
  def interleave_with_half_deleted_session(uuid, request)
    original_rm_r = FileUtils.method(:rm_r)
    reached = false
    FileUtils.define_singleton_method(:rm_r) do |path, **opts|
      if !reached && path.to_s.include?(uuid)
        reached = true
        data = File.join(path, "data")
        File.delete(data) if File.exist?(data)
        request.call
      end
      original_rm_r.call(path, **opts)
    end
    CleanupOrphanedBlobsJob.perform_now
    assert reached, "cleanup never deleted the session: the race seam was not reached"
  ensure
    # rm_r is FileUtils' own singleton method, so put the original back
    # rather than removing the override.
    FileUtils.define_singleton_method(:rm_r, original_rm_r) if original_rm_r
  end

  def start_aged_upload_with(content)
    uuid = start_upload
    patch "/v2/#{@repo_name}/blobs/uploads/#{uuid}",
          params: content,
          headers: { "CONTENT_TYPE" => "application/octet-stream" }.merge(basic_auth_for)
    assert_response 202
    stale = 25.hours.ago.to_time
    File.write(File.join(session_dir(uuid), "startedat"), stale.iso8601)
    File.utime(stale, stale, File.join(session_dir(uuid), "data"))
    uuid
  end

  test "PUT returns 404 when cleanup has removed the data file but not yet the session directory" do
    uuid = start_aged_upload_with("hello")
    digest = DigestCalculator.compute("hello")

    interleave_with_half_deleted_session(uuid, -> {
      put "/v2/#{@repo_name}/blobs/uploads/#{uuid}?digest=#{digest}", headers: basic_auth_for
    })

    assert_blob_upload_unknown
    assert_not Blob.exists?(digest: digest)
    assert_not Dir.exist?(session_dir(uuid))
    assert_not BlobUpload.exists?(uuid: uuid)
  end

  test "PATCH returns 404 when cleanup has removed the data file but not yet the session directory" do
    uuid = start_aged_upload_with("hello")

    interleave_with_half_deleted_session(uuid, -> {
      patch "/v2/#{@repo_name}/blobs/uploads/#{uuid}",
            params: "world",
            headers: { "CONTENT_TYPE" => "application/octet-stream" }.merge(basic_auth_for)
    })

    assert_blob_upload_unknown
    assert_not Dir.exist?(session_dir(uuid))
    assert_not BlobUpload.exists?(uuid: uuid)
  end

  # The cleanup judged the session stale, then this PATCH appended and sized
  # the chunk before the cleanup moved the directory away. The moved copy now
  # shows fresh activity, so the cleanup must put it back rather than drop a
  # chunk the client was told (202) was received.
  test "PATCH that lands between the cleanup's last check and its move keeps the chunk" do
    uuid = start_aged_upload_with("hello")
    original_rename = File.method(:rename)
    test = self
    reached = false
    File.define_singleton_method(:rename) do |from, to|
      if !reached && from.to_s == test.send(:session_dir, uuid)
        reached = true
        test.patch "/v2/#{test.instance_variable_get(:@repo_name)}/blobs/uploads/#{uuid}",
                   params: "world",
                   headers: { "CONTENT_TYPE" => "application/octet-stream" }.merge(test.send(:basic_auth_for))
      end
      original_rename.call(from, to)
    end

    CleanupOrphanedBlobsJob.perform_now

    assert reached, "cleanup never moved the session: the race seam was not reached"
    assert_response 202
    assert_equal "0-9", response.headers["Range"]
    assert_equal "helloworld", File.read(File.join(session_dir(uuid), "data"))
    assert_equal 10, BlobUpload.find_by!(uuid: uuid).byte_offset
  ensure
    File.define_singleton_method(:rename, original_rename) if original_rename
  end

  test "PATCH and PUT on a session the cleanup could only partly delete return 404 without a fresh data file" do
    uuid = start_aged_upload_with("hello")
    url = "/v2/#{@repo_name}/blobs/uploads/#{uuid}"

    fail_partial_session_delete { CleanupOrphanedBlobsJob.perform_now }

    patch url, params: "world", headers: { "CONTENT_TYPE" => "application/octet-stream" }.merge(basic_auth_for)
    assert_blob_upload_unknown

    put "#{url}?digest=#{DigestCalculator.compute("world")}", headers: basic_auth_for
    assert_blob_upload_unknown

    assert_not Dir.exist?(session_dir(uuid)), "no request recreated the live session"
  end
end
