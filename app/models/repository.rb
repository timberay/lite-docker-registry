class Repository < ApplicationRecord
  belongs_to :owner_identity, class_name: "Identity"
  has_many :repository_members, dependent: :destroy
  has_many :member_identities, through: :repository_members, source: :identity
  has_many :tags, dependent: :destroy
  has_many :manifests, dependent: :destroy
  has_many :tag_events, dependent: :destroy
  has_many :blob_uploads, dependent: :destroy

  SEMVER_PATTERN = /\Av?\d+\.\d+\.\d+(?:[-+][\w.-]+)?\z/

  enum :tag_protection_policy,
       { none: "none", semver: "semver", all_except_latest: "all_except_latest", custom_regex: "custom_regex" },
       default: :none, prefix: :protection, validate: true

  validates :name, presence: true, uniqueness: true
  validates :tag_protection_pattern, presence: true, if: :protection_custom_regex?
  validate :tag_protection_pattern_is_valid_regex, if: :protection_custom_regex?

  before_save :clear_tag_protection_pattern_unless_custom_regex

  # First write to a repository (blob-upload start, manifest PUT, or a direct
  # ManifestProcessor call): returns the repository named +name+, creating it
  # owned by +owner_identity_id+ when absent. Losing the creation race to a
  # concurrent first write — on the model uniqueness check (:taken) of the
  # record being created, or on the unique index — returns the winner's row
  # with its owner intact; callers still run their own write authorization
  # against it. Any other error (including a validation failure of a different
  # record) propagates unchanged, and a unique-index conflict whose winner
  # cannot be found raises RecordNotFound instead of succeeding.
  def self.find_or_create_by_name!(name, owner_identity_id:)
    creating = nil
    find_by(name: name) ||
      create!(name: name, owner_identity_id: owner_identity_id) { |repository| creating = repository }
  rescue ActiveRecord::RecordNotUnique
    find_by!(name: name)
  rescue ActiveRecord::RecordInvalid => e
    raise unless creating && e.record.equal?(creating) && name_taken_only?(creating)

    find_by!(name: name)
  end

  def self.name_taken_only?(record)
    record.errors.any? &&
      record.errors.all? { |error| error.attribute == :name && error.type == :taken }
  end
  private_class_method :name_taken_only?

  # Every layer position of every manifest contributes its blob size, so a
  # blob repeated in one manifest or shared by several manifests counts each
  # time; the config blob contributes nothing.
  def refresh_total_size!
    update_column(:total_size, manifests.joins(layers: :blob).sum("blobs.size"))
  end

  # Runs the block in a transaction holding this repository's row lock (the
  # lock a push takes to attach tags) and yields a freshly loaded instance, so
  # tag protection is judged on the committed policy, not on this object's
  # possibly stale attributes or memoized pattern.
  def with_fresh_lock
    fresh = self.class.find(id)
    fresh.with_lock { yield fresh }
  end

  # ---------------------------------------------------------------------------
  # Authorization methods (Stage 2)
  # ---------------------------------------------------------------------------

  # @param identity [Identity, nil]
  # @return [Boolean]
  def writable_by?(identity)
    return false if identity.nil?
    return true if owner_identity_id == identity.id
    repository_members.exists?(identity_id: identity.id, role: %w[writer admin])
  end

  # @param identity [Identity, nil]
  # @return [Boolean]
  def deletable_by?(identity)
    return false if identity.nil?
    return true if owner_identity_id == identity.id
    repository_members.exists?(identity_id: identity.id, role: "admin")
  end

  # Atomically transfers ownership and records an audit TagEvent.
  #
  # @param new_owner_identity [Identity]
  # @param by [User] the user performing the transfer (used for actor attribution)
  def transfer_ownership_to!(new_owner_identity, by:)
    transaction do
      previous_owner_id = owner_identity_id
      update!(owner_identity_id: new_owner_identity.id)
      repository_members
        .find_or_create_by!(identity_id: previous_owner_id) { |m| m.role = "admin" }
      TagEvent.create!(
        repository: self,
        tag_name: "-",
        action: "ownership_transfer",
        actor: by.primary_identity.email,
        actor_identity_id: by.primary_identity_id,
        occurred_at: Time.current
      )
    end
  end

  # ---------------------------------------------------------------------------
  # Tag protection
  # ---------------------------------------------------------------------------

  def tag_protected?(tag_name)
    case tag_protection_policy
    when "none"              then false
    when "semver"            then tag_name.match?(SEMVER_PATTERN)
    when "all_except_latest" then tag_name != "latest"
    when "custom_regex"      then !!(protection_regex && tag_name.match?(protection_regex))
    end
  end

  # Raises Registry::TagProtected when the tag is protected and the operation
  # would mutate it. Used by ManifestProcessor (PUT), TagsController#destroy
  # (Web UI DELETE) and V2::ManifestsController#destroy (Registry DELETE);
  # EnforceRetentionPolicyJob skips via tag_protected?. The deletes call it on
  # the instance yielded by with_fresh_lock.
  #
  # @param tag_name [String]
  # @param new_digest [String, nil] for PUT, the digest being pushed. The
  #   first creation of a protected tag and a same-digest retry (CI retry
  #   safety) do not raise; only replacing it with another digest does.
  #   Without new_digest (a delete) a protected tag always raises.
  # @param existing_tag [Tag, nil] pass an already-loaded Tag to avoid a
  #   duplicate `tags.find_by(name:)` query when the caller already has it.
  def enforce_tag_protection!(tag_name, new_digest: nil, existing_tag: :unset)
    return unless tag_protected?(tag_name)

    if new_digest
      current = existing_tag.equal?(:unset) ? tags.find_by(name: tag_name) : existing_tag
      return if current.nil? || current.manifest.digest == new_digest
    end

    raise Registry::TagProtected.new(tag: tag_name, policy: tag_protection_policy)
  end

  private

  def protection_regex
    return nil if tag_protection_pattern.blank?
    @protection_regex ||= Regexp.new(tag_protection_pattern)
  rescue RegexpError
    nil
  end

  def tag_protection_pattern_is_valid_regex
    return if tag_protection_pattern.blank?
    Regexp.new(tag_protection_pattern)
  rescue RegexpError => e
    errors.add(:tag_protection_pattern, "is not a valid regex: #{e.message}")
  end

  def clear_tag_protection_pattern_unless_custom_regex
    self.tag_protection_pattern = nil unless protection_custom_regex?
    @protection_regex = nil if tag_protection_policy_changed? || tag_protection_pattern_changed?
  end
end
