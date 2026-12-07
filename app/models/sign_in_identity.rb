class SignInIdentity < ApplicationRecord
  belongs_to :user

  validates :provider, :subject, presence: true
  validates :subject, uniqueness: { scope: :provider }
end
