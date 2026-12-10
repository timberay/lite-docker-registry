# Writes one JSON log line per unhandled exception reported to Rails.error
# (unhandled request exceptions, failed Solid Queue jobs). Handled reports are
# skipped. The host error watcher picks these lines out of the container log by
# the fixed "event":"app_error" field (OPS-05, self-hosted error collection).
#
# Only the exception class and non-secret identifiers are written: never the
# exception message, request headers, params or the rest of the error context,
# so no token, Authorization value or password reaches the log through this line.
#
# Logger#<< writes the line as is, bypassing the formatter, so a
# TaggedLogging tag active at report time cannot prefix it: the line stays a
# standalone JSON document.
class ErrorLogSubscriber
  def report(error, handled:, severity:, context:, source: nil)
    return if handled

    line = {
      event: "app_error",
      error_class: error.class.name,
      source: source,
      handled: handled,
      request_id: context[:controller]&.request&.request_id,
      job_class: context[:job]&.class&.name
    }.compact.to_json
    Rails.logger << "#{line}\n"
  end
end

Rails.error.subscribe(ErrorLogSubscriber.new)
