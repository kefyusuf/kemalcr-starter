require "../../spec_helper"
require "../../support/db/test_database"
require "../../support/redis/test_redis"

private def contract_request(method : String, path : String, body = nil, token : String? = nil)
  headers = HTTP::Headers{"Content-Type" => "application/json"}
  headers["Authorization"] = "Bearer #{token}" if token
  payload = body.is_a?(String) ? body : body.try(&.to_json)
  case method
  when "GET"    then get path, headers: headers
  when "POST"   then post path, headers: headers, body: payload
  when "PATCH"  then patch path, headers: headers, body: payload
  when "DELETE" then delete path, headers: headers
  end
end

private def expect_error(status : Int32, code : String)
  response.status_code.should eq status
  error = JSON.parse(response.body)["error"]
  error["code"].as_s.should eq code
  error["request_id"].as_s.should_not be_empty
end

private def contract_owner : {String, String}
  contract_request("POST", "/v1/auth/register", {name: "Owner", email: "owner@example.com", password: "Passw0rd!"})
  token = JSON.parse(response.body)["access_token"].as_s
  contract_request("POST", "/v1/organizations", {slug: "contract", name: "Contract"}, token)
  {token, "/v1/organizations/#{JSON.parse(response.body)["id"].as_s}"}
end

private def configure_operator_token(token : String?) : Nil
  token ? (ENV["OPERATOR_TOKEN"] = token) : ENV.delete("OPERATOR_TOKEN")
  Kemal.config.clear
  Kemal.config.env = "test"
  KemalcrStarter::App.reset_services
  KemalcrStarter::App.configure
  Kemal.config.setup
end

private def with_operator_token(&)
  previous = ENV["OPERATOR_TOKEN"]?
  configure_operator_token("spec-operator")
  yield HTTP::Headers{"X-Operator-Token" => "spec-operator"}
ensure
  configure_operator_token(previous)
end

describe "API error contract" do
  before_each do
    TestDatabase.migrate!
    TestDatabase.truncate_all!
    TestRedis.clear!
  end

  it "returns 404 for an unknown route" do
    contract_request("GET", "/v1/missing")
    expect_error(404, "NOT_FOUND")
    contract_request("POST", "/health")
    expect_error(404, "NOT_FOUND")
  end

  it "returns one 404 error for missing products and webhooks" do
    token, organization = contract_owner
    contract_request("GET", "#{organization}/products/missing", token: token)
    expect_error(404, "NOT_FOUND")
    contract_request("PATCH", "#{organization}/products/missing", {name: "New"}, token)
    expect_error(404, "NOT_FOUND")
    contract_request("DELETE", "#{organization}/products/missing", token: token)
    expect_error(404, "NOT_FOUND")
    contract_request("DELETE", "#{organization}/webhooks/missing", token: token)
    expect_error(404, "NOT_FOUND")
  end

  it "returns 404 for a missing dead letter and 422 for an unknown permission" do
    with_operator_token do |headers|
      post "/events/dead-letter/missing/requeue", headers: headers
      expect_error(404, "NOT_FOUND")
      delete "/rbac/roles/member/permissions/missing", headers: headers
      expect_error(422, "VALIDATION_ERROR")
    end
  end

  it "rejects invalid product list parameters" do
    token, organization = contract_owner
    ["limit=abc", "limit=-1", "offset=-1", "offset=1.5"].each do |query|
      contract_request("GET", "#{organization}/products?#{query}", token: token)
      expect_error(422, "VALIDATION_ERROR")
    end
    contract_request("GET", "#{organization}/products?limit=1&offset=0", token: token)
    response.status_code.should eq 200
  end

  it "rejects invalid product updates and keeps the product unchanged" do
    token, organization = contract_owner
    contract_request("POST", "#{organization}/products", {sku: "A", name: "A", price_cents: 5}, token)
    path = "#{organization}/products/#{JSON.parse(response.body)["id"].as_s}"
    [{"price_cents" => -1}, {"status" => "nonsense"}, {"name" => " "}].each do |body|
      contract_request("PATCH", path, body.to_json, token)
      expect_error(422, "VALIDATION_ERROR")
    end
    contract_request("GET", path, token: token)
    product = JSON.parse(response.body)
    {product["price_cents"].as_i, product["status"].as_s, product["name"].as_s}.should eq({5, "active", "A"})
    contract_request("PATCH", path, {status: "archived"}, token)
    response.status_code.should eq 200
  end

  it "rejects text that PostgreSQL cannot store" do
    token, organization = contract_owner
    contract_request("POST", "#{organization}/products", %({"sku":"A\\u0000","name":"A","price_cents":5}), token)
    expect_error(422, "VALIDATION_ERROR")
  end

  it "rejects registration without a valid email address" do
    ["not-an-email", "a@", "@b", "a b@example.com", "a@b@c"].each do |email|
      contract_request("POST", "/v1/auth/register", {name: "A", email: email, password: "Passw0rd!"})
      expect_error(422, "VALIDATION_ERROR")
    end
  end

  it "rejects invalid checkout return URLs" do
    token, organization = contract_owner
    ["", "not a url", "/relative", "ftp://example.com", "https://"].each do |url|
      contract_request("POST", "#{organization}/billing/checkout", {price_id: "p", success_url: url, cancel_url: "https://example.com"}, token)
      expect_error(422, "VALIDATION_ERROR")
      contract_request("POST", "#{organization}/billing/checkout", {price_id: "p", success_url: "https://example.com", cancel_url: url}, token)
      expect_error(422, "VALIDATION_ERROR")
    end
  end

  it "returns 401 for organization reads without credentials" do
    ["/v1/organizations/any", "/v1/organizations/any/memberships"].each do |path|
      contract_request("GET", path)
      expect_error(401, "AUTH_UNAUTHORIZED")
    end
  end
end
