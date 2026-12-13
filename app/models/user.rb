class User < ApplicationRecord
  include Auth::LoginTracker

  has_many :identities, dependent: :destroy
  belongs_to :primary_identity, class_name: "Identity", optional: true

  validates :email, presence: true, uniqueness: true

  # Global admin (break-glass) is decided on every call by comparing this
  # user's email with the current REGISTRY_ADMIN_EMAIL, so changing the setting
  # grants or revokes it without a new sign-in, existing PATs included.
  # The users.admin column is no longer read (ADR-0009).
  def admin?
    self.class.admin_email?(email)
  end

  def self.admin_email?(email)
    configured = Rails.configuration.x.registry.admin_email
    return false if configured.blank?
    configured.to_s.casecmp(email.to_s).zero?
  end
end
