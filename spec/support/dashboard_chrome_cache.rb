# App::DashboardChromeCache coalesces count-revision writes with a
# process-local memo. Specs swap Rails.cache per example, so a memo left by a
# previous example would suppress the first write into the new store.
require_relative "spec_world"

SpecWorld.part(:dashboard_chrome_cache) { App::DashboardChromeCache.reset_coalescing! }
