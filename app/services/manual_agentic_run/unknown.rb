module ManualAgenticRun
  class Unknown < BaseSelection
    def resolve
      error("invalid_base", "base must be one of: #{valid_bases.join(', ')}")
    end
  end
end
