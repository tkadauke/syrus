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
  end
end
