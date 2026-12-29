require "strscan"

module DataInvariants
  class Database
    # Deliberately small common SQL subset. Reject ambiguous quoting, comments
    # (including optimizer hints), variables and arbitrary routine calls.
    class Statement
      FORBIDDEN = %w[
        insert update delete merge replace create alter drop truncate grant revoke
        call do execute prepare deallocate set reset use copy load into outfile dumpfile
        lock unlock for share begin start commit rollback savepoint transaction
        analyze vacuum refresh reindex listen notify unlisten discard declare fetch
        move close show explain handler flush kill install uninstall import export
        procedure returning operator collate
      ].to_set.freeze
      BEFORE_PAREN = %w[
        select from join on where having as in exists not and or when then else
        distinct all union by over partition filter with
        count sum avg min max abs round floor ceil coalesce nullif greatest least
        lower upper length char_length concat substring trim date date_trunc
        date_add date_sub datediff extract cast now current_timestamp database
        current_schema unix_timestamp row_number rank dense_rank lag lead
        char utc_timestamp timestampadd timezone json_extract json_unquote json_extract_path_text
      ].to_set.freeze

      def self.compile(sql, binds, top_level: nil, tokens: nil)
        raise Rejected unless String === sql && sql.bytesize <= 65_536 && sql.ascii_only?
        raise Rejected unless Array === binds && binds.all? { |bind| Bind === bind }

        scanner = StringScanner.new(sql)
        output = +""
        previous = nil
        count = 0
        depth = 0
        top_level_select = false
        until scanner.eos?
          if (space = scanner.scan(/\s+/))
            output << space
            next
          end
          raise Rejected if scanner.check(%r{--|/\*|\*/})
          token = scanner.scan(/[a-zA-Z_][a-zA-Z_0-9]*|'(?:[^'\\\x00]|'')*'|[0-9]+|[.,()?=<>!+*%\/-]/)
          raise Rejected unless token

          word = token.downcase
          raise Rejected unless previous || %w[select with].include?(word)
          raise Rejected if FORBIDDEN.include?(word)
          if scanner.check(/\s*\(/) && word.match?(/\A[a-z_]/)
            raise Rejected if previous == "." || !BEFORE_PAREN.include?(word)
          end
          tokens << word if tokens
          top_level << word if top_level && depth.zero?
          depth += 1 if token == "("
          depth -= 1 if token == ")"
          raise Rejected if depth.negative?
          top_level_select = true if depth.zero? && word == "select"
          output << (token == "?" ? yield(count += 1) : token)
          previous = word
        end
        raise Rejected unless top_level_select && depth.zero? && count == binds.size
        output
      end
    end
  end
end
