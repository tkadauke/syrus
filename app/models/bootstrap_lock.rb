class BootstrapLock < ApplicationRecord
  validates :name, presence: true

  # The row exists from the first call on, so look it up first.
  # create_or_find_by! alone made every later caller -- each signup, each
  # runtime relay lease -- fail a unique-index INSERT and roll back a
  # savepoint to get the same row. Two first callers still race safely.
  def self.fetch!(name)
    find_by(name: name) || create_or_find_by!(name: name)
  end
end
