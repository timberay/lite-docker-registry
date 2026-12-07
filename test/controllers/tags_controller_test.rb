require "test_helper"

class TagsControllerTest < ActionDispatch::IntegrationTest
  include TagDeleteHelpers

  setup do
    @repo = Repository.create!(
      name: "example",
      owner_identity: identities(:tonny_google)
    )
    @manifest = @repo.manifests.create!(
      digest: "sha256:abc",
      media_type: "application/vnd.docker.distribution.manifest.v2+json",
      payload: "{}", size: 2
    )
    @tag = @repo.tags.create!(name: "v1.0.0", manifest: @manifest)
    post "/testing/sign_in", params: { user_id: users(:tonny).id }
  end

  test "GET /repositories/:name/tags/:name renders each layer digest with a click-to-copy affordance carrying the full digest" do
    blob = Blob.create!(digest: "sha256:1d1ddb624e47aabbccddeeff0011223344556677", size: 4096)
    Layer.create!(manifest: @manifest, blob: blob, position: 0)

    get "/repositories/#{@repo.name}/tags/#{@tag.name}"

    assert_response :success
    assert_equal 2, response.body.scan("data-clipboard-text-value=\"#{blob.digest}\"").size
    assert_equal 2, response.body.scan(%r{aria-label="Copy digest 1d1ddb624e47"}).size
  end

  test "DELETE /repositories/:name/tags/:name when tag is not protected deletes the tag and redirects" do
    delete "/repositories/#{@repo.name}/tags/#{@tag.name}"
    assert_redirected_to repository_path(@repo.name)
    assert_nil Tag.find_by(id: @tag.id)
  end

  test "DELETE /repositories/:name/tags/:name when tag is protected by semver policy does NOT delete the tag" do
    @repo.update!(tag_protection_policy: "semver")
    delete "/repositories/#{@repo.name}/tags/#{@tag.name}"
    assert @tag.reload.present?
  end

  test "DELETE /repositories/:name/tags/:name when tag is protected by semver policy redirects to the repository page with a flash error" do
    @repo.update!(tag_protection_policy: "semver")
    delete "/repositories/#{@repo.name}/tags/#{@tag.name}"
    assert_redirected_to repository_path(@repo.name)
    assert_includes flash[:alert], "protected"
    assert_includes flash[:alert], "semver"
  end

  test "DELETE /repositories/:name/tags/:name when tag is protected by semver policy does NOT record a tag_event" do
    @repo.update!(tag_protection_policy: "semver")
    assert_no_difference -> { TagEvent.count } do
      delete "/repositories/#{@repo.name}/tags/#{@tag.name}"
    end
  end

  test "DELETE /repositories/:name/tags/:name honors a custom regex changed after the request loaded the repository" do
    @repo.update!(tag_protection_policy: "custom_regex", tag_protection_pattern: "^keep-")

    assert_no_difference -> { TagEvent.count } do
      on_delete_authorization(-> { @repo.update!(tag_protection_pattern: '^v\d') }) do
        delete "/repositories/#{@repo.name}/tags/#{@tag.name}"
      end
    end

    assert_redirected_to repository_path(@repo.name)
    assert_includes flash[:alert], "protected"
    assert_includes flash[:alert], "custom_regex"
    assert Tag.exists?(@tag.id), "a tag protected before the check must survive"
  end

  test "DELETE /repositories/:name/tags/:name keeps a same-name tag recreated after the request loaded the tag" do
    other = @repo.manifests.create!(digest: "sha256:other", media_type: @manifest.media_type, payload: "{}", size: 2)
    recreated = nil
    replace = lambda do
      Tag.find(@tag.id).destroy!
      recreated = @repo.tags.create!(name: @tag.name, manifest: other)
    end

    assert_no_difference -> { TagEvent.count } do
      on_delete_authorization(replace) do
        delete "/repositories/#{@repo.name}/tags/#{@tag.name}"
      end
    end

    assert_response :not_found
    assert Tag.exists?(recreated.id), "a tag recreated under the same name must not be deleted"
  end

  test "DELETE /repositories/:name/tags/:name rolls back the audit row when the tag deletion fails, and a retry succeeds" do
    on_first_tag_destroy(raise_error: RuntimeError.new("injected failure after the audit row")) do
      assert_raises(RuntimeError) { delete "/repositories/#{@repo.name}/tags/#{@tag.name}" }
    end

    assert_equal 0, TagEvent.where(repository: @repo, tag_name: @tag.name).count, "no audit row without the delete"
    assert Tag.exists?(@tag.id)

    delete "/repositories/#{@repo.name}/tags/#{@tag.name}"

    assert_redirected_to repository_path(@repo.name)
    assert_not Tag.exists?(@tag.id)
    assert_equal 1, TagEvent.where(repository: @repo, tag_name: @tag.name, action: "delete").count
  end

  # --- Task 2.6: Web UI actor 실명화 ---

  test "authenticated destroy records TagEvent.actor = current_user.email" do
    repo = Repository.create!(name: "web-actor-test-repo", owner_identity: identities(:tonny_google))
    manifest = repo.manifests.create!(
      digest: "sha256:web-actor-#{SecureRandom.hex(4)}",
      media_type: "application/vnd.docker.distribution.manifest.v2+json",
      payload: "{}",
      size: 2
    )
    tag = repo.tags.create!(name: "web-v1", manifest: manifest)

    assert_difference -> { TagEvent.where(actor: "tonny@timberay.com", action: "delete").count }, +1 do
      delete "/repositories/#{repo.name}/tags/#{tag.name}"
    end
  end

  # ---------------------------------------------------------------------------
  # Stage 2: destroy authz + actor_identity_id
  # ---------------------------------------------------------------------------

  test "DELETE tag by non-owner/non-member redirects with alert" do
    owner_identity = identities(:tonny_google)
    repo = Repository.create!(
      name: "tags-authz-#{SecureRandom.hex(4)}",
      owner_identity: owner_identity,
      tag_protection_policy: "none"
    )
    manifest = repo.manifests.create!(
      digest: "sha256:#{SecureRandom.hex(32)}",
      media_type: "application/vnd.docker.distribution.manifest.v2+json",
      payload: "{}", size: 2
    )
    tag = manifest.tags.create!(repository: repo, name: "v1")

    # carol (non-admin, not owner) — overrides the setup sign-in
    post "/testing/sign_in", params: { user_id: users(:carol).id }
    delete "/repositories/#{repo.name}/tags/#{tag.name}"

    assert_redirected_to repository_path(repo.name)
    assert_match(/permission/, flash[:alert])
    assert Tag.exists?(id: tag.id), "tag should still exist"
  end

  test "DELETE tag by owner records actor_identity_id on TagEvent" do
    owner_identity = identities(:tonny_google)
    repo = Repository.create!(
      name: "tags-actid-#{SecureRandom.hex(4)}",
      owner_identity: owner_identity,
      tag_protection_policy: "none"
    )
    manifest = repo.manifests.create!(
      digest: "sha256:#{SecureRandom.hex(32)}",
      media_type: "application/vnd.docker.distribution.manifest.v2+json",
      payload: "{}", size: 2
    )
    tag = manifest.tags.create!(repository: repo, name: "v1")

    # setup already signed in as tonny (owner)
    delete "/repositories/#{repo.name}/tags/#{tag.name}"

    assert_redirected_to repository_path(repo.name)
    event = TagEvent.order(:occurred_at).last
    assert_equal identities(:tonny_google).id, event.actor_identity_id
  end

  # ---------------------------------------------------------------------------
  # UC-UI-008: GET /repositories/:repository_name/tags/:name/history
  # ---------------------------------------------------------------------------

  test "GET tag history returns 200 and lists all events (happy path)" do
    TagEvent.create!(
      repository: @repo, tag_name: @tag.name, action: "create",
      actor: "alice@example.com", new_digest: "sha256:abc",
      occurred_at: 2.hours.ago
    )
    TagEvent.create!(
      repository: @repo, tag_name: @tag.name, action: "update",
      actor: "bob@example.com", previous_digest: "sha256:abc",
      new_digest: "sha256:def", occurred_at: 1.hour.ago
    )

    get "/repositories/#{@repo.name}/tags/#{@tag.name}/history"

    assert_response :success
    assert_includes response.body, "create"
    assert_includes response.body, "update"
  end

  test "GET tag history orders events by occurred_at DESC" do
    # Use distinct 12-hex-char prefixes per event because the view truncates
    # digests via short_digest (first 12 chars after stripping "sha256:").
    # Each event uses a unique marker as its `new_digest` so we can locate
    # exactly one render position per event in the response body.
    older_marker  = "aaaaaaaaaaaa"
    middle_marker = "bbbbbbbbbbbb"
    newest_marker = "cccccccccccc"

    TagEvent.create!(
      repository: @repo, tag_name: @tag.name, action: "create",
      actor: "first@example.com",
      new_digest: "sha256:#{older_marker}1111",
      occurred_at: 3.days.ago
    )
    TagEvent.create!(
      repository: @repo, tag_name: @tag.name, action: "update",
      actor: "third@example.com",
      new_digest: "sha256:#{newest_marker}3333",
      occurred_at: 1.hour.ago
    )
    TagEvent.create!(
      repository: @repo, tag_name: @tag.name, action: "update",
      actor: "second@example.com",
      new_digest: "sha256:#{middle_marker}2222",
      occurred_at: 1.day.ago
    )

    get "/repositories/#{@repo.name}/tags/#{@tag.name}/history"

    assert_response :success
    positions = [ newest_marker, middle_marker, older_marker ].map { |m| response.body.index(m) }
    assert positions.all?, "expected all digest markers to appear: #{positions.inspect}"
    assert_equal positions.sort, positions,
      "events should render in occurred_at DESC (newest first); got positions #{positions.inspect}"
  end

  test "GET tag history with no events renders empty state gracefully" do
    assert_equal 0, TagEvent.where(repository: @repo, tag_name: @tag.name).count

    get "/repositories/#{@repo.name}/tags/#{@tag.name}/history"

    assert_response :success
    assert_includes response.body, "No history events"
  end

  test "GET tag history for unknown repository returns 404" do
    get "/repositories/no-such-repo/tags/#{@tag.name}/history"
    assert_response :not_found
  end

  test "GET tag history for unknown tag returns 404" do
    get "/repositories/#{@repo.name}/tags/no-such-tag/history"
    assert_response :not_found
  end

  test "GET tag history is accessible when signed out (no auth filter on :history)" do
    TagEvent.create!(
      repository: @repo, tag_name: @tag.name, action: "create",
      actor: "alice@example.com", new_digest: "sha256:abc",
      occurred_at: 1.hour.ago
    )

    # Drop the cookies/session set up by the setup block's sign-in.
    reset!

    get "/repositories/#{@repo.name}/tags/#{@tag.name}/history"

    assert_response :success
    assert_includes response.body, "create"
  end

  # B-21: tag history must paginate at 25 events per page.
  test "GET tag history paginates at 25 events per page" do
    30.times do |i|
      TagEvent.create!(
        repository: @repo, tag_name: @tag.name, action: "update",
        actor: "user#{i}@example.com",
        new_digest: "sha256:b21paginate#{i.to_s.rjust(2, '0')}aaaaaaaaaa",
        occurred_at: (30 - i).hours.ago
      )
    end

    # Page 1: should render 25 events.
    get "/repositories/#{@repo.name}/tags/#{@tag.name}/history"
    assert_response :success
    page1_actor_count = response.body.scan(/user\d+@example\.com/).uniq.size
    assert_equal 25, page1_actor_count,
      "page 1 should render exactly 25 distinct actors, got #{page1_actor_count}"

    # Pagination link to next page must be present on page 1.
    assert_match(/page=2/, response.body,
      "expected a Next/page=2 pagination link on page 1")

    # Page 2: should render the remaining 5 events.
    get "/repositories/#{@repo.name}/tags/#{@tag.name}/history", params: { page: 2 }
    assert_response :success
    page2_actor_count = response.body.scan(/user\d+@example\.com/).uniq.size
    assert_equal 5, page2_actor_count,
      "page 2 should render exactly 5 distinct actors, got #{page2_actor_count}"
  end

  # B-19: actor must be rendered in the history view for each event.
  test "GET tag history renders actor for user email, system import, and retention policy" do
    TagEvent.create!(
      repository: @repo, tag_name: @tag.name, action: "create",
      actor: "alice@example.com", new_digest: "sha256:b19user11111",
      occurred_at: 3.hours.ago
    )
    TagEvent.create!(
      repository: @repo, tag_name: @tag.name, action: "update",
      actor: "system:import", previous_digest: "sha256:b19user11111",
      new_digest: "sha256:b19import2222", occurred_at: 2.hours.ago
    )
    TagEvent.create!(
      repository: @repo, tag_name: @tag.name, action: "delete",
      actor: "retention-policy", previous_digest: "sha256:b19import2222",
      occurred_at: 1.hour.ago
    )

    get "/repositories/#{@repo.name}/tags/#{@tag.name}/history"

    assert_response :success
    assert_includes response.body, "alice@example.com",
      "expected user email actor to render"
    assert_includes response.body, "system: import",
      "expected system:import actor to render via display_actor"
    assert_includes response.body, "retention-policy",
      "expected retention-policy actor to render"
  end

  # ---------------------------------------------------------------------------
  # UC-UI-006: GET /repositories/:repository_name/tags/:name (Wave 6 — pin edges)
  # ---------------------------------------------------------------------------

  test "UC-UI-006 GET tag with zero layers renders without crash and shows Layers (0) header" do
    # @tag's @manifest from setup has no layers attached.
    assert_equal 0, @manifest.layers.count

    get "/repositories/#{@repo.name}/tags/#{@tag.name}"

    assert_response :success
    # Locked-in empty-state UI: header still rendered with parenthesized count "(0)".
    assert_match(/Layers \(0\)/, response.body)
  end

  test "UC-UI-006 GET tag with 50 layers renders all of them in :position order" do
    # DigestComponent renders the FIRST 12 hex chars after "sha256:" — so each
    # blob digest must differ within those leading 12 chars to be uniquely identifiable
    # in the response body.
    blobs = Array.new(50) do |i|
      prefix = i.to_s(16).rjust(12, "0") # 000000000000, 000000000001, ..., 000000000031
      Blob.create!(digest: "sha256:#{prefix}#{"a" * 52}", size: 1024 + i)
    end
    # Insert in REVERSE order to prove the controller sorts by position, not by id/created_at.
    49.downto(0) do |i|
      Layer.create!(manifest: @manifest, blob: blobs[i], position: i)
    end

    get "/repositories/#{@repo.name}/tags/#{@tag.name}"

    assert_response :success
    assert_match(/Layers \(50\)/, response.body)

    short_digests = blobs.map { |b| b.digest.delete_prefix("sha256:")[0, 12] }
    short_digests.each do |sd|
      assert_includes response.body, sd, "expected layer digest #{sd} to be rendered"
    end

    # Order: position 0 must appear before position 49 in the response body
    # (the desktop grid iterates @layers in ASC order, so first-occurrence index works).
    pos0_idx  = response.body.index(short_digests[0])
    pos49_idx = response.body.index(short_digests[49])
    assert pos0_idx, "position-0 digest should be rendered"
    assert pos49_idx, "position-49 digest should be rendered"
    assert pos0_idx < pos49_idx,
      "layers should render in position ASC order (pos 0 before pos 49)"
  end

  test "UC-UI-006 GET unknown tag for known repo returns 404" do
    get "/repositories/#{@repo.name}/tags/no-such-tag-xyz"
    assert_response :not_found
  end

  test "UC-UI-006 GET tag with special-char name (v1.0.0-rc.1) round-trips per route constraint" do
    # Route constraint allows /[a-zA-Z0-9._:-]+/ — exercise dots, hyphens, alphanumerics.
    special_tag = @repo.tags.create!(name: "v1.0.0-rc.1", manifest: @manifest)

    get "/repositories/#{@repo.name}/tags/#{special_tag.name}"

    assert_response :success
    # The h1 renders "<repo>:<tag>" — confirm the special-char tag round-tripped through routing intact.
    assert_includes response.body, "#{@repo.name}:v1.0.0-rc.1"
  end

  test "UC-UI-006 GET tag as anonymous (signed-out) renders successfully — Web UI does not gate by anonymous_pull_enabled" do
    # Drop the session set by the setup block. TagsController#show has zero auth filter.
    reset!

    get "/repositories/#{@repo.name}/tags/#{@tag.name}"

    assert_response :success
    # Confirm we got the actual page, not a redirect to OAuth.
    assert_includes response.body, "#{@repo.name}:#{@tag.name}"
  end

  test "UC-UI-006 GET tag as anonymous still renders even when anonymous_pull_enabled is false (Web UI is independent of V2 flag)" do
    # Pin behavior: the V2 anonymous_pull_enabled flag does NOT affect Web UI tag pages.
    Rails.configuration.x.registry.anonymous_pull_enabled = false
    reset!

    get "/repositories/#{@repo.name}/tags/#{@tag.name}"

    assert_response :success
    assert_includes response.body, "#{@repo.name}:#{@tag.name}"
  ensure
    Rails.configuration.x.registry.anonymous_pull_enabled = true
  end
end
