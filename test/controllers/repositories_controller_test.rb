require "test_helper"

class RepositoriesControllerTest < ActionDispatch::IntegrationTest
  include AdminEmailHelpers

  setup do
    @repo = Repository.create!(name: "test-repo", description: "Test", maintainer: "Team A", owner_identity: identities(:tonny_google))
    @manifest = Manifest.create!(repository: @repo, digest: "sha256:abc", media_type: "application/vnd.docker.distribution.manifest.v2+json", payload: "{}", size: 100)
    @tag = Tag.create!(repository: @repo, manifest: @manifest, name: "v1.0.0")
  end

  test "GET / lists repositories" do
    get root_path
    assert_response 200
    assert_includes response.body, "test-repo"
  end

  test "GET / searches by name" do
    get root_path, params: { q: "test" }
    assert_includes response.body, "test-repo"
  end

  test "GET /repositories/:name shows repository details" do
    get repository_path("test-repo")
    assert_response 200
    assert_includes response.body, "v1.0.0"
  end

  test "PATCH /repositories/:name updates description" do
    post "/testing/sign_in", params: { user_id: users(:tonny).id }
    patch repository_path("test-repo"), params: { repository: { description: "Updated" } }
    assert_redirected_to repository_path("test-repo")
    assert_equal "Updated", @repo.reload.description
  end

  test "DELETE /repositories/:name destroys repository" do
    @repo.update!(owner_identity: identities(:tonny_google))
    post "/testing/sign_in", params: { user_id: users(:tonny).id }
    delete repository_path("test-repo")
    assert_redirected_to root_path
    assert_nil Repository.find_by(name: "test-repo")
  end

  test "DELETE repository is atomic: a destroy failure rolls back blob ref decrements" do
    repo = Repository.create!(name: "atomic-repo-#{SecureRandom.hex(4)}", owner_identity: identities(:tonny_google))
    manifest = Manifest.create!(repository: repo, digest: "sha256:#{"e" * 64}", media_type: "application/vnd.docker.distribution.manifest.v2+json", payload: "{}", size: 100)
    blob = Blob.create!(digest: "sha256:#{"f" * 64}", size: 10, references_count: 1)
    Layer.create!(manifest: manifest, blob: blob, position: 0)
    post "/testing/sign_in", params: { user_id: users(:tonny).id }

    Repository.class_eval do
      alias_method :__orig_destroy_bang_repo, :destroy!
      def destroy!
        raise "boom"
      end
    end
    begin
      delete repository_path(repo.name)
    rescue RuntimeError
      # rollback is the contract regardless of how the error surfaces
    ensure
      Repository.class_eval do
        alias_method :destroy!, :__orig_destroy_bang_repo
        remove_method :__orig_destroy_bang_repo
      end
    end

    assert Repository.exists?(id: repo.id), "repository must survive a rolled-back delete"
    assert_equal 1, blob.reload.references_count, "blob ref decrement must roll back"
  end

  test "DELETE repository uses the same number of SQL statements for 1 and 50 manifests" do
    repos = [ 1, 50 ].map do |manifest_count|
      repo = Repository.create!(name: "batch-delete-#{manifest_count}", owner_identity: identities(:tonny_google))
      blobs = Array.new(10) do
        Blob.create!(digest: "sha256:#{SecureRandom.hex(32)}", size: 10, references_count: manifest_count)
      end

      manifest_count.times do |index|
        manifest = Manifest.create!(repository: repo, digest: "sha256:#{SecureRandom.hex(32)}",
          media_type: "application/vnd.docker.distribution.manifest.v2+json", payload: "{}", size: 100)
        Tag.create!(repository: repo, manifest: manifest, name: "v#{index}")
        blobs.each_with_index do |blob, position|
          Layer.create!(manifest: manifest, blob: blob, position: position)
        end
      end
      repo
    end

    post "/testing/sign_in", params: { user_id: users(:tonny).id }
    counts = repos.map do |repo|
      ActiveRecord::Base.clear_query_caches_for_current_thread
      count = 0
      subscriber = lambda do |*args|
        payload = args.last
        count += 1 unless payload[:cached] || %w[SCHEMA TRANSACTION].include?(payload[:name])
      end
      ActiveSupport::Notifications.subscribed(subscriber, "sql.active_record") do
        delete repository_path(repo.name)
      end

      assert_redirected_to root_path
      assert_equal "Repository '#{repo.name}' deleted.", flash[:notice]
      refute Repository.exists?(id: repo.id)
      assert_operator count, :>, 0
      count
    end

    assert_equal counts.first, counts.last, "SQL statement counts: 1 manifest = #{counts.first}, 50 manifests = #{counts.last}"
  end

  test "DELETE repository decrements repeated layer references and preserves config counts and timestamps" do
    timestamp = 2.hours.ago
    shared = Blob.create!(digest: "sha256:#{SecureRandom.hex(32)}", size: 10, references_count: 4, updated_at: timestamp)
    target_only = Blob.create!(digest: "sha256:#{SecureRandom.hex(32)}", size: 10, references_count: 1, updated_at: timestamp)
    config_only = Blob.create!(digest: "sha256:#{SecureRandom.hex(32)}", size: 10, references_count: 0, updated_at: timestamp)
    @manifest.update!(config_digest: config_only.digest)
    second = Manifest.create!(repository: @repo, digest: "sha256:#{SecureRandom.hex(32)}",
      media_type: @manifest.media_type, payload: "{}", size: 100)
    other_repo = Repository.create!(name: "shared-blob-repo", owner_identity: identities(:tonny_google))
    other_manifest = Manifest.create!(repository: other_repo, digest: "sha256:#{SecureRandom.hex(32)}",
      media_type: @manifest.media_type, payload: "{}", size: 100)
    Layer.create!(manifest: @manifest, blob: shared, position: 0)
    Layer.create!(manifest: @manifest, blob: shared, position: 1)
    Layer.create!(manifest: second, blob: shared, position: 0)
    Layer.create!(manifest: other_manifest, blob: shared, position: 0)
    Layer.create!(manifest: second, blob: target_only, position: 1)
    timestamps = [ shared, target_only, config_only ].to_h { |blob| [ blob.id, blob.reload.updated_at ] }

    post "/testing/sign_in", params: { user_id: users(:tonny).id }
    delete repository_path(@repo.name)

    assert_redirected_to root_path
    refute Repository.exists?(id: @repo.id)
    assert_equal 1, shared.reload.references_count
    assert_equal shared.layers.count, shared.references_count
    assert_equal 0, target_only.reload.references_count
    assert_equal 0, config_only.reload.references_count
    timestamps.each do |id, updated_at|
      assert_equal updated_at, Blob.find(id).updated_at
    end
  end

  test "DELETE repository decrements a NULL blob reference count to negative one" do
    blob = Blob.create!(digest: "sha256:#{SecureRandom.hex(32)}", size: 10, references_count: nil)
    Layer.create!(manifest: @manifest, blob: blob, position: 0)

    post "/testing/sign_in", params: { user_id: users(:tonny).id }
    delete repository_path(@repo.name)

    assert_redirected_to root_path
    refute Repository.exists?(id: @repo.id)
    assert_equal(-1, blob.reload.references_count)
  end

  test "DELETE repository removes all seven child kinds and preserves unrelated rows and files" do
    original_storage_path = Rails.configuration.storage_path
    Dir.mktmpdir do |storage_dir|
      Rails.configuration.storage_path = storage_dir
      store = BlobStore.new(storage_dir)
      other_repo = Repository.create!(name: "preserved-repo", owner_identity: identities(:carol_google))
      other_manifest = Manifest.create!(repository: other_repo, digest: "sha256:#{SecureRandom.hex(32)}",
        media_type: @manifest.media_type, payload: "{}", size: 100)
      other_tag = Tag.create!(repository: other_repo, manifest: other_manifest, name: "latest")
      uploads = []
      blob_contents = {}
      [ [ @repo, @manifest, @tag ], [ other_repo, other_manifest, other_tag ] ].each do |repo, manifest, tag|
        content = "blob for #{repo.name}"
        digest = DigestCalculator.compute(content)
        store.put(digest, StringIO.new(content))
        blob = Blob.create!(digest: digest, size: content.bytesize, references_count: 1)
        blob_contents[blob.id] = content
        Layer.create!(manifest: manifest, blob: blob, position: 0)
        PullEvent.create!(repository: repo, manifest: manifest, tag_name: tag.name, occurred_at: Time.current)
        TagEvent.create!(repository: repo, tag_name: tag.name, action: "create",
          actor_identity: repo.owner_identity, occurred_at: Time.current)
        upload = BlobUpload.create!(repository: repo, uuid: SecureRandom.uuid)
        store.create_upload(upload.uuid)
        store.append_upload(upload.uuid, StringIO.new("unfinished"))
        uploads << upload.uuid
        RepositoryMember.create!(repository: repo, identity: identities(:admin_google), role: "writer")
      end

      repo_id = @repo.id
      manifest_ids = @repo.manifests.pluck(:id)
      post "/testing/sign_in", params: { user_id: users(:tonny).id }
      identities_before = Identity.order(:id).pluck(:id)
      other_records = [ other_repo.reload, other_manifest.reload, other_tag.reload,
        *other_manifest.layers, *other_manifest.pull_events, *other_repo.tag_events,
        *other_repo.blob_uploads, *other_repo.repository_members ]
      other_attributes = other_records.map(&:attributes)

      delete repository_path(@repo.name)

      assert_redirected_to root_path
      refute Repository.exists?(id: repo_id)
      assert_equal 0, Tag.where(repository_id: repo_id).count
      assert_equal 0, PullEvent.where(manifest_id: manifest_ids).count
      assert_equal 0, Layer.where(manifest_id: manifest_ids).count
      assert_equal 0, Manifest.where(repository_id: repo_id).count
      assert_equal 0, TagEvent.where(repository_id: repo_id).count
      assert_equal 0, BlobUpload.where(repository_id: repo_id).count
      assert_equal 0, RepositoryMember.where(repository_id: repo_id).count
      assert_equal other_attributes, other_records.map { |record| record.reload.attributes }
      assert_equal identities_before, Identity.order(:id).pluck(:id)
      blob_contents.each do |id, content|
        blob = Blob.find(id)
        assert store.exists?(blob.digest)
        assert_equal content, File.binread(store.path_for(blob.digest))
      end
      uploads.each do |uuid|
        assert store.upload_exists?(uuid)
        assert_equal "unfinished".bytesize, store.upload_size(uuid)
      end
    end
  ensure
    Rails.configuration.storage_path = original_storage_path
  end

  test "DELETE repository restores all children and blob counts when parent destroy fails" do
    blob = Blob.create!(digest: "sha256:#{SecureRandom.hex(32)}", size: 10, references_count: 1)
    layer = Layer.create!(manifest: @manifest, blob: blob, position: 0)
    pull = PullEvent.create!(repository: @repo, manifest: @manifest, tag_name: @tag.name, occurred_at: Time.current)
    event = TagEvent.create!(repository: @repo, tag_name: @tag.name, action: "create",
      actor_identity: identities(:tonny_google), occurred_at: Time.current)
    upload = BlobUpload.create!(repository: @repo, uuid: SecureRandom.uuid)
    member = RepositoryMember.create!(repository: @repo, identity: identities(:admin_google), role: "writer")
    records = [ @repo, @manifest, @tag, layer, pull, event, upload, member, blob ]
    attributes_before = records.map { |record| record.reload.attributes }
    post "/testing/sign_in", params: { user_id: users(:tonny).id }

    Repository.class_eval do
      alias_method :__orig_destroy_bang_batch_repo, :destroy!
      def destroy!
        __orig_destroy_bang_batch_repo
        raise "batch delete failure"
      end
    end
    begin
      error = assert_raises(RuntimeError) { delete repository_path(@repo.name) }
      assert_equal "batch delete failure", error.message
    ensure
      Repository.class_eval do
        alias_method :destroy!, :__orig_destroy_bang_batch_repo
        remove_method :__orig_destroy_bang_batch_repo
      end
    end

    assert_equal attributes_before, records.map { |record| record.reload.attributes }
    assert_equal 1, blob.reload.references_count
  end

  test "renders protected badge with lock-closed heroicon, no emoji, text-sm" do
    protected_repo = Repository.create!(name: "protected-repo", tag_protection_policy: "semver", owner_identity: identities(:tonny_google))
    protected_manifest = Manifest.create!(repository: protected_repo, digest: "sha256:def", media_type: "application/vnd.docker.distribution.manifest.v2+json", payload: "{}", size: 200)
    Tag.create!(repository: protected_repo, manifest: protected_manifest, name: "v1.0.0")

    get repository_path("protected-repo")
    assert_response :success
    assert_no_match(/🔒/, response.body)
    assert_match(/lock-closed|M16\.5 10\.5V6\.75/, response.body)
    assert_match(/class="[^"]*text-sm[^"]*"/, response.body)
  end

  test "renders a heroicon inside the Save submit button" do
    get repository_path("test-repo")
    assert_response :success
    assert_match(/<button[^>]*type="submit"[^>]*>\s*<svg[^>]*>.*?<\/svg>\s*Save\s*<\/button>/m, response.body)
  end

  test "keeps the command on one line and scrolls horizontally, never breaking mid-URL" do
    get repository_path("test-repo")
    assert_response :success
    pull_code = response.body.match(/<code[^>]*class="([^"]*)"[^>]*>docker pull/m)
    assert pull_code, "expected <code> with docker pull"
    classes = pull_code[1]
    assert_no_match(/break-all/, classes)
    assert_includes classes, "whitespace-nowrap"
    assert_includes classes, "overflow-x-auto"
  end

  test "wraps Delete Repository in a labeled Danger Zone section" do
    get repository_path("test-repo")
    assert_response :success
    assert_match(/Danger Zone/, response.body)
    assert_includes response.body, "Delete Repository"
    danger_section = response.body.match(/<section[^>]*aria-labelledby="danger-zone"[^>]*>[\s\S]*?<\/section>/m)
    assert danger_section, "expected <section aria-labelledby=\"danger-zone\">"
    assert_includes danger_section[0], "border-t"
    assert_includes danger_section[0], "Delete Repository"
  end

  test "gives the theme toggle and Help link at least 44px tap height" do
    get root_path
    assert_response :success
    toggle = response.body.match(/<button[^>]*data-action="click->theme#toggle"[^>]*class="([^"]*)"/m)
    assert toggle, "expected theme toggle button"
    assert_includes toggle[1], "p-3"
    assert_no_match(/\bp-2\b/, toggle[1])

    help_link = response.body.match(
      /<a\s+(?:class="([^"]*)"[^>]*href="\/help"|href="\/help"[^>]*class="([^"]*)")/m
    )
    assert help_link, "expected Help link"
    help_classes = help_link[1] || help_link[2]
    assert_includes help_classes, "min-h-11"
  end

  test "renders a single H1 with the page name for wayfinding" do
    get root_path
    assert_response :success
    h1_matches = response.body.scan(/<h1\b[^>]*>([\s\S]*?)<\/h1>/m).flatten
    assert_equal 1, h1_matches.length, "expected exactly 1 <h1>, got #{h1_matches.length}"
    assert_match(/Repositories/, h1_matches.first)
  end

  test "does not render a redundant 'Docker Image' badge on each card" do
    get root_path
    assert_response :success
    assert_no_match(/Docker Image/, response.body)
  end

  test "renders the maintainer text with contrast that meets WCAG AA on both themes" do
    get root_path
    assert_response :success
    test_repo_card = response.body.match(
      /<a[^>]*href="\/repositories\/test-repo"[\s\S]*?<\/a>/m
    )
    assert test_repo_card
    maintainer_span = test_repo_card[0].match(/<span[^>]*class="([^"]*)"[^>]*>\s*Team A\s*<\/span>/m)
    assert maintainer_span, "expected maintainer span with \"Team A\""
    classes = maintainer_span[1]
    assert_includes classes, "text-slate-600"
    assert_includes classes, "dark:text-slate-300"
    assert_no_match(/text-slate-400/, classes)
    assert_no_match(/dark:text-slate-500/, classes)
  end

  test "omits the card bottom row entirely when the repository has no maintainer" do
    Repository.create!(name: "no-maintainer", maintainer: nil, owner_identity: identities(:tonny_google))
    get root_path
    assert_response :success
    no_maintainer_card = response.body.match(
      /<a[^>]*href="\/repositories\/no-maintainer"[\s\S]*?<\/a>/m
    )
    assert no_maintainer_card
    assert_no_match(/border-t/, no_maintainer_card[0])
  end

  test "renders the 'N tags' count with a neutral variant, not success (green)" do
    get repository_path("test-repo")
    assert_response :success
    count_badge = response.body.match(
      /<span[^>]*class="([^"]*)"[^>]*>\s*(?:<svg[^>]*>.*?<\/svg>\s*)?1 tags\s*<\/span>/m
    )
    assert count_badge, "expected \"1 tags\" badge"
    badge_classes = count_badge[1]
    assert_no_match(/bg-green-|text-green-/, badge_classes, "tag count badge should not use success (green) colors")
    assert(badge_classes.include?("bg-slate-200") || badge_classes.include?("bg-slate-700"))
  end

  test "hides the native disclosure triangle so only the custom chevron shows" do
    get repository_path("test-repo")
    assert_response :success
    summary_match = response.body.match(/<summary([^>]*class="[^"]*")[^>]*>(?:.(?!<\/summary>))*?Edit description/m)
    assert summary_match, "expected summary with \"Edit description\" label"
    summary_classes = summary_match[1]
    assert_includes summary_classes, "list-none"
    assert_includes summary_classes, "[&::-webkit-details-marker]:hidden"
  end

  test "PATCH /repositories/:name persists tag_protection_policy when set to semver" do
    protection_repo = Repository.create!(name: "example", owner_identity: identities(:tonny_google))
    post "/testing/sign_in", params: { user_id: users(:tonny).id }
    patch "/repositories/#{protection_repo.name}",
      params: { repository: { tag_protection_policy: "semver" } }
    assert_equal "semver", protection_repo.reload.tag_protection_policy
  end

  # VAL-02: an out-of-list enum value must be a validation error, not a 500.
  test "PATCH /repositories/:name rejects an unknown tag_protection_policy with 422" do
    protection_repo = Repository.create!(name: "example", owner_identity: identities(:tonny_google))
    post "/testing/sign_in", params: { user_id: users(:tonny).id }
    patch "/repositories/#{protection_repo.name}",
      params: { repository: { tag_protection_policy: "bogus" } }
    assert_response :unprocessable_content
    assert_equal "none", protection_repo.reload.tag_protection_policy
  end

  test "PATCH /repositories/:name persists tag_protection_pattern when policy is custom_regex" do
    protection_repo = Repository.create!(name: "example", owner_identity: identities(:tonny_google))
    post "/testing/sign_in", params: { user_id: users(:tonny).id }
    patch "/repositories/#{protection_repo.name}",
      params: { repository: { tag_protection_policy: "custom_regex", tag_protection_pattern: '^release-\d+$' } }
    assert_equal "custom_regex", protection_repo.reload.tag_protection_policy
    assert_equal '^release-\d+$', protection_repo.reload.tag_protection_pattern
  end

  test "PATCH /repositories/:name clears pattern when policy reverts from custom_regex" do
    protection_repo = Repository.create!(name: "example", tag_protection_policy: "custom_regex", tag_protection_pattern: "^v.+$", owner_identity: identities(:tonny_google))
    post "/testing/sign_in", params: { user_id: users(:tonny).id }
    patch "/repositories/#{protection_repo.name}",
      params: { repository: { tag_protection_policy: "semver", tag_protection_pattern: "^v.+$" } }
    assert_nil protection_repo.reload.tag_protection_pattern
  end

  test "PATCH /repositories/:name rejects invalid regex" do
    protection_repo = Repository.create!(name: "example", owner_identity: identities(:tonny_google))
    post "/testing/sign_in", params: { user_id: users(:tonny).id }
    patch "/repositories/#{protection_repo.name}",
      params: { repository: { tag_protection_policy: "custom_regex", tag_protection_pattern: "[unclosed" } }
    assert_equal "none", protection_repo.reload.tag_protection_policy
  end

  test "PATCH /repositories/:name renders 422 with the validation message when regex is invalid" do
    protection_repo = Repository.create!(name: "example", owner_identity: identities(:tonny_google))
    post "/testing/sign_in", params: { user_id: users(:tonny).id }
    patch "/repositories/#{protection_repo.name}",
      params: { repository: { tag_protection_policy: "custom_regex", tag_protection_pattern: "[unclosed" } }
    assert_response :unprocessable_content
    assert_match(/is not a valid regex/, response.body)
  end

  test "PATCH /repositories/:name does not crash when the invalid in-memory state touches tags in the view" do
    protection_repo = Repository.create!(name: "example", owner_identity: identities(:tonny_google))
    protection_repo.manifests.create!(
      digest: "sha256:showcrash", media_type: "application/vnd.docker.distribution.manifest.v2+json",
      payload: "{}", size: 2
    ).tap { |m| protection_repo.tags.create!(name: "v1.0.0", manifest: m) }

    post "/testing/sign_in", params: { user_id: users(:tonny).id }
    patch "/repositories/#{protection_repo.name}",
      params: { repository: { tag_protection_policy: "custom_regex", tag_protection_pattern: "[unclosed" } }
    assert_response :unprocessable_content
    assert_includes response.body, "v1.0.0"
  end

  test "renders a trash heroicon in BOTH desktop and mobile Delete buttons" do
    get repository_path("test-repo")
    assert_response :success
    tag_delete_forms = response.body.scan(/<form[^>]*action="[^"]*\/tags\/[^"]*"[^>]*>.*?<\/form>/m)
    assert_equal 2, tag_delete_forms.size, "Expected 2 tag-delete forms (desktop + mobile), got #{tag_delete_forms.size}"
    forms_with_svg = tag_delete_forms.count { |form| form.include?("<svg") }
    assert_equal 2, forms_with_svg, "Expected both forms to have a trash heroicon SVG, but only #{forms_with_svg} did"
  end

  # ---------------------------------------------------------------------------
  # Stage 2: destroy authz
  # ---------------------------------------------------------------------------

  test "DELETE /repositories/:name by non-owner returns 302 redirect with alert" do
    owner_identity = identities(:tonny_google)
    repo = Repository.create!(
      name: "destroy-authz-#{SecureRandom.hex(4)}",
      owner_identity: owner_identity
    )

    # carol (non-admin, not owner) tries to delete
    post "/testing/sign_in", params: { user_id: users(:carol).id }
    delete "/repositories/#{repo.name}"

    assert_redirected_to repository_path(repo.name)
    assert_match(/permission/, flash[:alert])
    assert Repository.exists?(name: repo.name), "repository should NOT be destroyed"
  end

  test "DELETE /repositories/:name by owner succeeds" do
    owner_identity = identities(:tonny_google)
    repo = Repository.create!(
      name: "destroy-owner-#{SecureRandom.hex(4)}",
      owner_identity: owner_identity
    )

    post "/testing/sign_in", params: { user_id: users(:tonny).id }
    delete "/repositories/#{repo.name}"

    assert_redirected_to root_path
    refute Repository.exists?(name: repo.name)
  end

  # ---------------------------------------------------------------------------
  # Stage 2: update authz (CRITICAL security fix)
  #
  # #update must enforce :write authorization. Any signed-in user must NOT be
  # able to flip tag_protection_policy, description, or maintainer on a repo
  # they do not own (or have writer/admin membership on).
  # ---------------------------------------------------------------------------

  test "PATCH /repositories/:name by non-owner returns 302 redirect with alert and does not mutate" do
    owner_identity = identities(:tonny_google)
    repo = Repository.create!(
      name: "update-authz-#{SecureRandom.hex(4)}",
      description: "Original",
      tag_protection_policy: "semver",
      owner_identity: owner_identity
    )

    # carol (non-admin, not owner, not a member) tries to weaken protection
    post "/testing/sign_in", params: { user_id: users(:carol).id }
    patch "/repositories/#{repo.name}",
      params: { repository: { description: "Hijacked", tag_protection_policy: "none" } }

    assert_redirected_to repository_path(repo.name)
    assert_match(/permission/, flash[:alert])
    repo.reload
    assert_equal "Original", repo.description, "description must not be mutated by non-owner"
    assert_equal "semver", repo.tag_protection_policy, "tag_protection_policy must not be weakened by non-owner"
  end

  test "PATCH /repositories/:name by unauthenticated user redirects to OAuth and does not mutate" do
    owner_identity = identities(:tonny_google)
    repo = Repository.create!(
      name: "update-anon-#{SecureRandom.hex(4)}",
      description: "Original",
      tag_protection_policy: "semver",
      owner_identity: owner_identity
    )

    patch "/repositories/#{repo.name}",
      params: { repository: { description: "Hijacked", tag_protection_policy: "none" } }

    assert_response :redirect
    repo.reload
    assert_equal "Original", repo.description
    assert_equal "semver", repo.tag_protection_policy
  end

  test "PATCH /repositories/:name by owner succeeds" do
    owner_identity = identities(:tonny_google)
    repo = Repository.create!(
      name: "update-owner-#{SecureRandom.hex(4)}",
      description: "Original",
      owner_identity: owner_identity
    )

    post "/testing/sign_in", params: { user_id: users(:tonny).id }
    patch "/repositories/#{repo.name}",
      params: { repository: { description: "Updated by owner" } }

    assert_redirected_to repository_path(repo.name)
    assert_equal "Updated by owner", repo.reload.description
  end

  test "PATCH /repositories/:name by writer member succeeds" do
    owner_identity = identities(:tonny_google)
    writer_identity = identities(:admin_google)
    repo = Repository.create!(
      name: "update-writer-#{SecureRandom.hex(4)}",
      description: "Original",
      owner_identity: owner_identity
    )
    repo.repository_members.create!(identity: writer_identity, role: "writer")

    post "/testing/sign_in", params: { user_id: users(:admin).id }
    patch "/repositories/#{repo.name}",
      params: { repository: { description: "Updated by writer" } }

    assert_redirected_to repository_path(repo.name)
    assert_equal "Updated by writer", repo.reload.description
  end

  # ---------------------------------------------------------------------------
  # UC-UI-001 — Repository list (`GET /`) edges
  # The setup block already seeds one "test-repo". To exercise the empty-state
  # path, destroy it inside the test (Repository#destroy decrements blob refs
  # via dependent associations). Sort/search tests reuse the seed plus extras.
  # No pagination exists in `RepositoriesController#index` — the controller
  # returns `Repository.all.order(updated_at: :desc)` with no `.limit`/`.page`.
  # That single-page-render contract is locked in by the "no pagination" test.
  # ---------------------------------------------------------------------------

  test "GET / with zero repositories renders the empty-state copy" do
    Tag.destroy_all
    Manifest.destroy_all
    Repository.destroy_all

    get root_path
    assert_response :success
    assert_includes response.body, "No repositories yet"
    assert_includes response.body, "Push an image to get started"
  end

  test "GET / with no pagination renders all rows on a single page (current contract)" do
    # CONTRACT: `RepositoriesController#index` does NOT paginate. There is no
    # `paginate`, `per_page`, `limit`, or `page` parameter on the index action.
    # This test pins that single-page render so any silent introduction of
    # pagination (which would hide rows past page 1) becomes visible.
    20.times do |i|
      Repository.create!(
        name: "pagination-probe-#{i}-#{SecureRandom.hex(2)}",
        owner_identity: identities(:tonny_google)
      )
    end

    get root_path
    assert_response :success
    rendered_count = response.body.scan(/href="\/repositories\/pagination-probe-/).count
    assert_equal 20, rendered_count,
      "expected all 20 pagination-probe rows on a single page (no pagination); got #{rendered_count}"
  end

  test "GET / sort=name orders repositories alphabetically ascending" do
    Repository.create!(name: "alpha-sort-aaa", owner_identity: identities(:tonny_google))
    Repository.create!(name: "alpha-sort-mmm", owner_identity: identities(:tonny_google))
    Repository.create!(name: "alpha-sort-zzz", owner_identity: identities(:tonny_google))

    get root_path, params: { sort: "name" }
    assert_response :success

    aaa_pos = response.body.index("alpha-sort-aaa")
    mmm_pos = response.body.index("alpha-sort-mmm")
    zzz_pos = response.body.index("alpha-sort-zzz")
    assert aaa_pos && mmm_pos && zzz_pos, "all three sort-probe repos must render"
    assert aaa_pos < mmm_pos, "expected aaa before mmm under sort=name"
    assert mmm_pos < zzz_pos, "expected mmm before zzz under sort=name"
  end

  test "GET / with empty-string search query does not raise and renders normally" do
    get root_path, params: { q: "" }
    assert_response :success
    # `params[:q].present?` is false for "", so the empty-string path acts like
    # no search at all — the seeded repo must still render.
    assert_includes response.body, "test-repo"
  end

  test "GET / with nil search query does not raise and renders normally" do
    get root_path
    assert_response :success
    assert_includes response.body, "test-repo"
  end

  test "GET / with SQL-injection attempt is safely escaped, returns no rows, no error" do
    injection = "'; DROP TABLE repositories;--"
    get root_path, params: { q: injection }
    assert_response :success
    # The query must be parameter-bound by ActiveRecord, so the table still
    # exists and the search simply matches nothing.
    assert Repository.table_exists?, "repositories table must still exist after injection attempt"
    assert Repository.exists?(name: "test-repo"), "seeded row must still exist"
    # No rows match the literal injection string → empty-state copy renders.
    assert_includes response.body, "No results found"
  end

  # ---------------------------------------------------------------------------
  # UC-UI-003 — Repository detail edges
  # ---------------------------------------------------------------------------

  test "GET /repositories/:name with zero tags renders the 'No tags found' empty state" do
    empty_repo = Repository.create!(
      name: "no-tags-#{SecureRandom.hex(4)}",
      owner_identity: identities(:tonny_google)
    )

    get repository_path(empty_repo.name)
    assert_response :success
    assert_includes response.body, "No tags found"
    assert_includes response.body, "Push an image to create tags."
  end

  test "GET /repositories/:name with hyphen, underscore, and dot in name renders correctly" do
    special_name = "weird.name_with-chars.v2"
    Repository.create!(
      name: special_name,
      owner_identity: identities(:tonny_google)
    )

    get repository_path(special_name)
    assert_response :success
    assert_includes response.body, special_name
  end

  test "GET /repositories/:name for unknown repository returns 404" do
    get "/repositories/no-such-repo-#{SecureRandom.hex(4)}"
    assert_response :not_found
  end

  test "GET /repositories/:name as anonymous user renders the page (no auth filter on :show)" do
    # No sign-in. The controller has no auth before_action on :show, so an
    # anonymous visitor sees the page. This test pins that contract — if a
    # future change adds an authentication gate to :show, this test flips and
    # makes the regression visible.
    get repository_path("test-repo")
    assert_response :success
    assert_includes response.body, "test-repo"
    assert_includes response.body, "v1.0.0"
  end

  # ---------------------------------------------------------------------------
  # UC-UI-005 — Repository delete (non-owner + edges)
  # Concurrent-delete test lives in its own class below to pin
  # `parallelize(workers: 1)` to that single test.
  # ---------------------------------------------------------------------------

  test "DELETE /repositories/:name as anonymous user redirects to OAuth and does not destroy" do
    owner_identity = identities(:tonny_google)
    repo = Repository.create!(
      name: "destroy-anon-#{SecureRandom.hex(4)}",
      owner_identity: owner_identity
    )

    delete "/repositories/#{repo.name}"

    # `authorize_for!(:delete)` with no current_user raises Auth::Unauthenticated,
    # which the ApplicationController rescue_from redirects to /auth/google_oauth2.
    assert_response :redirect
    assert_match %r{/sign_in}, response.location
    assert Repository.exists?(name: repo.name), "repository must NOT be destroyed by anonymous DELETE"
  end

  test "DELETE /repositories/:name for unknown repository returns 404" do
    post "/testing/sign_in", params: { user_id: users(:tonny).id }
    delete "/repositories/no-such-repo-#{SecureRandom.hex(4)}"
    # `set_repository_for_authz` calls `Repository.find_by!(name: ...)` BEFORE
    # the authorization check, so a missing repo surfaces as 404 (not 401/403).
    assert_response :not_found
  end

  # ---------------------------------------------------------------------------
  # AUTH-01 / ADR-0009 — web break-glass follows the current REGISTRY_ADMIN_EMAIL
  # on every request, without signing in again.
  # ---------------------------------------------------------------------------

  test "web: a signed-in user becomes admin when REGISTRY_ADMIN_EMAIL is set to them later" do
    repo = Repository.create!(name: "auth01-grant-#{SecureRandom.hex(4)}", owner_identity: identities(:tonny_google))

    post "/testing/sign_in", params: { user_id: users(:carol).id }
    Rails.configuration.x.registry.admin_email = "carol@timberay.com"
    delete "/repositories/#{repo.name}"

    assert_redirected_to root_path
    refute Repository.exists?(name: repo.name)
  end

  test "web: the previous admin loses write and delete when REGISTRY_ADMIN_EMAIL changes" do
    repo = Repository.create!(
      name: "auth01-revoke-#{SecureRandom.hex(4)}",
      description: "Original",
      owner_identity: identities(:tonny_google)
    )

    post "/testing/sign_in", params: { user_id: users(:admin).id }
    Rails.configuration.x.registry.admin_email = "boss@timberay.com"

    patch "/repositories/#{repo.name}", params: { repository: { description: "Hijacked" } }
    assert_redirected_to repository_path(repo.name)
    assert_match(/permission/, flash[:alert])
    assert_equal "Original", repo.reload.description

    delete "/repositories/#{repo.name}"
    assert_redirected_to repository_path(repo.name)
    assert_match(/permission/, flash[:alert])
    assert Repository.exists?(name: repo.name)
  end

  test "web: no one is admin when REGISTRY_ADMIN_EMAIL is unset" do
    repo = Repository.create!(name: "auth01-unset-#{SecureRandom.hex(4)}", owner_identity: identities(:tonny_google))

    post "/testing/sign_in", params: { user_id: users(:admin).id }
    Rails.configuration.x.registry.admin_email = nil
    delete "/repositories/#{repo.name}"

    assert_redirected_to repository_path(repo.name)
    assert Repository.exists?(name: repo.name)
  end

  test "web: no admin when the setting names a stale users.email" do
    repo = Repository.create!(name: "auth01-stale-#{SecureRandom.hex(4)}", owner_identity: identities(:admin_google))
    sign_in_with_taken_email!(identities(:tonny_google), "carol@timberay.com")

    post "/testing/sign_in", params: { user_id: users(:tonny).id }
    Rails.configuration.x.registry.admin_email = "tonny@timberay.com"
    delete "/repositories/#{repo.name}"

    assert_redirected_to repository_path(repo.name)
    assert Repository.exists?(name: repo.name)
  end

  test "web: no admin when two accounts match the setting ignoring case" do
    repo = Repository.create!(name: "auth01-dup-#{SecureRandom.hex(4)}", owner_identity: identities(:tonny_google))
    create_case_variant_user!("CAROL@timberay.com")

    post "/testing/sign_in", params: { user_id: users(:carol).id }
    Rails.configuration.x.registry.admin_email = "carol@timberay.com"
    delete "/repositories/#{repo.name}"

    assert_redirected_to repository_path(repo.name)
    assert Repository.exists?(name: repo.name)
  end

  test "web: no admin when another identity of the user has a different email" do
    repo = Repository.create!(name: "auth01-multi-#{SecureRandom.hex(4)}", owner_identity: identities(:admin_google))
    sign_in_with_taken_email!(identities(:tonny_google), "carol@timberay.com")
    sign_in_new_identity!("tonny@timberay.com")

    post "/testing/sign_in", params: { user_id: users(:tonny).id }
    Rails.configuration.x.registry.admin_email = "tonny@timberay.com"
    delete "/repositories/#{repo.name}"

    assert_redirected_to repository_path(repo.name)
    assert Repository.exists?(name: repo.name)
  end
end
