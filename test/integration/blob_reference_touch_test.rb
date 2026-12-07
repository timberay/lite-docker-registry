require "test_helper"

# G5 — blob access (HEAD/GET, cross-repo mount, monolithic upload, chunked
# finalize) must bump the blob's updated_at; HEAD/GET and mount do so at most once
# per Blob::ACCESS_REFRESH_INTERVAL. The orphaned-blob GC keys its grace
# window on updated_at, so touching a blob on access keeps a long-lived but
# briefly-unreferenced blob alive long enough for the in-flight push that is
# about to reference it (closes the upload-vs-GC race).
class BlobReferenceTouchTest < ActionDispatch::IntegrationTest
  def setup
    @storage_dir = Dir.mktmpdir
    @original_storage_path = Rails.configuration.storage_path
    Rails.configuration.storage_path = @storage_dir
    @blob_store = BlobStore.new(@storage_dir)

    @content = SecureRandom.random_bytes(256)
    @digest  = DigestCalculator.compute(@content)
    @blob_store.put(@digest, StringIO.new(@content))

    @auth = basic_auth_for(pat_raw: TONNY_CLI_RAW, email: "tonny@timberay.com")
  end

  def teardown
    Rails.configuration.storage_path = @original_storage_path
    FileUtils.rm_rf(@storage_dir)
  end

  def stale_blob(references_count: 0)
    Blob.create!(digest: @digest, size: @content.bytesize,
                 references_count: references_count, updated_at: 2.hours.ago)
  end

  test "HEAD blob bumps the blob's updated_at" do
    repo = Repository.create!(name: "touch-head-#{SecureRandom.hex(4)}", owner_identity: identities(:tonny_google))
    blob = stale_blob

    head "/v2/#{repo.name}/blobs/#{@digest}", headers: @auth
    assert_response :ok

    assert_operator blob.reload.updated_at, :>, 1.minute.ago,
                    "HEAD blob must touch updated_at (GC re-reference grace)"
  end

  test "GET blob bumps the blob's updated_at" do
    repo = Repository.create!(name: "touch-get-#{SecureRandom.hex(4)}", owner_identity: identities(:tonny_google))
    blob = stale_blob

    get "/v2/#{repo.name}/blobs/#{@digest}", headers: @auth
    assert_response :ok

    assert_operator blob.reload.updated_at, :>, 1.minute.ago,
                    "GET blob must touch updated_at (GC re-reference grace)"
  end

  test "cross-repo blob mount bumps the blob's updated_at" do
    source = Repository.create!(name: "touch-src-#{SecureRandom.hex(4)}", owner_identity: identities(:tonny_google))
    blob = stale_blob(references_count: 1)
    manifest = source.manifests.create!(
      digest: "sha256:touch-mount-#{SecureRandom.hex(8)}",
      media_type: "application/vnd.docker.distribution.manifest.v2+json",
      payload: "{}", size: 2
    )
    Layer.create!(manifest: manifest, blob: blob, position: 0)

    dst = "touch-mount-dst-#{SecureRandom.hex(4)}"
    post "/v2/#{dst}/blobs/uploads?mount=#{@digest}&from=#{source.name}", headers: @auth
    assert_response 201

    assert_operator blob.reload.updated_at, :>, 1.minute.ago,
                    "honored mount must touch updated_at (GC re-reference grace)"
  end

  # Ordinary access (GET, HEAD, honored mount) writes updated_at at most once
  # per Blob::ACCESS_REFRESH_INTERVAL; exactly the interval old is due.
  NOW = Time.utc(2026, 12, 8, 12, 0, 0)

  def access_blob(kind, repo, source)
    case kind
    when :get then get "/v2/#{repo.name}/blobs/#{@digest}", headers: @auth
    when :head then head "/v2/#{repo.name}/blobs/#{@digest}", headers: @auth
    when :mount
      post "/v2/#{repo.name}-dst/blobs/uploads?mount=#{@digest}&from=#{source.name}", headers: @auth
      assert_response 201
      return
    end
    assert_response :ok
  end

  def gated_blob(age)
    repo = Repository.create!(name: "touch-gate-#{SecureRandom.hex(4)}", owner_identity: identities(:tonny_google))
    blob = Blob.create!(digest: @digest, size: @content.bytesize, references_count: 1, updated_at: NOW - age)
    manifest = repo.manifests.create!(
      digest: "sha256:touch-gate-#{SecureRandom.hex(8)}",
      media_type: "application/vnd.docker.distribution.manifest.v2+json",
      payload: "{}", size: 2
    )
    Layer.create!(manifest: manifest, blob: blob, position: 0)
    [ repo, blob ]
  end

  # UPDATE statements that write the blobs table during the block.
  def blob_writes
    count = 0
    subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
      count += 1 if payload[:sql].start_with?("UPDATE") && payload[:sql].include?('"blobs"')
    end
    yield
    count
  ensure
    ActiveSupport::Notifications.unsubscribe(subscriber)
  end

  %i[get head mount].each do |kind|
    test "#{kind} on a blob accessed within five minutes does not write updated_at" do
      travel_to NOW do
        repo, blob = gated_blob(4.minutes)

        assert_equal 0, blob_writes { access_blob(kind, repo, repo) }
        assert_equal NOW - 4.minutes, blob.reload.updated_at
      end
    end

    test "#{kind} on a blob last written exactly five minutes ago writes updated_at once" do
      travel_to NOW do
        repo, blob = gated_blob(5.minutes)

        assert_equal 1, blob_writes { access_blob(kind, repo, repo) }
        assert_equal NOW, blob.reload.updated_at
      end
    end

    test "repeated #{kind} within one interval writes updated_at once" do
      travel_to NOW do
        repo, blob = gated_blob(2.hours)

        writes = blob_writes { 3.times { access_blob(kind, repo, repo) } }

        assert_equal 1, writes
        assert_equal NOW, blob.reload.updated_at
      end
    end
  end

  test "re-finalization inside the access interval still refreshes updated_at" do
    travel_to NOW do
      repo, blob = gated_blob(1.minute)
      access_blob(:get, repo, repo)
      assert_equal NOW - 1.minute, blob.reload.updated_at

      monolithic_upload(new_repo_name, @content)

      assert_response 201
      assert_equal NOW, blob.reload.updated_at
    end
  end

  # Re-confirming a blob that already exists (a client re-pushing, or losing
  # the first-create race) must succeed, keep the stored bytes and the row's
  # size/references_count, and refresh updated_at unconditionally so the GC
  # grace window restarts — even when the last touch was only minutes ago.
  def recent_blob(references_count: 3)
    Blob.create!(digest: @digest, size: @content.bytesize,
                 references_count: references_count, updated_at: 2.minutes.ago)
  end

  def new_repo_name
    "reconfirm-#{SecureRandom.hex(4)}"
  end

  def monolithic_upload(repo_name, body)
    post "/v2/#{repo_name}/blobs/uploads?digest=#{@digest}",
         params: body,
         headers: { "CONTENT_TYPE" => "application/octet-stream" }.merge(@auth)
  end

  def chunked_upload(repo_name, body)
    post "/v2/#{repo_name}/blobs/uploads", headers: @auth
    assert_response 202
    uuid = response.headers["Docker-Upload-UUID"]
    patch "/v2/#{repo_name}/blobs/uploads/#{uuid}",
          params: body,
          headers: { "CONTENT_TYPE" => "application/octet-stream" }.merge(@auth)
    assert_response 202
    put "/v2/#{repo_name}/blobs/uploads/#{uuid}?digest=#{@digest}", headers: @auth
  end

  def assert_reconfirmed(blob, before)
    assert_response 201
    assert_equal @digest, response.headers["Docker-Content-Digest"]
    blob.reload
    assert_operator blob.updated_at, :>, before, "re-confirm must refresh updated_at (GC grace)"
    assert_equal @content.bytesize, blob.size
    assert_equal 3, blob.references_count
    assert_equal 1, Blob.where(digest: @digest).count
    assert_equal @content.b, File.binread(@blob_store.path_for(@digest))
  end

  def assert_untouched(blob, before)
    assert_response 400
    assert_equal "DIGEST_INVALID", JSON.parse(response.body)["errors"][0]["code"]
    blob.reload
    assert_equal before, blob.updated_at
    assert_equal 3, blob.references_count
    assert_equal @content.b, File.binread(@blob_store.path_for(@digest))
  end

  # Makes the first Blob.find_by miss, as if the winner row was inserted
  # between the lookup and the create (first-create race).
  def with_first_blob_lookup_missing
    calls = 0
    Blob.define_singleton_method(:find_by) do |*args, **kwargs|
      calls += 1
      calls == 1 ? nil : super(*args, **kwargs)
    end
    yield
  ensure
    Blob.singleton_class.send(:remove_method, :find_by)
  end

  test "monolithic re-upload of an existing blob returns 201 and refreshes updated_at" do
    blob = recent_blob
    before = blob.updated_at

    monolithic_upload(new_repo_name, @content)

    assert_reconfirmed(blob, before)
  end

  test "chunked re-upload of an existing blob returns 201 and refreshes updated_at" do
    blob = recent_blob
    before = blob.updated_at

    chunked_upload(new_repo_name, @content)

    assert_reconfirmed(blob, before)
  end

  test "monolithic re-upload with mismatched bytes keeps the existing file and grace" do
    blob = recent_blob
    before = blob.updated_at

    monolithic_upload(new_repo_name, "tampered bytes")

    assert_untouched(blob, before)
  end

  test "chunked re-upload with mismatched bytes keeps the existing file and grace" do
    blob = recent_blob
    before = blob.updated_at

    chunked_upload(new_repo_name, "tampered bytes")

    assert_untouched(blob, before)
  end

  test "first-create race lost on the model uniqueness check converges on the winner row" do
    blob = recent_blob
    before = blob.updated_at

    with_first_blob_lookup_missing { monolithic_upload(new_repo_name, @content) }

    assert_reconfirmed(blob, before)
  end

  test "first-create race lost on the DB unique index converges on the winner row" do
    blob = recent_blob
    before = blob.updated_at

    Blob.define_singleton_method(:create!) { |*, **| raise ActiveRecord::RecordNotUnique, "race" }
    begin
      with_first_blob_lookup_missing { chunked_upload(new_repo_name, @content) }
    ensure
      Blob.singleton_class.send(:remove_method, :create!)
    end

    assert_reconfirmed(blob, before)
  end
end
