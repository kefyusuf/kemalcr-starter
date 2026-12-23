require "digest/sha256"
require "json"
require "uuid"

module KemalcrStarter
  module Core
    module Idempotency
      record Response,
        status_code : Int32,
        body : String

      class Service
        LOCK_TTL            = 30.seconds
        CLEANUP_INTERVAL    = 1.hour
        RELEASE_LOCK_SCRIPT = "if redis.call('get', KEYS[1]) == ARGV[1] then return redis.call('del', KEYS[1]) else return 0 end"

        def initialize(@settings : Core::Config::Settings, @database : ::DB::Database)
          @repository = Infrastructure::DB::IdempotencyKeyRepository.new(@database)
          @cipher = Infrastructure::Crypto::ResponseCipher.new(@settings.password_pepper)
          @redis = Infrastructure::Redis::ClientManager.client(@settings.redis_url)
        end

        # The block must write through the given connection, so that the key, the business change and the recorded
        # response commit or roll back together. The connection is nil when the request has no idempotency key.
        def execute(idempotency_key : String?, method : String, route_scope : String, actor_id : String, request_body : String, organization_id : String? = nil, &block : ::DB::Connection? -> Response) : Response
          key = idempotency_key.to_s.strip
          return yield nil if key.empty?

          fingerprint = request_fingerprint(method, route_scope, actor_id, request_body, organization_id)
          scope = request_scope(method, route_scope, actor_id)
          lock_key = lock_key_for(scope, key)

          if existing = @repository.find(scope, key)
            return resolve_existing(existing, fingerprint)
          end

          lock_token = UUID.random.to_s
          raise Core::Errors::ConflictError.new("Another request with the same idempotency key is already in progress.") unless acquire_lock(lock_key, lock_token)

          begin
            response = @database.transaction do |txn|
              repository = Infrastructure::DB::IdempotencyKeyRepository.new(txn.connection)
              record_id = generate_id("idem")
              next nil unless repository.claim(record_id, scope, key, fingerprint)

              result = yield txn.connection
              repository.complete(record_id, result.status_code, @cipher.encrypt(result.body, record_id))
              result
            end
            return response if response

            existing = @repository.find(scope, key)
            raise Core::Errors::ConflictError.new("The idempotency key expired during this request. Retry the request.") unless existing
            resolve_existing(existing, fingerprint)
          ensure
            release_lock(lock_key, lock_token)
          end
        end

        def start_cleanup : Nil
          spawn do
            loop do
              begin
                deleted = @repository.delete_expired
                Log.info { "Expired idempotency keys removed: #{deleted}" } if deleted > 0
              rescue ex
                Log.error(exception: ex) { "Idempotency key cleanup failed" }
              end
              sleep CLEANUP_INTERVAL
            end
          end
        end

        private def acquire_lock(lock_key : String, lock_token : String) : Bool
          @redis.set(lock_key, lock_token, ex: LOCK_TTL, nx: true) == "OK"
        rescue
          raise Core::Errors::ConflictError.new("Idempotency is temporarily unavailable.")
        end

        private def release_lock(lock_key : String, lock_token : String) : Nil
          @redis.run({"eval", RELEASE_LOCK_SCRIPT, "1", lock_key, lock_token})
        rescue
        end

        private def resolve_existing(record : Infrastructure::DB::IdempotencyKeyRecord, fingerprint : String) : Response
          raise Core::Errors::ConflictError.new("The idempotency key was already used with a different request payload.") if record.request_fingerprint != fingerprint

          if status_code = record.response_status
            if sealed_body = record.response_body_ref
              body = @cipher.decrypt(sealed_body, record.id)
              raise Core::Errors::ConflictError.new("The request was already completed, but its response can no longer be replayed.") unless body
              return Response.new(status_code: status_code, body: body)
            end
          end

          raise Core::Errors::ConflictError.new("Another request with the same idempotency key is already in progress.")
        end

        private def request_scope(method : String, route_scope : String, actor_id : String) : String
          "#{actor_id}:#{method.upcase}:#{route_scope}"
        end

        private def request_fingerprint(method : String, route_scope : String, actor_id : String, request_body : String, organization_id : String?) : String
          normalized_body = normalize_body(request_body)
          Digest::SHA256.hexdigest([method.upcase, route_scope, actor_id, organization_id, normalized_body].compact.join(":"))
        end

        private def normalize_body(request_body : String) : String
          return "" if request_body.blank?

          JSON.parse(request_body).to_json
        rescue JSON::ParseException
          request_body.strip
        end

        private def lock_key_for(scope : String, idempotency_key : String) : String
          Infrastructure::Redis::ClientManager.namespaced_key(
            "idempotency",
            "lock",
            Digest::SHA256.hexdigest("#{scope}:#{idempotency_key}")
          )
        end

        private def generate_id(prefix : String) : String
          "#{prefix}_#{UUID.random}"
        end
      end
    end
  end
end
