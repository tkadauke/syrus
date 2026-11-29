# OperationalLogIndex/BrowserErrorIndex memoize table availability per
# process (see app/models/*_index.rb). Many specs manipulate the underlying
# sqlite_master state directly via raw SQL, bypassing the reset hook wired
# into SyrusSearchDatabaseTasks, so reset before every example to keep each
# spec's availability check independent of example run order.
#
# OperationalLogIndex also memoizes when it last ran its freshness
# self-heal (#ensure_fresh!). Left alone, whichever example searched first
# decides whether a later example's search rebuilds the index, so reset that
# memo too.
RSpec.configure do |config|
  config.before do
    OperationalLogIndex.reset_availability_cache!
    OperationalLogIndex.reset_freshness_check!
    BrowserErrorIndex.reset_availability_cache!
  end
end
