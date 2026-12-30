require "test_helper"

# An emailed 6-digit code allows only User::MAX_CODE_ATTEMPTS guesses, so it
# can't be brute-forced through the password reset or signup endpoints.
class Api::V1::CodeAttemptsTest < ActionDispatch::IntegrationTest
  EMAIL = "guess@example.com".freeze
  CODE = "123456".freeze

  def user_with_reset_code
    User.create!(
      email: EMAIL, password: "password123", password_confirmation: "password123",
      email_verified_at: Time.current,
      reset_password_token: CODE, reset_password_sent_at: Time.current
    )
  end

  def unverified_user_with_code
    User.create!(
      email: EMAIL, password: "password123", password_confirmation: "password123",
      email_verification_code: CODE, email_verification_sent_at: Time.current
    )
  end

  def guess_reset(code)
    post "/api/v1/auth/password/verify", params: { email: EMAIL, code: code }
  end

  def guess_signup(code)
    post "/api/v1/auth/signup/verify", params: { email: EMAIL, code: code }
  end

  test "the right reset code works after a few wrong guesses and resets the count" do
    user = user_with_reset_code
    (User::MAX_CODE_ATTEMPTS - 1).times { guess_reset("000000") }
    assert_response :unauthorized

    guess_reset(CODE)
    assert_response :success
    assert_equal 0, user.reload.reset_password_attempts
  end

  test "the reset code dies once the guesses are used up, even for the right code" do
    user = user_with_reset_code
    User::MAX_CODE_ATTEMPTS.times { guess_reset("000000") }
    assert_response :unauthorized

    guess_reset(CODE)
    assert_response :too_many_requests
    assert_equal "Too many wrong tries. Request a new code.", JSON.parse(response.body)["error"]
    assert_nil user.reload.reset_password_token
  end

  test "resetting the password spends guesses too" do
    user = user_with_reset_code
    User::MAX_CODE_ATTEMPTS.times do
      put "/api/v1/auth/password", params: {
        email: EMAIL, code: "000000", password: "newpass123", password_confirmation: "newpass123"
      }
    end
    assert_response :unauthorized

    put "/api/v1/auth/password", params: {
      email: EMAIL, code: CODE, password: "newpass123", password_confirmation: "newpass123"
    }
    assert_response :too_many_requests
    assert user.reload.valid_password?("password123")
  end

  test "a successful reset clears the code and the count" do
    user = user_with_reset_code
    guess_reset("000000")

    put "/api/v1/auth/password", params: {
      email: EMAIL, code: CODE, password: "newpass123", password_confirmation: "newpass123"
    }
    assert_response :success
    user.reload
    assert_nil user.reset_password_token
    assert_equal 0, user.reset_password_attempts
    assert user.valid_password?("newpass123")
  end

  test "the signup code dies once the guesses are used up" do
    user = unverified_user_with_code
    User::MAX_CODE_ATTEMPTS.times { guess_signup("000000") }
    assert_response :unauthorized

    guess_signup(CODE)
    assert_response :too_many_requests
    user.reload
    assert_nil user.email_verification_code
    assert_nil user.email_verified_at
  end

  test "the right signup code works within the guesses" do
    user = unverified_user_with_code
    (User::MAX_CODE_ATTEMPTS - 1).times { guess_signup("000000") }

    guess_signup(CODE)
    assert_response :success
    assert user.reload.email_verified_at.present?
  end
end
