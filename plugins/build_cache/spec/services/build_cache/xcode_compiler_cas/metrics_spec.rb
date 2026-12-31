require "rails_helper"

RSpec.describe BuildCache::XcodeCompilerCas::Metrics do
  it "keeps SDK/module coverage separate from useful project task coverage" do
    metrics = described_class.parse(<<~LOG)
      remark: compilation cache hit for SDK module Foundation.swiftmodule
      remark: compilation cache hit for SDK module UIKit.swiftmodule
      remark: compilation cache miss for Sources/App.swift
      remark: compilation cache hit for Sources/Thing.m Objective-C
      remark: compilation cache miss for Sources/helper.cpp clang
    LOG

    expect(metrics["sdk_module"]).to include("hits" => 2, "misses" => 0, "hit_rate" => 100.0)
    expect(metrics["project"]).to include("hits" => 1, "misses" => 2, "hit_rate" => 33.33)
    expect(metrics.dig("categories", "project_objc", "hits")).to eq(1)
  end
end
