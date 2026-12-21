require "json"
require "pathname"

module Syrus
  module FormalCoverage
    module_function

    def load(path)
      path = Pathname.new(path)
      if path.file?
        coverage = JSON.parse(path.read)
        split_items = load_items(path.dirname.join("coverage/items"))
        return coverage.merge("items" => coverage.fetch("items", []) + split_items)
      end

      index = JSON.parse(path.join("index.json").read)
      index.merge(
        "areas" => JSON.parse(path.join("areas.json").read),
        "items" => load_items(path.join("items")),
        "needs_you" => JSON.parse(path.join("needs_you.json").read)
      )
    end

    def load_items(path)
      Dir.glob(Pathname.new(path).join("*.json")).sort.map { |item| JSON.parse(File.read(item)) }
    end

    def load_plugin(path)
      load(Pathname.new(path).join("coverage.json"))
    end
  end
end
