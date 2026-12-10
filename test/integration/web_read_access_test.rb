require "test_helper"

# AUTH-03: the web read pages follow REGISTRY_ANONYMOUS_PULL. When anonymous
# pull is off they require sign-in; when it is on they stay public.
class WebReadAccessTest < ActionDispatch::IntegrationTest
  setup do
    @repo = Repository.create!(name: "web-read-#{SecureRandom.hex(4)}", owner_identity: identities(:tonny_google))
    manifest = @repo.manifests.create!(
      digest: "sha256:#{SecureRandom.hex(32)}",
      media_type: "application/vnd.docker.distribution.manifest.v2+json",
      payload: "{}", size: 2
    )
    @repo.tags.create!(name: "v1", manifest: manifest)
  end

  def read_paths
    [
      root_path,
      repositories_path,
      repository_path(@repo.name),
      repository_tag_path(@repo.name, "v1"),
      history_repository_tag_path(@repo.name, "v1")
    ]
  end

  test "with anonymous pull off, every web read page sends an anonymous visitor to sign in and remembers the page" do
    Rails.configuration.x.registry.anonymous_pull_enabled = false

    read_paths.each do |path|
      get path

      assert_redirected_to sign_in_path, "#{path} must require sign-in"
      assert_equal path, session[:return_to]
    end
  end

  test "with anonymous pull off, an unknown repository also sends an anonymous visitor to sign in" do
    Rails.configuration.x.registry.anonymous_pull_enabled = false

    get repository_path("does-not-exist")

    assert_redirected_to sign_in_path
  end

  test "with anonymous pull off, a signed-in user reads every web read page" do
    Rails.configuration.x.registry.anonymous_pull_enabled = false
    post "/testing/sign_in", params: { user_id: users(:tonny).id }

    read_paths.each do |path|
      get path

      assert_response :ok, "#{path} must be readable when signed in"
    end
  end

  test "with anonymous pull on, every web read page stays public" do
    Rails.configuration.x.registry.anonymous_pull_enabled = true

    read_paths.each do |path|
      get path

      assert_response :ok, "#{path} must stay public"
    end
  end

  test "with anonymous pull off, the help and sign-in pages stay public" do
    Rails.configuration.x.registry.anonymous_pull_enabled = false

    get "/help"
    assert_response :ok
    get sign_in_path
    assert_response :ok
  end
end
