# App::DashboardChromeCache coalesces count-revision writes with a
# process-local memo. Specs swap Rails.cache per example, so a memo left by a
# previous example would suppress the first write into the new store.
RSpec.configure do |config|
  config.before { App::DashboardChromeCache.reset_coalescing! }
end
