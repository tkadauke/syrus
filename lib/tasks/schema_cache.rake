namespace :syrus do
  namespace :schema_cache do
    desc "Dump the schema cache of every Rails-managed database (never fails)"
    task dump: :environment do
      dumped = Syrus::SchemaCache.dump!
      puts "[schema_cache] dumped #{dumped.size} schema cache file(s): #{dumped.join(", ")}"
    end
  end
end
