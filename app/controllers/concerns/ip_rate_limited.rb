# Per-IP limits on the login and emailed-code endpoints, checked before any
# password or code is looked at.
#
# Counts live in one in-memory store per process. With one web dyno running a
# single Puma process, that's one shared count. Counts reset when the dyno
# restarts; move STORE to Redis before running more than one dyno.
module IpRateLimited
  extend ActiveSupport::Concern

  STORE = ActiveSupport::Cache::MemoryStore.new
  TOO_MANY_REQUESTS = "Too many attempts. Wait a few minutes and try again.".freeze

  class_methods do
    # Rails 7.2 keys rate_limit counters by controller only, so the action is
    # part of the key to give each endpoint its own count.
    def limit_per_ip(action, to:, within:, &on_limit)
      rate_limit to:, within:, only: action, store: STORE,
        by: -> { "#{action_name}:#{request.remote_ip}" },
        with: on_limit || -> { render json: { error: TOO_MANY_REQUESTS }, status: :too_many_requests }
    end
  end
end
