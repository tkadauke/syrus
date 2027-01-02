module FrontendLocaleHelpers
  def locale_leaves(value, path = [])
    return { path.join(".") => value } unless value.is_a?(Hash)

    value.each_with_object({}) do |(key, child), leaves|
      leaves.merge!(locale_leaves(child, path + [ key ]))
    end
  end
end
