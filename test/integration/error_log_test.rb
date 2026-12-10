require "test_helper"

# OPS-05 L4: every exception Rails reports to Rails.error leaves one JSON log
# line marked "event":"app_error", which the host error watcher (L5) picks out
# of the container log. These tests also pin that Rails really reports the two
# paths: an unhandled request exception and a failed Solid Queue job.
class ErrorLogTest < ActionDispatch::IntegrationTest
  class FailingJob < ApplicationJob
    def perform
      raise "job boom"
    end
  end

  PASSWORD = "s3cret-password-value".freeze

  test "an unhandled request exception leaves one app_error line without credentials" do
    auth = basic_auth_for

    log = capture_log do
      with_production_exception_handling do
        raise_on_repository_order("request boom") do
          get "/v2/_catalog", params: { password: PASSWORD }, headers: auth.merge("X-Request-Id" => "req-l4-test")
        end
      end
    end

    assert_response :internal_server_error
    lines = app_error_lines(log)
    assert_equal 1, lines.size, log
    entry = JSON.parse(lines.first)
    assert_equal "RuntimeError", entry["error_class"]
    assert_equal "request boom", entry["message"]
    assert_equal "application.action_dispatch", entry["source"]
    assert_equal "req-l4-test", entry["request_id"]
    assert_equal false, entry["handled"]

    [ TONNY_CLI_RAW, auth["Authorization"], auth["Authorization"].split.last, PASSWORD ].each do |secret|
      assert_not_includes lines.first, secret
    end
  end

  test "a failed Solid Queue job leaves one app_error line" do
    log = capture_log do
      # Solid Queue runs a claimed job on a pool thread inside
      # wrap_in_app_executor (SolidQueue::Pool#post). A fresh thread keeps the
      # test's own executor from swallowing the report.
      runner = Object.new.extend(SolidQueue::AppExecutor)
      Thread.new do
        runner.wrap_in_app_executor { ActiveJob::Base.execute(FailingJob.new.serialize) }
      rescue RuntimeError
        nil
      end.join
    end

    lines = app_error_lines(log)
    assert_equal 1, lines.size, log
    entry = JSON.parse(lines.first)
    assert_equal "RuntimeError", entry["error_class"]
    assert_equal "job boom", entry["message"]
    assert_equal "application.solid_queue", entry["source"]
    assert_equal FailingJob.name, entry["job_class"]
  end

  private

  def capture_log
    io = StringIO.new
    original = Rails.logger
    Rails.logger = ActiveSupport::Logger.new(io)
    yield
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
end
