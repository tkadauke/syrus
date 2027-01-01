class NavigationFavorite < ApplicationRecord
  belongs_to :user
  validates :owner, :target_id, presence: true
  validates :position, numericality: { only_integer: true, greater_than: 0 }
end
