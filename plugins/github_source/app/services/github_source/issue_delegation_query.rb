module GithubSource
  class IssueDelegationQuery
    ADAPTERS = {
      "Mysql2" => "GithubSource::IssueDelegationQuery::Mysql",
      "Trilogy" => "GithubSource::IssueDelegationQuery::Mysql",
      "SQLite" => "GithubSource::IssueDelegationQuery::Sqlite"
    }.freeze

    def self.for(connection)
      ADAPTERS.fetch(connection.adapter_name).constantize.new
    end

    def condition(trigger_label)
      [ sql("?"), trigger_label ]
    end

    def source_condition
      sql("COALESCE(NULLIF(#{source_label}, ''), repositories.trigger_label)")
    end

    private

    def sql(label) = raise NotImplementedError

    class Mysql < self
      private

      def source_label = "JSON_UNQUOTE(JSON_EXTRACT(input_sources.config, '$.trigger_label'))"

      def sql(label)
        "JSON_CONTAINS(labels, JSON_OBJECT('name', #{label}))"
      end
    end

    class Sqlite < self
      private

      def source_label = "json_extract(input_sources.config, '$.trigger_label')"

      def sql(label)
        "EXISTS (SELECT 1 FROM json_each(labels) WHERE json_extract(json_each.value, '$.name') = #{label})"
      end
    end
  end
end
