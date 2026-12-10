# Writes one JSON log line per exception reported to Rails.error (unhandled
# request exceptions, failed Solid Queue jobs, explicit Rails.error.report calls).
# The host error watcher picks these lines out of the container log by the
# fixed "event":"app_error" field (OPS-05, self-hosted error collection).
#
# Only the exception class and message plus non-secret identifiers are written:
# never the request headers, params or the rest of the error context, so no
# token, Authorization value or password reaches the log through this line.
class ErrorLogSubscriber
  def report(error, handled:, severity:, context:, source: nil)
    Rails.logger.error({
      event: "app_error",
      error_class: error.class.name,
      message: error.message,
      source: source,
      handled: handled,
      request_id: context[:controller]&.request&.request_id,
      job_class: context[:job]&.class&.name
    }.compact.to_json)
  end
end

Rails.error.subscribe(ErrorLogSubscriber.new)
