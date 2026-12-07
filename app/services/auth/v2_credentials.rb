module Auth
  # Verifies a Registry V2 request's HTTP Basic credentials (email + PAT).
  #
  # Shared by the Rack::Attack write throttle and V2::BaseController so both
  # judge a request identically. The first call stores its verdict in the Rack
  # env under a non-HTTP_ key (so a client cannot supply it); later calls in
  # the same request reuse it instead of authenticating again.
  module V2Credentials
    ENV_KEY = "lite_docker_registry.v2_credentials".freeze

    # @param request [ActionDispatch::Request]
    # @return [Auth::PatAuthenticator::Result, nil] nil when credentials are
    #   missing or do not verify
    def self.verify(request)
      env = request.env
      return env[ENV_KEY] if env.key?(ENV_KEY)

      env[ENV_KEY] = authenticate(request)
    end

    def self.authenticate(request)
      email, raw = ActionController::HttpAuthentication::Basic.user_name_and_password(request)
      PatAuthenticator.new.call(email: email, raw_token: raw)
    rescue Auth::PatInvalid
      nil
    end
    private_class_method :authenticate
  end
end
