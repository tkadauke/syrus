require "json"
require "pathname"

module Syrus
  module FormalCoverage
    module_function

    def load(path)
      path = Pathname.new(path)
      return JSON.parse(path.read) if path.file?

      index = JSON.parse(path.join("index.json").read)
      index.merge(
        "areas" => JSON.parse(path.join("areas.json").read),
        "items" => Dir.glob(path.join("items/*.json")).sort.map { |item| JSON.parse(File.read(item)) },
        "needs_you" => JSON.parse(path.join("needs_you.json").read)
      )
    end

    def load_plugin(path)
      path = Pathname.new(path)
      data = JSON.parse(path.join("coverage.json").read)
      split_items = Dir.glob(path.join("coverage/items/*.json")).sort.map { |item| JSON.parse(File.read(item)) }
      data.merge("items" => data.fetch("items", []) + split_items)
    end
  end
end
