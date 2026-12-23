require "../../spec_helper"
require "../../support/db/test_database"
require "../../support/redis/test_redis"
require "json"

private def conflict_request(method : String, path : String, body, token : String? = nil) : Nil
  headers = HTTP::Headers{"Content-Type" => "application/json"}
  headers["Authorization"] = "Bearer #{token}" if token
  if method == "PATCH"
    patch path, headers: headers, body: body.to_json
  else
    post path, headers: headers, body: body.to_json
  end
end

private def conflict_count(table : String) : Int64
  TestDatabase.database.scalar("SELECT COUNT(*) FROM #{table}").as(Int64)
end

private def conflict_owner_token : String
  conflict_request("POST", "/v1/auth/login", {email: "owner@example.com", password: "Passw0rd!"})
  response.status_code.should eq 200
  JSON.parse(response.body)["access_token"].as_s
end

private def expect_conflict_without_writes(tables : Array(String), message : String, &) : Nil
  before = tables.map { |table| conflict_count(table) }
  yield
  response.status_code.should eq 409
  error = JSON.parse(response.body)["error"]
  error["code"].as_s.should eq "REQUEST_CONFLICT"
  error["message"].as_s.should eq message
  tables.map { |table| conflict_count(table) }.should eq before
end

describe "Unique value conflicts" do
  before_each do
    TestDatabase.migrate!
    TestDatabase.truncate_all!
    TestRedis.clear!
    settings = KemalcrStarter::App.settings
    digest = KemalcrStarter::Infrastructure::Crypto::PasswordHasher.new(settings.password_pepper, settings.password_hash_cost).hash("Passw0rd!")
    users = KemalcrStarter::Infrastructure::DB::UserRepository.new(TestDatabase.database)
    organizations = KemalcrStarter::Infrastructure::DB::OrganizationRepository.new(TestDatabase.database)
    users.create("usr_owner", "owner@example.com", "Owner", digest)
    users.create("usr_invitee", "invitee@example.com", "Invitee", digest)
    organizations.create("org_first", "first", "First", "usr_owner")
    organizations.create("org_second", "second", "Second", "usr_owner")
    KemalcrStarter::Infrastructure::DB::OrganizationMembershipRepository.new(TestDatabase.database)
      .create("mem_owner", "org_first", "usr_owner", "owner")
  end

  after_each do
    TestDatabase.database.exec "ALTER TABLE organizations DROP CONSTRAINT IF EXISTS spec_reject_organization"
  end

  it "rejects registration with a registered email" do
    expect_conflict_without_writes(["users", "user_sessions", "outbox_events"], "A user with this email already exists.") do
      conflict_request("POST", "/v1/auth/register", {name: "Copy", email: " OWNER@example.com ", password: "Passw0rd!"})
    end
  end

  it "rejects an organization with a used slug" do
    token = conflict_owner_token
    expect_conflict_without_writes(["organizations", "organization_memberships", "outbox_events"], "Organization slug already exists.") do
      conflict_request("POST", "/v1/organizations", {name: "Copy", slug: "first"}, token)
    end
  end

  it "rejects an organization update to a used slug" do
    token = conflict_owner_token
    expect_conflict_without_writes(["outbox_events"], "Organization slug already exists.") do
      conflict_request("PATCH", "/v1/organizations/org_first", {slug: "second"}, token)
    end
    TestDatabase.database.scalar("SELECT slug FROM organizations WHERE id = 'org_first'").should eq "first"
  end

  it "rejects a repeated invitation" do
    token = conflict_owner_token
    invitation = {email: "invitee@example.com", role: "member"}
    conflict_request("POST", "/v1/organizations/org_first/invitations", invitation, token)
    response.status_code.should eq 201
    expect_conflict_without_writes(["organization_memberships", "outbox_events"], "An invitation or membership already exists for this user.") do
      conflict_request("POST", "/v1/organizations/org_first/invitations", invitation, token)
    end
  end

  it "rejects a product with a SKU used in the same organization" do
    token = conflict_owner_token
    product = {sku: "SKU-1", name: "Widget", price_cents: 100, currency: "USD"}
    conflict_request("POST", "/v1/organizations/org_first/products", product, token)
    response.status_code.should eq 201
    expect_conflict_without_writes(["products", "outbox_events"], "A product with this SKU already exists.") do
      conflict_request("POST", "/v1/organizations/org_first/products", product, token)
    end
  end

  it "keeps other database errors as internal errors" do
    token = conflict_owner_token
    TestDatabase.database.exec "ALTER TABLE organizations ADD CONSTRAINT spec_reject_organization CHECK (slug <> 'rejected')"
    conflict_request("POST", "/v1/organizations", {name: "Rejected", slug: "rejected"}, token)
    response.status_code.should eq 500
    JSON.parse(response.body)["error"]["code"].as_s.should eq "INTERNAL_SERVER_ERROR"
  end
end
