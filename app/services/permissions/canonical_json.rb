module Permissions
  module CanonicalJson
    module_function

    def value(object)
      case object
      when Hash then object.to_h { |key, item| [ key.to_s, value(item) ] }.sort.to_h
      when Array then object.map { |item| value(item) }
      when Symbol then object.to_s
      else object
      end
    end
  end
end
