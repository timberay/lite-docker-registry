require "test_helper"

class V2::BlobsControllerTest < ActionDispatch::IntegrationTest
  setup do
    @storage_dir = Dir.mktmpdir
    Rails.configuration.storage_path = @storage_dir

    @blob_store = BlobStore.new(@storage_dir)
    @repo_name = "test-repo"
    @content = "blob content data"
    @digest = DigestCalculator.compute(@content)

    Repository.create!(name: @repo_name, owner_identity: identities(:tonny_google))
    Blob.create!(digest: @digest, size: @content.bytesize)
    @blob_store.put(@digest, StringIO.new(@content))
  end

  teardown do
    FileUtils.rm_rf(@storage_dir)
  end

  test "GET /v2/:name/blobs/:digest returns blob content" do
    get "/v2/#{@repo_name}/blobs/#{@digest}"
    assert_response 200
    assert_equal @digest, response.headers["Docker-Content-Digest"]
    assert_equal @content.bytesize.to_s, response.headers["Content-Length"]
  end

  test "GET /v2/:name/blobs/:digest returns 404 for unknown digest" do
    # 64 hex chars — well-formed sha256 digest that just doesn't exist
    get "/v2/#{@repo_name}/blobs/sha256:#{"a" * 64}"
    assert_response 404
    assert_equal "BLOB_UNKNOWN", JSON.parse(response.body)["errors"][0]["code"]
  end

  test "GET /v2/:name/blobs/:digest returns 400 DIGEST_INVALID for malformed digest (short hash)" do
    get "/v2/#{@repo_name}/blobs/sha256:notreallyahash"
    assert_response 400
    assert_equal "DIGEST_INVALID", JSON.parse(response.body)["errors"][0]["code"]
  end

  test "GET /v2/:name/blobs/:digest returns 400 DIGEST_INVALID when missing algorithm" do
    get "/v2/#{@repo_name}/blobs/#{"a" * 64}"
    assert_response 400
    assert_equal "DIGEST_INVALID", JSON.parse(response.body)["errors"][0]["code"]
  end

  test "DELETE /v2/:name/blobs/:digest returns 400 DIGEST_INVALID for malformed digest" do
    delete "/v2/#{@repo_name}/blobs/sha256:notreallyahash", headers: basic_auth_for
    assert_response 400
    assert_equal "DIGEST_INVALID", JSON.parse(response.body)["errors"][0]["code"]
  end

  test "HEAD /v2/:name/blobs/:digest returns headers without body" do
    head "/v2/#{@repo_name}/blobs/#{@digest}"
    assert_response 200
    assert_equal @digest, response.headers["Docker-Content-Digest"]
    assert_empty response.body
  end

  test "DELETE /v2/:name/blobs/:digest deletes blob" do
    Blob.find_by!(digest: @digest).update_columns(updated_at: 2.hours.ago)

    delete "/v2/#{@repo_name}/blobs/#{@digest}", headers: basic_auth_for
    assert_response 202
    assert_nil Blob.find_by(digest: @digest)
    assert_equal false, @blob_store.exists?(@digest)
  end

  # ---------------------------------------------------------------------------
  # delete-auth.DA1: published-blob grace shared with garbage collection
  # ---------------------------------------------------------------------------

  test "DELETE an unreferenced blob inside the grace returns 409 DENIED and keeps it" do
    delete "/v2/#{@repo_name}/blobs/#{@digest}", headers: basic_auth_for

    assert_response 409
    error = JSON.parse(response.body)["errors"][0]
    assert_equal "DENIED", error["code"]
    assert_match(/1 hour/, error["message"])
    assert Blob.exists?(digest: @digest), "row must survive a grace-period rejection"
    assert_equal true, @blob_store.exists?(@digest), "file must survive a grace-period rejection"
  end

  test "DELETE a blob touched exactly one hour ago is refused" do
    travel_to Time.zone.local(2026, 12, 7, 12, 0, 0) do
      Blob.find_by!(digest: @digest).update_columns(updated_at: 1.hour.ago)

      delete "/v2/#{@repo_name}/blobs/#{@digest}", headers: basic_auth_for

      assert_response 409
      assert_equal "DENIED", JSON.parse(response.body)["errors"][0]["code"]
      assert Blob.exists?(digest: @digest)
      assert_equal true, @blob_store.exists?(@digest)
    end
  end

  test "DELETE a blob touched one hour and one second ago removes it" do
    travel_to Time.zone.local(2026, 12, 7, 12, 0, 0) do
      Blob.find_by!(digest: @digest).update_columns(updated_at: 1.hour.ago - 1.second)

      delete "/v2/#{@repo_name}/blobs/#{@digest}", headers: basic_auth_for

      assert_response 202
      assert_nil Blob.find_by(digest: @digest)
      assert_equal false, @blob_store.exists?(@digest)
    end
  end

  # Blob rows are global, so a caller allowed to delete in another repository
  # reaches the same blob through that repository's path.
  test "DELETE through another repository keeps a blob referenced elsewhere (BLOB_REFERENCED)" do
    blob = Blob.find_by!(digest: @digest)
    blob.update_columns(updated_at: 2.hours.ago)
    manifest = Repository.find_by!(name: @repo_name).manifests.create!(
      digest: "sha256:ref-#{SecureRandom.hex(8)}",
      media_type: "application/vnd.docker.distribution.manifest.v2+json",
      payload: "{}", size: 2
    )
    Layer.create!(manifest: manifest, blob: blob, position: 0)

    delete "/v2/#{other_repo.name}/blobs/#{@digest}", headers: basic_auth_for

    assert_response 409
    assert_equal "BLOB_REFERENCED", JSON.parse(response.body)["errors"][0]["code"]
    assert Blob.exists?(id: blob.id)
    assert_equal true, @blob_store.exists?(@digest)
  end

  test "DELETE through another repository keeps a blob inside the grace (DENIED)" do
    delete "/v2/#{other_repo.name}/blobs/#{@digest}", headers: basic_auth_for

    assert_response 409
    assert_equal "DENIED", JSON.parse(response.body)["errors"][0]["code"]
    assert Blob.exists?(digest: @digest)
    assert_equal true, @blob_store.exists?(@digest)
  end

  test "DELETE through another repository removes an old unreferenced blob" do
    Blob.find_by!(digest: @digest).update_columns(updated_at: 2.hours.ago)

    delete "/v2/#{other_repo.name}/blobs/#{@digest}", headers: basic_auth_for

    assert_response 202
    assert_nil Blob.find_by(digest: @digest)
    assert_equal false, @blob_store.exists?(@digest)
  end

  # A HEAD or mount that refreshes the blob after the delete request first
  # read the row must still count: the grace is judged on the current row.
  test "DELETE keeps a blob refreshed after the request first read it" do
    blob = Blob.find_by!(digest: @digest)
    blob.update_columns(updated_at: 2.hours.ago)

    original = Blob.instance_method(:referenced?)
    Blob.define_method(:referenced?) do
      Blob.where(id: id).update_all(updated_at: Time.current) # concurrent HEAD/mount
      original.bind_call(self)
    end
    begin
      delete "/v2/#{@repo_name}/blobs/#{@digest}", headers: basic_auth_for
    ensure
      Blob.define_method(:referenced?, original)
    end

    assert_response 409
    assert_equal "DENIED", JSON.parse(response.body)["errors"][0]["code"]
    assert Blob.exists?(id: blob.id), "row refreshed mid-request must survive"
    assert_equal true, @blob_store.exists?(@digest), "file refreshed mid-request must survive"
  end

  # ---------------------------------------------------------------------------
  # Stage 2: destroy authz
  # ---------------------------------------------------------------------------

  test "DELETE /v2/:name/blobs/:digest by non-owner returns 403" do
    owner_identity = identities(:tonny_google)
    repo = Repository.create!(
      name: "blob-del-authz-#{SecureRandom.hex(4)}",
      owner_identity: owner_identity
    )
    # Upload a blob first using tonny
    blob_content = "blob for authz test"
    digest = DigestCalculator.compute(blob_content)
    BlobStore.new(@storage_dir).put(digest, StringIO.new(blob_content))
    Blob.create!(digest: digest, size: blob_content.bytesize)

    delete "/v2/#{repo.name}/blobs/#{digest}",
           headers: basic_auth_for(pat_raw: CAROL_CLI_RAW, email: "carol@timberay.com")
    assert_response 403
    assert_equal "DENIED", JSON.parse(response.body)["errors"][0]["code"]
  end

  test "DELETE /v2/:name/blobs/:digest by owner returns 202" do
    owner_identity = identities(:tonny_google)
    repo = Repository.create!(
      name: "blob-del-owner-#{SecureRandom.hex(4)}",
      owner_identity: owner_identity
    )
    blob_content = "owner blob"
    digest = DigestCalculator.compute(blob_content)
    BlobStore.new(@storage_dir).put(digest, StringIO.new(blob_content))
    Blob.create!(digest: digest, size: blob_content.bytesize, updated_at: 2.hours.ago)

    delete "/v2/#{repo.name}/blobs/#{digest}", headers: basic_auth_for
    assert_response 202
  end

  private

  def other_repo
    @other_repo ||= Repository.create!(
      name: "blob-del-other-#{SecureRandom.hex(4)}",
      owner_identity: identities(:tonny_google)
    )
  end
end
