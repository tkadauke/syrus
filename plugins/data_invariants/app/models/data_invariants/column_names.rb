module DataInvariants
  module ColumnNames
    def self.valid?(names)
      names.is_a?(Array) && names.uniq == names &&
        names.all? { |name| name.is_a?(String) && name.match?(/\A[a-zA-Z_][a-zA-Z0-9_]*\z/) }
    end
  end
end
