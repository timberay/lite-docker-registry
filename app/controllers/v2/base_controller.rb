class V2::BaseController < ActionController::API
  include RepositoryAuthorization

  before_action :set_registry_headers
  before_action :authenticate_v2_basic!, unless: :anonymous_pull_allowed?

  attr_reader :current_user, :current_pat

  rescue_from Registry::BlobUnknown, with: ->(e) { render_error("BLOB_UNKNOWN", e.message, 404) }
  rescue_from Registry::BlobUploadUnknown, with: ->(e) { render_error("BLOB_UPLOAD_UNKNOWN", e.message, 404) }
  rescue_from Registry::ManifestUnknown, with: ->(e) { render_error("MANIFEST_UNKNOWN", e.message, 404) }
  rescue_from Registry::ManifestInvalid, with: ->(e) { render_error("MANIFEST_INVALID", e.message, 400) }
  rescue_from Registry::NameUnknown, with: ->(e) { render_error("NAME_UNKNOWN", e.message, 404) }
  rescue_from Registry::DigestMismatch, with: ->(e) { render_error("DIGEST_INVALID", e.message, 400) }
  rescue_from Registry::DigestInvalid, with: ->(e) { render_error("DIGEST_INVALID", e.message, 400) }
  rescue_from Registry::Unsupported, with: ->(e) { render_error("UNSUPPORTED", e.message, 415) }
  rescue_from Registry::RangeNotSatisfiable, with: ->(e) { render_error("BLOB_UPLOAD_INVALID", e.message, 416) }
  rescue_from Registry::BlobReferenced, with: ->(e) { render_error("BLOB_REFERENCED", e.message, 409) }
  rescue_from Registry::BlobInGracePeriod, with: ->(e) { render_error("DENIED", e.message, 409) }
  rescue_from Registry::TagProtected, with: ->(e) { render_error("DENIED", e.message, 409, detail: e.detail) }
  rescue_from Auth::Unauthenticated, with: ->(_e) { render_v2_challenge }
  rescue_from Auth::ForbiddenAction, with: ->(e) {
    render_error(
      "DENIED",
      "insufficient_scope: #{e.action} privilege required on repository '#{e.repository.name}'",
      403,
      detail: { action: e.action.to_s, repository: e.repository.name }
    )
  }

  def index
    render json: {}
  end

  private

  # GET /v2/ (base#index) is deliberately absent: Docker's legacy client
  # attaches stored credentials only when this ping answers 401 with a
  # challenge, so an anonymous 200 made `docker push` fail after `docker
  # login` and let login accept any password. The cost is that an anonymous
  # (not logged-in) pull from that client stops at "no basic auth credentials".
  ANONYMOUS_PULL_ENDPOINTS = [
    %w[catalog index],
    %w[tags index],
    %w[manifests show],
    %w[blobs show]
  ].freeze

  # Basic credentials with an empty username and password are treated as absent.
  # All other supplied Authorization headers are verified.
  def anonymous_pull_allowed?
    return false unless Rails.configuration.x.registry.anonymous_pull_enabled
    return false unless request.get? || request.head?
    return false if request.authorization.present? && !empty_basic_credentials?
    ANONYMOUS_PULL_ENDPOINTS.include?([ controller_name, action_name ])
  end

  def empty_basic_credentials?
    scheme, _, credentials = request.authorization.partition(" ")
    scheme.casecmp("Basic") == 0 && Base64.strict_decode64(credentials) == ":"
  rescue ArgumentError
    false
  end

  def authenticate_v2_basic!
    result = Auth::V2Credentials.verify(request)
    return render_v2_challenge unless result

    @current_user = result.user
    @current_pat  = result.pat
    result.pat.touch_last_used!
  end

  def render_v2_challenge
    response.headers["WWW-Authenticate"]                = %(Basic realm="Registry")
    response.headers["Docker-Distribution-API-Version"] = "registry/2.0"
    render json: {
      errors: [ {
        code: "UNAUTHORIZED",
        message: "authentication required — generate a Personal Access Token at /settings/tokens; see /help for setup",
        detail: { help_url: help_path }
      } ]
    }, status: :unauthorized
  end

  def set_registry_headers
    response.headers["Docker-Distribution-API-Version"] = "registry/2.0"
  end

  def render_error(code, message, status, detail: {})
    render json: { errors: [ { code: code, message: message, detail: detail } ] }, status: status
  end

  def repo_name
    params[:ns].present? ? "#{params[:ns]}/#{params[:name]}" : params[:name]
  end

  # Validates a content-addressable digest against the OCI/Docker spec format:
  # `<algorithm>:<hex>` where algorithm is one of the registered hash algorithms
  # and the hex portion has the algorithm-specific length.
  # Spec: https://github.com/opencontainers/image-spec/blob/main/descriptor.md#digests
  DIGEST_HEX_LENGTHS = {
    "sha256" => 64,
    "sha512" => 128
  }.freeze

  def validate_digest!(digest)
    raise Registry::DigestInvalid, "digest '#{digest}' is malformed" if digest.blank?

    algorithm, hex = digest.split(":", 2)
    expected_length = DIGEST_HEX_LENGTHS[algorithm]

    unless expected_length && hex && hex.match?(/\A[a-fA-F0-9]+\z/) && hex.length == expected_length
      raise Registry::DigestInvalid, "digest '#{digest}' is malformed"
    end
  end

  def find_repository!
    Repository.find_by!(name: repo_name)
  rescue ActiveRecord::RecordNotFound
    raise Registry::NameUnknown, "repository '#{repo_name}' not found"
  end
end
