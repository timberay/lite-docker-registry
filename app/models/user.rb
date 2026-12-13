class User < ApplicationRecord
  include Auth::LoginTracker

  has_many :identities, dependent: :destroy
  belongs_to :primary_identity, class_name: "Identity", optional: true

  validates :email, presence: true, uniqueness: true

  # Global admin (break-glass) is decided on every call by comparing this
  # user's email with the current REGISTRY_ADMIN_EMAIL, so changing the setting
  # grants or revokes it without a new sign-in, existing PATs included.
  # The users.admin column is no longer read (ADR-0009).
  #
  # Fails closed when the match is not trustworthy:
  # - the user needs a primary identity, and every identity linked to the user
  #   must carry the configured email. PATs authenticate as the user, so an
  #   identity that moved to another address (leaving users.email stale, see
  #   Auth::LoginTracker#mirror_email!) must not inherit admin through a newer
  #   identity attached on the stale address;
  # - no one is admin when more than one account matches ignoring case, because
  #   users.email uniqueness is case-sensitive.
  # Only a matching user pays for the extra queries (identity emails + count).
  def admin?
    return false unless self.class.admin_email?(email)
    return false if primary_identity_id.nil?
    return false unless identities.pluck(:email).all? { |e| self.class.admin_email?(e) }

    configured = Rails.configuration.x.registry.admin_email.to_s
    # ASCII-only folding on both sides, matching casecmp in admin_email?.
    User.where("LOWER(email) = ?", configured.downcase(:ascii)).count == 1
  end

  def self.admin_email?(email)
    configured = Rails.configuration.x.registry.admin_email
    return false if configured.blank?
    configured.to_s.casecmp(email.to_s).zero?
  end
end
