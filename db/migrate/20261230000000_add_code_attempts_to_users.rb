# Counts guesses at the emailed 6-digit codes, so a code dies after a few wrong tries.
class AddCodeAttemptsToUsers < ActiveRecord::Migration[7.2]
  def change
    add_column :users, :reset_password_attempts, :integer, default: 0, null: false
    add_column :users, :email_verification_attempts, :integer, default: 0, null: false
  end
end
