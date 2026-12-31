# Memoizes read-mostly lookups for one block of work that opts in. Confirming
# a chat proposal files every Job of an Epic, starts them, and broadcasts the
# result, and each Job and Workflow on that path read the same repository
# configuration and routing rules again -- several times per Job. Inside
# `with`, such a lookup is computed once; outside it, every lookup runs as it
# always did.
#
# Only memoize what the work inside the block does not change. The memo
# lives on Current, so it never outlives the request or job that opened it.
module RequestLookupMemo
  module_function

  def with
    return yield if active?

    Current.request_lookup_memo = {}
    begin
      yield
    ensure
      Current.request_lookup_memo = nil
    end
  end

  def active?
    !Current.request_lookup_memo.nil?
  end

  # The value of `key` in `namespace`, computed by the block on the first call.
  # A value `keep` rejects is returned but not memoized, so the next call
  # computes it again.
  def fetch(namespace, key, keep: nil)
    memo = Current.request_lookup_memo
    return yield unless memo

    entries = memo[namespace] ||= {}
    return entries[key] if entries.key?(key)

    value = yield
    entries[key] = value if keep.nil? || keep.call(value)
    value
  end

  def forget(namespace)
    Current.request_lookup_memo&.delete(namespace)
  end
end
