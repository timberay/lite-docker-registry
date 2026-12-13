require "test_helper"

class UserTest < ActiveSupport::TestCase
  include AdminEmailHelpers

  test "admin fixture has admin=true" do
    assert users(:admin).admin?
  end

  test "non-admin fixture has admin=false" do
    refute users(:tonny).admin?
  end

  test "email must be present" do
    u = User.new(admin: false)
    refute u.valid?
    assert_includes u.errors[:email], "can't be blank"
  end

  test "email must be unique" do
    User.create!(email: "dupe@x.com", admin: false)
    dup = User.new(email: "dupe@x.com", admin: false)
    refute dup.valid?
    assert_includes dup.errors[:email], "has already been taken"
  end

  test "primary_identity returns the associated identity" do
    assert_equal identities(:tonny_google), users(:tonny).primary_identity
  end

  test "destroying primary_identity nullifies users.primary_identity_id" do
    u = users(:tonny)
    i = u.primary_identity
    i.destroy!
    assert_nil u.reload.primary_identity_id
  end

  test "user with primary_identity_id set can be destroyed" do
    u = users(:tonny)
    assert u.primary_identity_id
    assert_nothing_raised { u.destroy! }
    assert u.destroyed?
  end

  test "User.admin_email? returns true for REGISTRY_ADMIN_EMAIL" do
    Rails.configuration.x.registry.admin_email = "admin@timberay.com"
    assert User.admin_email?("admin@timberay.com")
    refute User.admin_email?("someone-else@timberay.com")
  end

  test "User.admin_email? returns false when admin_email unset" do
    Rails.configuration.x.registry.admin_email = nil
    refute User.admin_email?("admin@timberay.com")
  end

  test "User.admin_email? is case-insensitive" do
    original = Rails.configuration.x.registry.admin_email
    begin
      Rails.configuration.x.registry.admin_email = "Admin@Timberay.com"
      assert User.admin_email?("admin@timberay.com")
      assert User.admin_email?("ADMIN@TIMBERAY.COM")
      assert User.admin_email?("Admin@Timberay.com")
      refute User.admin_email?("admin2@timberay.com")
    ensure
      Rails.configuration.x.registry.admin_email = original
    end
  end

  # AUTH-01 / ADR-0009: admin? compares the user's email with the current
  # REGISTRY_ADMIN_EMAIL on every call; the stored users.admin column is ignored.
  test "admin? is granted when REGISTRY_ADMIN_EMAIL later names the user" do
    carol = users(:carol)
    refute carol.read_attribute(:admin)
    Rails.configuration.x.registry.admin_email = "carol@timberay.com"
    assert carol.admin?
  end

  test "admin? is revoked from the previous admin when REGISTRY_ADMIN_EMAIL changes" do
    previous = users(:admin)
    assert previous.read_attribute(:admin)
    Rails.configuration.x.registry.admin_email = "carol@timberay.com"
    refute previous.admin?
  end

  test "admin? is false for everyone when REGISTRY_ADMIN_EMAIL is unset or blank" do
    [ nil, "" ].each do |configured|
      Rails.configuration.x.registry.admin_email = configured
      refute users(:admin).admin?, "admin_email=#{configured.inspect}"
      refute users(:carol).admin?, "admin_email=#{configured.inspect}"
    end
  end

  test "admin? ignores case like User.admin_email?" do
    Rails.configuration.x.registry.admin_email = "Carol@TimberAY.com"
    assert users(:carol).admin?
    refute users(:tonny).admin?
  end

  test "admin? does not trim surrounding whitespace, like User.admin_email?" do
    Rails.configuration.x.registry.admin_email = " carol@timberay.com "
    refute users(:carol).admin?
  end

  test "admin? is false when users.email is stale after a sign-in with a taken email" do
    tonny = users(:tonny)
    sign_in_with_taken_email!(identities(:tonny_google), "carol@timberay.com")
    assert_equal "tonny@timberay.com", tonny.reload.email
    assert_equal "carol@timberay.com", tonny.primary_identity.email

    Rails.configuration.x.registry.admin_email = "tonny@timberay.com"
    refute tonny.admin?
  end

  test "admin? is false without a primary identity" do
    user = User.create!(email: "nobody@timberay.com")
    Rails.configuration.x.registry.admin_email = "nobody@timberay.com"
    refute user.admin?
  end

  test "admin? is false for every account when two emails match the setting ignoring case" do
    variant = create_case_variant_user!("CAROL@timberay.com")
    Rails.configuration.x.registry.admin_email = "carol@timberay.com"
    refute users(:carol).admin?
    refute variant.admin?
  end

  test "admin? is false when another identity of the user has a different email" do
    tonny = users(:tonny)
    sign_in_with_taken_email!(identities(:tonny_google), "carol@timberay.com")
    identity_b = sign_in_new_identity!("tonny@timberay.com").primary_identity
    assert_equal tonny, identity_b.user
    assert_equal identity_b, tonny.reload.primary_identity

    Rails.configuration.x.registry.admin_email = "tonny@timberay.com"
    refute tonny.admin?
  end

  test "admin? stays true for an admin with several identities on the same email" do
    sign_in_new_identity!("admin@timberay.com")
    assert_equal 2, users(:admin).identities.count
    assert users(:admin).reload.admin?
  end

  test "admin? is false when every identity matches the setting but users.email does not" do
    tonny = users(:tonny)
    sign_in_with_taken_email!(identities(:tonny_google), "carol@timberay.com")
    assert_equal [ "carol@timberay.com" ], tonny.identities.pluck(:email)
    assert_equal "tonny@timberay.com", tonny.reload.email

    Rails.configuration.x.registry.admin_email = "carol@timberay.com"
    refute tonny.admin?
    assert users(:carol).admin?
  end

  test "a non-ASCII upper-case setting does not match a lower-case account" do
    emile = create_case_variant_user!("\u00e9mile@timberay.com")
    Rails.configuration.x.registry.admin_email = "\u00c9MILE@timberay.com"
    refute User.admin_email?(emile.email)
    refute emile.admin?
  end

  test "admin? folds ASCII case only, also for an account with non-ASCII letters" do
    emile = create_case_variant_user!("\u00c9MILE@timberay.com")
    Rails.configuration.x.registry.admin_email = "\u00c9mile@TIMBERAY.com"
    assert emile.admin?
  end
end
