# This configuration file will be evaluated by Puma. The top-level methods that
# are invoked here are part of Puma's configuration DSL. For more information
# about methods provided by the DSL, see https://puma.io/puma/Puma/DSL.html.

# Puma thread pool configuration.
# For registry workloads (blob uploads/downloads), higher thread counts
# help handle concurrent push/pull operations. RAILS_MAX_THREADS is the only
# setting: config/database.yml sizes the connection pool from the same value.
threads_count = ENV.fetch("RAILS_MAX_THREADS", 16).to_i
threads threads_count, threads_count

# Worker processes for production. Each worker runs in a separate process.
workers ENV.fetch("PUMA_WORKERS", ENV.fetch("WEB_CONCURRENCY", 2)).to_i

# Specifies the `port` that Puma will listen on to receive requests; default is 3000.
port ENV.fetch("PORT", 3000)

# Allow puma to be restarted by `bin/rails restart` command.
plugin :tmp_restart

# Run the Solid Queue supervisor inside of Puma for single-server deployments.
plugin :solid_queue if ENV["SOLID_QUEUE_IN_PUMA"]

# Specify the PID file. Defaults to tmp/pids/server.pid in development.
# In other environments, only set the PID file if requested.
pidfile ENV["PIDFILE"] if ENV["PIDFILE"]
