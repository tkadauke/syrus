require "json"
require "pathname"

module Syrus
  module FormalCoverage
    module_function

    def load(path)
      path = Pathname.new(path)
      if path.file?
        coverage = JSON.parse(path.read)
        item_dir = path.dirname.join("coverage/items")
        coverage["items"] = coverage.fetch("items", []) +
          Dir.glob(item_dir.join("*.json")).sort.map { |item| JSON.parse(File.read(item)) }
        return coverage
      end

      index = JSON.parse(path.join("index.json").read)
      index.merge(
        "areas" => JSON.parse(path.join("areas.json").read),
        "items" => Dir.glob(path.join("items/*.json")).sort.map { |item| JSON.parse(File.read(item)) },
        "needs_you" => JSON.parse(path.join("needs_you.json").read)
      )
    end
  end
end
