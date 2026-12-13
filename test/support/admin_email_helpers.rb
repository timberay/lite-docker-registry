# Builders for the AUTH-01 fail-closed cases of User#admin? (ADR-0009).
module AdminEmailHelpers
  # Signs `identity` in through Auth::SessionCreator with a new verified email
  # that another user already holds. Sign-in succeeds, the identity takes the
  # new email, and users.email keeps the old, now stale, address.
  def sign_in_with_taken_email!(identity, taken_email)
    Auth::SessionCreator.new.call(
      Auth::ProviderProfile.new(
        provider: identity.provider, uid: identity.uid, email: taken_email,
        email_verified: true, name: identity.name, avatar_url: nil
      )
    )
  end

  # Signs a brand-new identity in through Auth::SessionCreator with `email`.
  # When a user already holds that email, Case B attaches the new identity to
  # that user and makes it the primary identity.
  def sign_in_new_identity!(email)
    Auth::SessionCreator.new.call(
      Auth::ProviderProfile.new(
        provider: "google_oauth2", uid: "new-identity-#{SecureRandom.hex(4)}", email: email,
        email_verified: true, name: "New Identity", avatar_url: nil
      )
    )
  end

  # Creates a signed-in-looking user whose email differs from an existing
  # user's only in case (possible in existing data: uniqueness is case-sensitive).
  def create_case_variant_user!(email)
    user = User.create!(email: email)
    identity = user.identities.create!(
      provider: "google_oauth2", uid: "case-variant-#{SecureRandom.hex(4)}",
      email: email, email_verified: true
    )
    user.update!(primary_identity: identity)
    user
  end
end
