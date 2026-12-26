# A named, instance-wide row lock for work that must serialize across worker
# pods. Each name gets its own row, so holding one lock never blocks writes to
# unrelated rows such as the AppSetting singleton. The row lock is held until
# the enclosing transaction commits, like any other `with_lock`.
class InstanceLock < ApplicationRecord
  validates :name, presence: true

  def self.with_lock(name, &block)
    lock_row = find_by(name: name) || create_or_find_by!(name: name)
    lock_row.with_lock(&block)
  end
end
