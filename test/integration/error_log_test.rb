require "test_helper"

# OPS-05 L4: every unhandled exception Rails reports to Rails.error leaves one
# standalone JSON log line marked "event":"app_error", which the host error
# watcher (L5) picks out of the container log. These tests also pin that Rails
# really reports the two paths: an unhandled request exception and a failed
# Solid Queue job.
class ErrorLogTest < ActionDispatch::IntegrationTest
  PASSWORD = "s3cret-password-value".freeze
  AUTHORIZATION = ActionController::HttpAuthentication::Basic.encode_credentials("tonny@timberay.com", TokenFixtures::TONNY_CLI_RAW)
  SECRETS = [ TokenFixtures::TONNY_CLI_RAW, AUTHORIZATION, AUTHORIZATION.split.last, PASSWORD ].freeze
  SECRET_MESSAGE = "token=#{TokenFixtures::TONNY_CLI_RAW} Authorization: #{AUTHORIZATION} password=#{PASSWORD}".freeze

  class FailingJob < ApplicationJob
    def perform
      raise "job boom #{SECRET_MESSAGE}"
    end
  end

  test "an unhandled request exception leaves one standalone app_error line without credentials" do
    log = capture_production_log do
      with_production_exception_handling do
        raise_on_repository_order("request boom #{SECRET_MESSAGE}") do
          get "/v2/_catalog", params: { password: PASSWORD },
                              headers: { "Authorization" => AUTHORIZATION, "X-Request-Id" => "req-l4-test" }
        end
      end
    end

    assert_response :internal_server_error
    entry = single_app_error(log)
    assert_equal(
      { "event" => "app_error", "error_class" => "RuntimeError", "source" => "application.action_dispatch",
        "handled" => false, "request_id" => "req-l4-test" },
      entry
    )
  end

  test "a failed Solid Queue job leaves one standalone app_error line without credentials" do
    log = capture_production_log do
      # Solid Queue runs a claimed job on a pool thread inside
      # wrap_in_app_executor (SolidQueue::Pool#post). A fresh thread keeps the
      # test's own executor from swallowing the report; the tag puts the
      # report inside a tagged logging scope.
      runner = Object.new.extend(SolidQueue::AppExecutor)
      Thread.new do
        Rails.logger.tagged("job-l4-tag") do
          runner.wrap_in_app_executor { ActiveJob::Base.execute(FailingJob.new.serialize) }
        end
      rescue RuntimeError
        nil
      end.join
    end

    entry = single_app_error(log)
    assert_equal(
      { "event" => "app_error", "error_class" => "RuntimeError", "source" => "application.solid_queue",
        "handled" => false, "job_class" => FailingJob.name },
      entry
    )
  end

  test "a handled report leaves no app_error line" do
    log = capture_production_log do
      Rails.error.handle { raise "handled boom" }
    end

    assert_empty app_error_lines(log), log
  end

  private

  # Production logs through a broadcast of ActiveSupport::TaggedLogging with a
  # request_id tag (config/environments/production.rb). Reproduce that logger
  # and run the block inside a tag, so a tag prefix would show up in the line.
  def capture_production_log
    io = StringIO.new
    original = Rails.logger
    Rails.logger = ActiveSupport::BroadcastLogger.new(ActiveSupport::TaggedLogging.logger(io))
    Rails.logger.tagged("req-l4-tag") { yield }
    io.string
  ensure
    Rails.logger = original
  end

  # Production renders the plain 500 page (show_exceptions = :all,
  # consider_all_requests_local = false); the test env re-raises or shows the
  # detailed page instead, and neither reaches the report in
  # ActionDispatch::Executor. Match production so the report path is the real one.
  PRODUCTION_EXCEPTION_HANDLING = {
    "action_dispatch.show_exceptions" => :all,
    "action_dispatch.show_detailed_exceptions" => false
  }.freeze

  def with_production_exception_handling
    env_config = Rails.application.env_config
    original = env_config.slice(*PRODUCTION_EXCEPTION_HANDLING.keys)
    env_config.merge!(PRODUCTION_EXCEPTION_HANDLING)
    yield
  ensure
    env_config.merge!(original)
  end

  def raise_on_repository_order(message)
    Repository.define_singleton_method(:order) { |*| raise message }
    yield
  ensure
    Repository.singleton_class.send(:remove_method, :order)
  end

  def app_error_lines(log)
    log.lines.select { |line| line.include?('"event":"app_error"') }
  end

  # The line must be the JSON document alone (no tag prefix) and carry none of
  # the credentials sent with the request or put in the exception message.
  def single_app_error(log)
    lines = app_error_lines(log)
    assert_equal 1, lines.size, log
    line = lines.first
    assert line.start_with?("{"), "tag prefix on the line: #{line}"
    SECRETS.each { |secret| assert_not_includes line, secret }
    JSON.parse(line)
  end
end
