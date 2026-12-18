require "test_helper"

# Regression lock-in: Critical Gap #3 (Stage 1 PR-2).
# Codifies already-implemented behavior from the Task 2.4 auth gate so future
# changes cannot silently re-open write paths or break anonymous pull.
#
# Scenario coverage vs. tech design §7.3:
#   1. GET /v2/ discovery                          — covered (challenges, DA6)
#   2. GET /v2/_catalog                            — covered
#   3. GET /v2/:name/tags/list                     — covered
#   4. GET /v2/:name/manifests/:ref (tag)          — covered
#   5. HEAD /v2/:name/manifests/:ref (digest)      — covered
#   6. GET /v2/:name/blobs/:digest                 — SKIPPED (see note below)
#   7. PUT /v2/:name/manifests/:ref                — covered
#   8. POST /v2/:name/blobs/uploads                — covered
#   9. DELETE /v2/:name/manifests/:ref             — covered
#  10. anonymous_pull_enabled=false gates pull     — covered
#  11. PullEvent remote_ip attribution             — covered (authenticated only, DA6)
#
# Scenario 6 is intentionally skipped: V2::BlobsController#show requires a real
# blob on disk (BlobStore#exists? is a filesystem check), Minitest 6.0.4 has no
# stub_any_instance, and the auth gate path for blobs/show is identical to
# manifests/show (same ANONYMOUS_PULL_ENDPOINTS entry). Skipping avoids cross-
# test filesystem side effects without sacrificing auth-gate coverage.
class AnonymousPullRegressionTest < ActionDispatch::IntegrationTest
  setup do
    Rails.configuration.x.registry.anonymous_pull_enabled = true
    @repo = Repository.create!(name: "anon-pull-regression-repo-#{SecureRandom.hex(4)}", owner_identity: identities(:tonny_google))
    @manifest = @repo.manifests.create!(
      digest: "sha256:#{SecureRandom.hex(32)}",
      media_type: "application/vnd.docker.distribution.manifest.v2+json",
      payload: "{}",
      size: 2
    )
    @tag = @repo.tags.create!(name: "anon-v1", manifest: @manifest)
  end

  # --- Anonymous pull: whitelisted GET/HEAD → 200 ---

  # The ping is not an anonymous read: Docker attaches stored credentials
  # only after it answers 401 with a challenge (delete-auth.DA6).
  test "GET /v2/ (discovery) 401 + Basic challenge without token" do
    get "/v2/"
    assert_response :unauthorized
    assert_match %r{\ABasic realm="[^"]+"}, response.headers["WWW-Authenticate"]
  end

  test "GET /v2/_catalog 200 without token" do
    get "/v2/_catalog"
    assert_response :ok
  end

  test "GET /v2/:name/tags/list 200 without token" do
    get "/v2/#{@repo.name}/tags/list"
    assert_response :ok
  end

  test "GET /v2/:name/manifests/:ref 200 without token (tag ref)" do
    get "/v2/#{@repo.name}/manifests/#{@tag.name}"
    assert_response :ok
    assert_equal @manifest.digest, response.headers["Docker-Content-Digest"]
  end

  test "HEAD /v2/:name/manifests/:ref 200 without token (digest ref)" do
    head "/v2/#{@repo.name}/manifests/#{@manifest.digest}"
    assert_response :ok
  end

  # --- Supplied credentials are judged except Basic with empty username and password (delete-auth.DA6) ---
  # Anonymous reads skip authentication only when the Authorization header is
  # absent or contains Basic credentials with both username and password empty.
  # All other headers are verified, including stale or invalid credentials.

  test "GET /v2/:name/manifests/:ref with invalid credentials 401 + Basic challenge" do
    get "/v2/#{@repo.name}/manifests/#{@tag.name}",
        headers: basic_auth_for(pat_raw: "oprk_bogus_token")
    assert_response :unauthorized
    assert_equal %(Basic realm="Registry"), response.headers["WWW-Authenticate"]
  end

  test "HEAD /v2/:name/manifests/:ref with a mismatched email 401" do
    head "/v2/#{@repo.name}/manifests/#{@manifest.digest}",
         headers: basic_auth_for(email: "someone-else@timberay.com")
    assert_response :unauthorized
  end

  test "GET /v2/_catalog with a malformed Authorization header 401" do
    get "/v2/_catalog", headers: { "Authorization" => "Basic not-base64!" }
    assert_response :unauthorized
  end

  test "GET /v2/:name/manifests/:ref with valid credentials authenticates the token" do
    pat = personal_access_tokens(:tonny_cli_active)
    pat.update_column(:last_used_at, nil)

    get "/v2/#{@repo.name}/manifests/#{@tag.name}", headers: basic_auth_for
    assert_response :ok
    assert_not_nil pat.reload.last_used_at
  end

  # --- Write paths require auth (401 + Basic challenge) ---

  test "PUT /v2/:name/manifests/:ref without token 401 + Basic challenge" do
    put "/v2/#{@repo.name}/manifests/newtag",
        params: "{}",
        headers: { "CONTENT_TYPE" => "application/vnd.docker.distribution.manifest.v2+json" }
    assert_response :unauthorized
    assert_match %r{\ABasic realm="[^"]+"}, response.headers["WWW-Authenticate"]
  end

  test "POST /v2/:name/blobs/uploads without token 401 + Basic challenge" do
    post "/v2/#{@repo.name}/blobs/uploads"
    assert_response :unauthorized
    assert_match %r{\ABasic realm="[^"]+"}, response.headers["WWW-Authenticate"]
  end

  test "DELETE /v2/:name/manifests/:ref without token 401" do
    delete "/v2/#{@repo.name}/manifests/#{@manifest.digest}"
    assert_response :unauthorized
    assert_match %r{\ABasic realm="[^"]+"}, response.headers["WWW-Authenticate"]
  end

  # --- Flag gating ---

  test "when anonymous_pull_enabled=false, GET manifests requires token" do
    Rails.configuration.x.registry.anonymous_pull_enabled = false
    get "/v2/#{@repo.name}/manifests/#{@tag.name}"
    assert_response :unauthorized
    assert_match %r{\ABasic realm="[^"]+"}, response.headers["WWW-Authenticate"]
  end

  # --- Pull event attribution (remote_ip column confirmed in schema) ---

  # delete-auth.DA6: only authenticated pulls leave a detail row.
  test "anonymous GET manifest records no PullEvent" do
    assert_no_difference -> { PullEvent.count } do
      get "/v2/#{@repo.name}/manifests/#{@tag.name}"
    end
    assert_response :ok
    assert_equal 1, @manifest.reload.pull_count
  end

  test "authenticated GET manifest records PullEvent with remote_ip" do
    assert_difference -> { PullEvent.count }, +1 do
      get "/v2/#{@repo.name}/manifests/#{@tag.name}",
          headers: basic_auth_for, env: { "REMOTE_ADDR" => "10.0.0.42" }
    end
    event = PullEvent.order(:occurred_at).last
    assert_equal "10.0.0.42", event.remote_ip
  end

  # --- Empty Basic credentials (RT-06) ---

  test "GET /v2/:name/manifests/:ref with empty Basic credentials matches anonymous aggregation" do
    path = "/v2/#{@repo.name}/manifests/#{@tag.name}"
    first_pull_at = Time.current.change(usec: 0)
    travel_to first_pull_at do
      assert_no_difference -> { PullEvent.count } do
        assert_difference -> { @manifest.reload.pull_count }, 1 do
          get path
          assert_response :ok
        end
      end
      assert_equal first_pull_at, @manifest.reload.last_pulled_at
    end

    second_pull_at = first_pull_at + 1.minute
    travel_to second_pull_at do
      assert_no_changes -> { PersonalAccessToken.order(:id).pluck(:last_used_at) } do
        assert_no_difference -> { PullEvent.count } do
          assert_difference -> { @manifest.reload.pull_count }, 1 do
            get path, headers: { "Authorization" => "Basic Og==" }
            assert_equal "Basic Og==", request.authorization
            assert_response :ok
            assert_nil controller.current_user
            assert_nil controller.current_pat
          end
        end
      end
      assert_equal second_pull_at, @manifest.reload.last_pulled_at
    end
  end

  test "GET /v2/:name/manifests/:ref with lowercase basic scheme 200" do
    get "/v2/#{@repo.name}/manifests/#{@tag.name}", headers: { "Authorization" => "basic Og==" }
    assert_response :ok
  end

  test "GET /v2/:name/manifests/:ref with uppercase BASIC scheme 200" do
    get "/v2/#{@repo.name}/manifests/#{@tag.name}", headers: { "Authorization" => "BASIC Og==" }
    assert_response :ok
  end

  test "HEAD /v2/:name/manifests/:ref with empty Basic credentials matches anonymous HEAD" do
    path = "/v2/#{@repo.name}/manifests/#{@manifest.digest}"
    @manifest.update!(pull_count: 1, last_pulled_at: 1.day.ago)

    [ {}, { "Authorization" => "Basic Og==" } ].each do |headers|
      assert_no_changes -> { PersonalAccessToken.order(:id).pluck(:last_used_at) } do
        assert_no_changes -> { @manifest.reload.last_pulled_at } do
          assert_no_difference [ -> { @manifest.reload.pull_count }, -> { PullEvent.count } ] do
            head path, headers: headers
            assert_equal headers["Authorization"], request.authorization if headers.present?
            assert_response :ok
            assert_nil controller.current_user
            assert_nil controller.current_pat
          end
        end
      end
    end
  end

  test "GET /v2/:name/tags/list with empty Basic credentials 200" do
    get "/v2/#{@repo.name}/tags/list", headers: { "Authorization" => "Basic Og==" }
    assert_response :ok
  end

  test "GET /v2/:name/manifests/:ref with two separator spaces 401" do
    get "/v2/#{@repo.name}/manifests/#{@tag.name}", headers: { "Authorization" => "Basic  Og==" }
    assert_equal "Basic  Og==", request.authorization
    assert_response :unauthorized
  end

  test "GET /v2/:name/manifests/:ref with tab separator 401" do
    get "/v2/#{@repo.name}/manifests/#{@tag.name}", headers: { "Authorization" => "Basic\tOg==" }
    assert_equal "Basic\tOg==", request.authorization
    assert_response :unauthorized
  end

  test "GET /v2/:name/manifests/:ref with trailing space 401" do
    get "/v2/#{@repo.name}/manifests/#{@tag.name}", headers: { "Authorization" => "Basic Og== " }
    assert_equal "Basic Og== ", request.authorization
    assert_response :unauthorized
  end

  test "GET /v2/:name/manifests/:ref with missing Base64 padding 401" do
    get "/v2/#{@repo.name}/manifests/#{@tag.name}", headers: { "Authorization" => "Basic Og" }
    assert_response :unauthorized
  end

  test "GET /v2/:name/manifests/:ref with invalid Base64 character 401" do
    get "/v2/#{@repo.name}/manifests/#{@tag.name}", headers: { "Authorization" => "Basic Og==!" }
    assert_response :unauthorized
  end

  test "GET /v2/:name/manifests/:ref with only password empty 401" do
    get "/v2/#{@repo.name}/manifests/#{@tag.name}", headers: { "Authorization" => "Basic dTo=" }
    assert_response :unauthorized
  end

  test "GET /v2/:name/manifests/:ref with only username empty 401" do
    get "/v2/#{@repo.name}/manifests/#{@tag.name}", headers: { "Authorization" => "Basic OnA=" }
    assert_response :unauthorized
  end

  test "GET /v2/:name/manifests/:ref with two decoded colons 401" do
    get "/v2/#{@repo.name}/manifests/#{@tag.name}", headers: { "Authorization" => "Basic Ojo=" }
    assert_response :unauthorized
  end

  test "GET /v2/ with empty Basic credentials 401 + Basic challenge" do
    get "/v2/", headers: { "Authorization" => "Basic Og==" }
    assert_response :unauthorized
    assert_match %r{\ABasic realm="[^"]+"}, response.headers["WWW-Authenticate"]
  end

  test "PUT /v2/:name/manifests/:ref with empty Basic credentials 401 + Basic challenge" do
    put "/v2/#{@repo.name}/manifests/newtag",
        params: "{}",
        headers: { "CONTENT_TYPE" => "application/vnd.docker.distribution.manifest.v2+json", "Authorization" => "Basic Og==" }
    assert_response :unauthorized
    assert_match %r{\ABasic realm="[^"]+"}, response.headers["WWW-Authenticate"]
  end

  test "when anonymous_pull_enabled=false, GET manifests with empty Basic credentials 401" do
    Rails.configuration.x.registry.anonymous_pull_enabled = false
    get "/v2/#{@repo.name}/manifests/#{@tag.name}", headers: { "Authorization" => "Basic Og==" }
    assert_response :unauthorized
  end

  test "GET /v2/:name/manifests/:ref with a revoked token 401" do
    get "/v2/#{@repo.name}/manifests/#{@tag.name}",
        headers: basic_auth_for(pat_raw: TONNY_REVOKED_RAW, email: "tonny@timberay.com")
    assert_response :unauthorized
  end

  test "GET /v2/:name/manifests/:ref with an expired token 401" do
    get "/v2/#{@repo.name}/manifests/#{@tag.name}",
        headers: basic_auth_for(pat_raw: TONNY_EXPIRED_RAW, email: "tonny@timberay.com")
    assert_response :unauthorized
  end

  test "GET /v2/:name/manifests/:ref with a mismatched email 401" do
    get "/v2/#{@repo.name}/manifests/#{@tag.name}",
        headers: basic_auth_for(pat_raw: TONNY_CLI_RAW, email: "someone-else@timberay.com")
    assert_response :unauthorized
  end

  test "GET /v2/:name/manifests/:ref with invalid credentials 401 after empty Basic credentials succeed" do
    path = "/v2/#{@repo.name}/manifests/#{@tag.name}"
    get path, headers: { "Authorization" => "Basic Og==" }
    assert_response :ok

    get path, headers: basic_auth_for(pat_raw: "oprk_bogus_token", email: "tonny@timberay.com")
    assert_response :unauthorized
  end
end
