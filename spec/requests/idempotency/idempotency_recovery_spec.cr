require "../../spec_helper"
require "../../support/db/test_database"
require "../../support/redis/test_redis"
require "json"

private def recovery_post(path : String, body, key : String? = nil, token : String? = nil) : Nil
  headers = HTTP::Headers{"Content-Type" => "application/json"}
  headers["Idempotency-Key"] = key if key
  headers["Authorization"] = "Bearer #{token}" if token
  post path, headers: headers, body: body.to_json
end

private def recovery_login : JSON::Any
  recovery_post("/v1/auth/login", {email: "owner@example.com", password: "Passw0rd!"})
  response.status_code.should eq 200
  JSON.parse(response.body)
end

private def recovery_count(table : String) : Int64
  TestDatabase.database.scalar("SELECT COUNT(*) FROM #{table}").as(Int64)
end

# Fails the write that records the outcome, after the business operation has run.
private def with_rejected_outcome(&) : Nil
  TestDatabase.database.exec "ALTER TABLE idempotency_keys ADD CONSTRAINT spec_reject_outcome CHECK (response_status IS NULL)"
  yield
  response.status_code.should eq 500
ensure
  TestDatabase.database.exec "ALTER TABLE idempotency_keys DROP CONSTRAINT IF EXISTS spec_reject_outcome"
end

