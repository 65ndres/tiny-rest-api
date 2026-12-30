require "test_helper"

# Login and emailed-code endpoints stop answering an IP that goes too fast,
# before any password or code is checked (IpRateLimited).
class IpRateLimitsTest < ActionDispatch::IntegrationTest
  def wrong_login
    post "/api/v1/auth/login", params: { email: "nobody@example.com", password: "wrong" }
  end

  test "login answers 429 after 10 tries from one IP" do
    10.times { wrong_login }
    assert_response :unauthorized

    wrong_login
    assert_response :too_many_requests
    assert_equal "Too many attempts. Wait a few minutes and try again.", JSON.parse(response.body)["error"]
  end

  test "the right password is refused too once the IP is over the limit" do
    User.create!(email: "real@example.com", password: "password123", password_confirmation: "password123",
      email_verified_at: Time.current)
    10.times { wrong_login }

    post "/api/v1/auth/login", params: { email: "real@example.com", password: "password123" }
    assert_response :too_many_requests
  end

  test "the limit lifts after the window" do
    10.times { wrong_login }
    travel 4.minutes do
      wrong_login
      assert_response :unauthorized
    end
  end

  test "each endpoint keeps its own count" do
    10.times { wrong_login }

    post "/api/v1/auth/password/verify", params: { email: "nobody@example.com", code: "000000" }
    assert_response :unauthorized
  end

  test "a different IP is not affected" do
    10.times { wrong_login }

    post "/api/v1/auth/login", params: { email: "nobody@example.com", password: "wrong" },
      env: { "REMOTE_ADDR" => "203.0.113.7" }
    assert_response :unauthorized
  end

  test "reset code checks are limited per IP" do
    10.times { post "/api/v1/auth/password/verify", params: { email: "nobody@example.com", code: "000000" } }
    assert_response :unauthorized

    post "/api/v1/auth/password/verify", params: { email: "nobody@example.com", code: "000000" }
    assert_response :too_many_requests
  end

  test "admin login is limited per IP" do
    10.times { post "/admin/login", params: { email: "nobody@example.com", password: "wrong" } }
    assert_response :unprocessable_entity

    post "/admin/login", params: { email: "nobody@example.com", password: "wrong" }
    assert_response :too_many_requests
    assert_includes response.body, "Too many attempts"
  end
end
