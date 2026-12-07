module Auth
  # Verifies a Registry V2 request's HTTP Basic credentials (email + PAT).
  module V2Credentials
    # @param request [ActionDispatch::Request]
    # @return [Auth::PatAuthenticator::Result, nil] nil when credentials are
    #   missing or do not verify
    def self.verify(request)
      email, raw = ActionController::HttpAuthentication::Basic.user_name_and_password(request)
      PatAuthenticator.new.call(email: email, raw_token: raw)
    rescue Auth::PatInvalid
      nil
    end
  end
end