describe "Idempotent request recovery" do
  before_each do
    TestDatabase.migrate!
    TestDatabase.truncate_all!
    TestRedis.clear!
    settings = KemalcrStarter::App.settings
    digest = KemalcrStarter::Infrastructure::Crypto::PasswordHasher.new(settings.password_pepper, settings.password_hash_cost).hash("Passw0rd!")
    users = KemalcrStarter::Infrastructure::DB::UserRepository.new(TestDatabase.database)
    users.create("usr_owner", "owner@example.com", "Owner", digest)
    users.create("usr_invitee", "invitee@example.com", "Invitee", digest)
    KemalcrStarter::Infrastructure::DB::OrganizationRepository.new(TestDatabase.database).create("org_first", "first", "First", "usr_owner")
    KemalcrStarter::Infrastructure::DB::OrganizationMembershipRepository.new(TestDatabase.database).create("mem_owner", "org_first", "usr_owner", "owner")
  end

  {
    {"/v1/organizations", {"name" => "New", "slug" => "new"}, "organizations"},
    {"/v1/organizations/org_first/invitations", {"email" => "invitee@example.com", "role" => "member"}, "organization_memberships"},
    {"/v1/organizations/org_first/api-keys", {"name" => "deploy"}, "api_keys"},
  }.each do |path, body, table|
    it "applies POST #{path} once when recording its outcome fails and the client retries" do
      token = recovery_login["access_token"].as_s
      before = recovery_count(table)
      events = recovery_count("outbox_events")
      with_rejected_outcome { recovery_post(path, body, "retry-1", token) }
      recovery_post(path, body, "retry-1", token)
      response.status_code.should eq 201
      recovery_count(table).should eq before + 1
      recovery_count("outbox_events").should eq events + 1
    end
  end

  it "keeps the session usable when recording a refresh fails and the client retries" do
    refresh_token = recovery_login["refresh_token"].as_s
    with_rejected_outcome { recovery_post("/v1/auth/refresh", {refresh_token: refresh_token}, "refresh-1") }
    recovery_post("/v1/auth/refresh", {refresh_token: refresh_token}, "refresh-1")
    response.status_code.should eq 200
    TestDatabase.database.scalar("SELECT COUNT(*) FROM user_sessions WHERE revoked_at IS NULL").as(Int64).should eq 1
  end

  it "leaves nothing behind when the database session dies before the commit" do
    service = KemalcrStarter::App.idempotency_service
    expect_raises(Exception) do
      service.execute("stopped-1", "POST", "/spec", "usr_owner", "{}") do |connection|
        connection = connection.not_nil!
        KemalcrStarter::App.api_key_service.create_for_actor("usr_owner", "org_first", "deploy", connection)
        TestDatabase.database.exec "SELECT pg_terminate_backend($1)", connection.scalar("SELECT pg_backend_pid()").as(Int32)
        KemalcrStarter::Core::Idempotency::Response.new(status_code: 201, body: "{}")
      end
    end
    recovery_count("idempotency_keys").should eq 0
    recovery_count("api_keys").should eq 0
    recovery_count("outbox_events").should eq 0
    service.execute("stopped-1", "POST", "/spec", "usr_owner", "{}") do |connection|
      KemalcrStarter::App.api_key_service.create_for_actor("usr_owner", "org_first", "deploy", connection)
      KemalcrStarter::Core::Idempotency::Response.new(status_code: 201, body: "{}")
    end.status_code.should eq 201
    recovery_count("api_keys").should eq 1
  end

  it "replays the first outcome when the lock expires while the first request is still running" do
    service = KemalcrStarter::App.idempotency_service
    started = Channel(Nil).new(1)
    release = Channel(Nil).new(1)
    results = Channel(String | Exception).new(2)
    spawn do
      result = service.execute("slow-1", "POST", "/spec", "usr_owner", "{}") do |_connection|
        started.send(nil)
        release.receive
        KemalcrStarter::Core::Idempotency::Response.new(status_code: 201, body: "first")
      end
      results.send(result.body)
    rescue ex
      results.send(ex)
    end
    started.receive
    TestRedis.clear!
    spawn do
      result = service.execute("slow-1", "POST", "/spec", "usr_owner", "{}") do |_connection|
        KemalcrStarter::Core::Idempotency::Response.new(status_code: 201, body: "second")
      end
      results.send(result.body)
    rescue ex
      results.send(ex)
    end
    deadline = Time.monotonic + 5.seconds
    until TestDatabase.database.scalar("SELECT COUNT(*) FROM pg_stat_activity WHERE wait_event = 'transactionid' AND query LIKE '%INTO idempotency_keys%'").as(Int64) > 0
      raise "second request did not wait for the first" if Time.monotonic > deadline
      sleep 10.milliseconds
    end
    release.send(nil)
    [results.receive, results.receive].should eq ["first", "first"]
  end

  it "does not release a lock that another request acquired after expiry" do
    service = KemalcrStarter::App.idempotency_service
    redis = KemalcrStarter::Infrastructure::Redis::ClientManager.client(KemalcrStarter::App.settings.redis_url)
    lock_key = ""
    service.execute("owner-1", "POST", "/spec", "usr_owner", "{}") do |_connection|
      lock_key = redis.keys("idempotency:lock:*").as(Array).first.as(String)
      redis.set(lock_key, "another-owner")
      KemalcrStarter::Core::Idempotency::Response.new(status_code: 201, body: "{}")
    end
    redis.get(lock_key).should eq "another-owner"
  end

  it "does not replay a response recorded for another organization" do
    KemalcrStarter::Infrastructure::DB::OrganizationRepository.new(TestDatabase.database).create("org_second", "second", "Second", "usr_owner")
    KemalcrStarter::Infrastructure::DB::OrganizationMembershipRepository.new(TestDatabase.database).create("mem_second", "org_second", "usr_owner", "owner")
    token = recovery_login["access_token"].as_s
    {"api-keys" => {"name" => "deploy"}, "invitations" => {"email" => "invitee@example.com", "role" => "member"}}.each do |resource, body|
      recovery_post("/v1/organizations/org_first/#{resource}", body, "shared-#{resource}", token)
      response.status_code.should eq 201
      recovery_post("/v1/organizations/org_second/#{resource}", body, "shared-#{resource}", token)
      response.status_code.should eq 409
    end
  end

  it "stores credential-bearing responses encrypted" do
    tokens = recovery_login
    recovery_post("/v1/organizations/org_first/api-keys", {name: "deploy"}, "secret-1", tokens["access_token"].as_s)
    secret = JSON.parse(response.body)["secret"].as_s
    recovery_post("/v1/auth/refresh", {refresh_token: tokens["refresh_token"].as_s}, "secret-2")
    refreshed = JSON.parse(response.body)["refresh_token"].as_s
    stored = TestDatabase.database.query_all("SELECT response_body_ref FROM idempotency_keys", as: String)
    stored.size.should eq 2
    stored.each do |body|
      body.should_not contain secret
      body.should_not contain refreshed
      body.should_not contain "secret"
      body.should_not contain "refresh_token"
    end
  end

  it "treats a key as new after 24 hours and removes only expired keys" do
    token = recovery_login["access_token"].as_s
    path = "/v1/organizations/org_first/api-keys"
    recovery_post(path, {name: "first"}, "expiry-1", token)
    recovery_post(path, {name: "kept"}, "expiry-2", token)
    TestDatabase.database.scalar("SELECT bool_and(expires_at - created_at = INTERVAL '24 hours') FROM idempotency_keys").should eq true
    TestDatabase.database.exec "UPDATE idempotency_keys SET expires_at = NOW() - INTERVAL '1 second' WHERE idempotency_key = 'expiry-1'"
    recovery_post(path, {name: "second"}, "expiry-1", token)
    response.status_code.should eq 201
    JSON.parse(response.body)["name"].as_s.should eq "second"
    recovery_post(path, {name: "second"}, "expiry-1", token)
    JSON.parse(response.body)["name"].as_s.should eq "second"
    recovery_count("api_keys").should eq 3

    repository = KemalcrStarter::Infrastructure::DB::IdempotencyKeyRepository.new(TestDatabase.database)
    TestDatabase.database.exec "UPDATE idempotency_keys SET expires_at = NOW() - INTERVAL '1 second' WHERE idempotency_key = 'expiry-1'"
    repository.delete_expired.should eq 1
    TestDatabase.database.query_all("SELECT idempotency_key FROM idempotency_keys", as: String).should eq ["expiry-2"]
  end

  it "does not run a completed request again when its response cannot be decrypted" do
    token = recovery_login["access_token"].as_s
    path = "/v1/organizations/org_first/api-keys"
    recovery_post(path, {name: "deploy"}, "unreadable-1", token)
    TestDatabase.database.exec "UPDATE idempotency_keys SET response_body_ref = 'v1:unreadable'"
    recovery_post(path, {name: "deploy"}, "unreadable-1", token)
    response.status_code.should eq 409
    recovery_count("api_keys").should eq 1
  end

  it "keeps session family revocation when a reused refresh token is rejected" do
    refresh_token = recovery_login["refresh_token"].as_s
    recovery_post("/v1/auth/refresh", {refresh_token: refresh_token}, "reuse-1")
    response.status_code.should eq 200
    recovery_post("/v1/auth/refresh", {refresh_token: refresh_token}, "reuse-2")
    response.status_code.should eq 409
    TestDatabase.database.scalar("SELECT COUNT(*) FROM user_sessions WHERE revoked_at IS NULL").as(Int64).should eq 0
  end
end
