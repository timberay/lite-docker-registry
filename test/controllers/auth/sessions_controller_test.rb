require "test_helper"

class Auth::SessionsControllerTest < ActionDispatch::IntegrationTest
  setup do
    OmniAuth.config.test_mode = true
  end

  teardown do
    OmniAuth.config.mock_auth[:google_oauth2] = nil
    OmniAuth.config.test_mode = false
  end

  def mock_google(email:, uid:, verified: true)
    OmniAuth.config.mock_auth[:google_oauth2] = OmniAuth::AuthHash.new(
      provider: "google_oauth2",
      uid: uid,
      info: { email: email, name: "Test User" },
      extra: { raw_info: { email_verified: verified } }
    )
  end

  test "GET /auth/google_oauth2/callback with valid auth → session created, redirect to root" do
    mock_google(email: "tonny@timberay.com", uid: identities(:tonny_google).uid)
    get "/auth/google_oauth2/callback"
    assert_redirected_to root_path
    assert_equal users(:tonny).id, session[:user_id]
  end

  test "new email → user created, signed in" do
    mock_google(email: "newbie@timberay.com", uid: "new-uid")
    assert_difference -> { User.count }, +1 do
      get "/auth/google_oauth2/callback"
    end
    assert_equal User.find_by!(email: "newbie@timberay.com").id, session[:user_id]
    assert_redirected_to root_path
  end

  test "email unverified Case B → redirect to failure with flash" do
    mock_google(email: users(:tonny).email, uid: "untrusted-uid", verified: false)
    get "/auth/google_oauth2/callback"
    assert_redirected_to auth_failure_path(strategy: "google_oauth2", message: "email_mismatch")
  end

  test "disallowed email domain → redirect to failure (domain_not_allowed), no session" do
    Rails.configuration.x.registry.allowed_email_domains = [ "timberay.com" ]
    mock_google(email: "stranger@example.com", uid: "outsider-uid", verified: true)

    assert_no_difference -> { User.count } do
      get "/auth/google_oauth2/callback"
    end

    assert_redirected_to auth_failure_path(strategy: "google_oauth2", message: "domain_not_allowed")
    assert_nil session[:user_id]
  end

  test "allowlist active — allowed domain still signs in" do
    Rails.configuration.x.registry.allowed_email_domains = [ "timberay.com" ]
    mock_google(email: "tonny@timberay.com", uid: identities(:tonny_google).uid)

    get "/auth/google_oauth2/callback"

    assert_redirected_to root_path
    assert_equal users(:tonny).id, session[:user_id]
  end

  test "failure with domain_not_allowed message → passed through" do
    get "/auth/failure", params: { strategy: "google_oauth2", message: "domain_not_allowed" }
    assert_redirected_to root_path
    assert_equal "Sign-in failed (google_oauth2: domain_not_allowed).", flash[:alert]
  end

  test "DELETE /auth/sign_out clears session" do
    post "/testing/sign_in", params: { user_id: users(:tonny).id }
    assert_equal users(:tonny).id, session[:user_id]

    delete sign_out_path
    assert_redirected_to sign_in_path
    assert_nil session[:user_id]
  end

  # /auth/failure allowlist tests
  test "failure with unknown strategy and message → coerced to fallbacks" do
    get "/auth/failure", params: { strategy: "evil-strategy", message: "Your bank password is wrong" }
    assert_redirected_to root_path
    assert_equal "Sign-in failed (unknown: failed).", flash[:alert]
  end

  test "failure with allowed strategy and message → passed through unchanged" do
    get "/auth/failure", params: { strategy: "google_oauth2", message: "email_mismatch" }
    assert_redirected_to root_path
    assert_equal "Sign-in failed (google_oauth2: email_mismatch).", flash[:alert]
  end

  test "failure with no params → coerced to fallbacks" do
    get "/auth/failure"
    assert_redirected_to root_path
    assert_equal "Sign-in failed (unknown: failed).", flash[:alert]
  end

  # --- new (sign-in page) ---

  test "GET /sign_in renders the sign-in page with the Google POST button" do
    get "/sign_in"
    assert_response :ok
    assert_select "form[action='/auth/google_oauth2'][method='post'] button",
                  text: /Sign in with Google/i
  end

  test "GET /sign_in redirects signed-in users to root" do
    post "/testing/sign_in", params: { user_id: users(:tonny).id }
    get "/sign_in"
    assert_redirected_to root_path
  end

  test "GET /sign_in shows project description and PAT/help pointers" do
    get "/sign_in"
    assert_response :ok
    assert_select "meta[name=application-name][content=?]", "Lite Docker Registry"
    assert_select "p", text: /Lite Docker Registry.*self-hosted Docker registry/i
    assert_select "a[href=?]", "/help", text: /Setup guide/i
  end
end
