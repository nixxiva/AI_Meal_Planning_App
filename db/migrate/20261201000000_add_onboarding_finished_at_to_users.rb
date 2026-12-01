class AddOnboardingFinishedAtToUsers < ActiveRecord::Migration[8.1]
  def change
    add_column :users, :onboarding_finished_at, :datetime
  end
end
