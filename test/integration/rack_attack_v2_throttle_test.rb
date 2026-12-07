require "test_helper"

class RackAttackV2ThrottleTest < ActionDispatch::IntegrationTest
  # rack-attack mutates class-level state (cache.store, enabled); pin to a
  # single worker so we don't race with other tests in this process.
  parallelize(workers: 1)

  setup do
    @original_enabled = Rack::Attack.enabled
    @original_store   = Rack::Attack.cache.store
    @original_limit   = ENV["REGISTRY_V2_WRITE_LIMIT"]
    Rack::Attack.cache.store = ActiveSupport::Cache::MemoryStore.new
    Rack::Attack.enabled = true
    Rack::Attack.reset!

    # Pin the v2 write budget low so the boundary + keying can be exercised in
    # a handful of requests instead of the production default (600).
    ENV["REGISTRY_V2_WRITE_LIMIT"] = "3"

    # Pin the fixed-window key to a single minute so a request loop that
    # straddles a wall-clock minute boundary cannot split the counter and
    # silently grant a fresh budget mid-test.
    travel_to Time.current.beginning_of_minute

    @storage_dir = Dir.mktmpdir
    Rails.configuration.storage_path = @storage_dir
  end

  teardown do
    travel_back
    Rack::Attack.cache.store = @original_store
    Rack::Attack.enabled = @original_enabled
    ENV["REGISTRY_V2_WRITE_LIMIT"] = @original_limit # nil value deletes the key
    FileUtils.rm_rf(@storage_dir)
  end

  test "v2 writes are throttled per authenticated token (limit+1 returns 429 + Retry-After)" do
    tonny = { "REMOTE_ADDR" => "198.51.100.20" }
            .merge(basic_auth_for(pat_raw: TONNY_CLI_RAW, email: "tonny@timberay.com"))

    3.times do |i|
      post "/v2/rack-v2-token-#{i}/blobs/uploads", headers: tonny
      refute_equal 429, response.status, "write #{i + 1} should be within the per-token budget"
    end

    post "/v2/rack-v2-token-final/blobs/uploads", headers: tonny
    assert_equal 429, response.status
    assert_equal "60", response.headers["Retry-After"]
    body = JSON.parse(response.body)
    assert_equal "TOO_MANY_REQUESTS", body.dig("errors", 0, "code")
  end

  test "throttle is keyed on the token, not the IP — a different token from the same IP is fresh" do
    same_ip = "198.51.100.30"
    tonny = { "REMOTE_ADDR" => same_ip }
            .merge(basic_auth_for(pat_raw: TONNY_CLI_RAW, email: "tonny@timberay.com"))
    3.times { |i| post "/v2/rack-v2-tok-a-#{i}/blobs/uploads", headers: tonny }
    post "/v2/rack-v2-tok-a-final/blobs/uploads", headers: tonny
    assert_equal 429, response.status, "tonny's 4th write should be throttled"

    admin = { "REMOTE_ADDR" => same_ip }
            .merge(basic_auth_for(pat_raw: ADMIN_CLI_RAW, email: "admin@timberay.com"))
    post "/v2/rack-v2-tok-b-1/blobs/uploads", headers: admin
    refute_equal 429, response.status,
      "a different token must not share tonny's budget even from the same IP"
  end

  test "unauthenticated v2 writes fall back to a per-IP budget" do
    ip_a = { "REMOTE_ADDR" => "198.51.100.40" } # no Authorization header
    3.times do |i|
      post "/v2/rack-v2-anon-#{i}/blobs/uploads", headers: ip_a
      refute_equal 429, response.status, "anon write #{i + 1} should be within the IP budget"
    end
    post "/v2/rack-v2-anon-final/blobs/uploads", headers: ip_a
    assert_equal 429, response.status, "the 4th unauthenticated write from one IP is throttled"

    ip_b = { "REMOTE_ADDR" => "198.51.100.41" }
    post "/v2/rack-v2-anon-b/blobs/uploads", headers: ip_b
    refute_equal 429, response.status, "a different IP starts a fresh budget"
  end

  test "the same token with differently cased emails shares one budget" do
    ip = { "REMOTE_ADDR" => "198.51.100.50" }
    lower = ip.merge(basic_auth_for(pat_raw: TONNY_CLI_RAW, email: "tonny@timberay.com"))
    upper = ip.merge(basic_auth_for(pat_raw: TONNY_CLI_RAW, email: "TONNY@Timberay.COM"))

    post "/v2/rack-v2-case-0/blobs/uploads", headers: lower
    post "/v2/rack-v2-case-1/blobs/uploads", headers: upper
    post "/v2/rack-v2-case-2/blobs/uploads", headers: lower
    refute_equal 429, response.status, "three writes stay within the token budget"

    post "/v2/rack-v2-case-final/blobs/uploads", headers: upper
    assert_equal 429, response.status,
      "an equivalent email for the same token must not open a second budget"
  end

  test "missing, mismatched and invalid credentials share the address budget" do
    ip = { "REMOTE_ADDR" => "198.51.100.60" }
    attempts = [
      ip, # no Authorization header
      ip.merge(basic_auth_for(pat_raw: TONNY_CLI_RAW, email: "admin@timberay.com")), # token/email mismatch
      ip.merge(basic_auth_for(pat_raw: "oprk_bogus_one", email: "tonny@timberay.com")) # unknown token
    ]
    attempts.each_with_index do |headers, i|
      post "/v2/rack-v2-bad-#{i}/blobs/uploads", headers: headers
      assert_equal 401, response.status, "failed attempt #{i + 1} gets the normal challenge"
      assert_equal %(Basic realm="Registry"), response.headers["WWW-Authenticate"]
    end

    post "/v2/rack-v2-bad-final/blobs/uploads",
         headers: ip.merge(basic_auth_for(pat_raw: "oprk_bogus_two", email: "tonny@timberay.com"))
    assert_equal 429, response.status, "a fourth failed attempt from the address is throttled"
    assert_equal "60", response.headers["Retry-After"]
    assert_equal "TOO_MANY_REQUESTS", JSON.parse(response.body).dig("errors", 0, "code")

    post "/v2/rack-v2-bad-valid/blobs/uploads",
         headers: ip.merge(basic_auth_for(pat_raw: TONNY_CLI_RAW, email: "tonny@timberay.com"))
    refute_equal 429, response.status, "a verified token from the same address has its own budget"
  end

  test "a verified write looks the token up once and records its use once" do
    headers = { "REMOTE_ADDR" => "198.51.100.70" }.merge(basic_auth_for)
    statements = []
    callback = ->(*, payload) { statements << payload[:sql] if payload[:sql].include?("personal_access_tokens") }

    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      post "/v2/rack-v2-usage/blobs/uploads", headers: headers
    end

    assert_equal 202, response.status
    assert_equal 1, statements.count { |sql| sql.start_with?("SELECT") }, statements.inspect
    assert_equal 1, statements.count { |sql| sql.start_with?("UPDATE") && sql.include?("last_used_at") },
      statements.inspect
  end

  test "GET /v2/_catalog is NOT throttled by the v2 write limiter (non-GET scope)" do
    headers = { "REMOTE_ADDR" => "198.51.100.21" }.merge(basic_auth_for)

    10.times do |i|
      get "/v2/_catalog", headers: headers
      refute_equal 429, response.status, "GET request #{i + 1} must not be throttled"
    end
  end
end
