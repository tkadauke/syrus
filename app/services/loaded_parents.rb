# A reload drops every association the caller had loaded, and so do
# with_lock and lock!, which reload under the lock. Confirming an Epic shares
# one Repository, User and Epic across all of its children, and each child
# then read them again after every reload on its launch path.
#
# Inside RequestLookupMemo.with, LoadedParents.keep runs a block that reloads
# +record+ and puts back the belongs_to records it had loaded, where the
# reloaded row still points at the same parent row: they were read earlier in
# the same request, like everything else that request memoizes. A parent the
# reload moved to another row, or that was not loaded, loads as before.
#
# Outside such a request the block runs as it is, and the record reads its
# parents again: a long-lived record's parents may have changed since it
# loaded them (a user's default provider, a repository's main-branch health),
# and a reload is how its caller asks for them fresh.
module LoadedParents
  module_function

  def keep(record)
    return yield unless RequestLookupMemo.active?

    parents = loaded_parents(record)
    result = yield
    restore(record, parents)
    result
  end

  def loaded_parents(record)
    record.class.reflect_on_all_associations(:belongs_to).filter_map do |reflection|
      next if reflection.polymorphic?

      association = record.association(reflection.name)
      [ reflection, association.target ] if association.loaded? && association.target&.persisted?
    end
  end

  def restore(record, parents)
    parents.each do |reflection, parent|
      association = record.association(reflection.name)
      next if association.loaded?
      next unless record[reflection.foreign_key] == parent[reflection.association_primary_key]

      association.target = parent
    end
  end
end
