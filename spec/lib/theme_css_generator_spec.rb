require "rails_helper"
require Rails.root.join("lib/theme_css_generator")
require Rails.root.join("db/seeds/themes")

RSpec.describe ThemeCssGenerator do
  def unsaved_theme(definition)
    Theme.new(slug: definition.fetch(:slug), name: definition.fetch(:name), tokens: definition.fetch(:tokens))
  end

  def scoped_blocks(css, theme)
    [ "", ".dark" ].map do |suffix|
      selector = %(:root[data-theme="#{theme.slug}"]#{suffix})
      css[/#{Regexp.escape(selector)}\s*\{([^}]*)\}/, 1]
    end
  end

  describe ".css_for" do
    it "emits a :root[data-theme] block and a .dark variant per theme, with all persisted tokens" do
      theme = unsaved_theme(Seeds::Themes::DEFINITIONS.first)
      css = described_class.css_for([ theme ])

      expect(css).to include(%(:root[data-theme="#{theme.slug}"] {))
      expect(css).to include(%(:root[data-theme="#{theme.slug}"].dark {))
      Theme::TOKEN_KEYS.each do |key|
        expect(css).to include("--color-#{key}: #{theme.tokens.fetch('light').fetch(key)};")
        expect(css).to include("--color-#{key}: #{theme.tokens.fetch('dark').fetch(key)};")
      end
    end

    it "emits derived semantic aliases inside each scoped theme block" do
      theme = unsaved_theme(Seeds::Themes::DEFINITIONS.first)
      css = described_class.css_for([ theme ])

      Theme::DERIVED_COLOR_TOKENS.each do |key, value|
        expect(scoped_blocks(css, theme)).to all(include("--color-#{key}: #{value};"))
      end
    end

    it "emits a --shiki-* custom property for every Theme::SYNTAX_TOKEN_KEYS entry, in both modes" do
      theme = unsaved_theme(Seeds::Themes::DEFINITIONS.first)
      css = described_class.css_for([ theme ])

      Theme::SYNTAX_TOKEN_KEYS.each do |key|
        expect(css).to include("--shiki-#{key}: #{theme.tokens.fetch('light').fetch(key)};")
        expect(css).to include("--shiki-#{key}: #{theme.tokens.fetch('dark').fetch(key)};")
      end
    end

    it "omits a --shiki-* property when a theme doesn't define that syntax token" do
      definition = Seeds::Themes::DEFINITIONS.first
      tokens = {
        "light" => definition.fetch(:tokens).fetch("light").except("token-keyword"),
        "dark" => definition.fetch(:tokens).fetch("dark").except("token-keyword")
      }
      theme = unsaved_theme(definition.merge(tokens: tokens))

      css = described_class.css_for([ theme ])

      expect(css).not_to include("--shiki-token-keyword:")
    end

    it "emits every extended (non-color) token in both the light and dark scoped blocks, defaulted from Theme::DEFAULT_EXTENDED_TOKENS" do
      theme = unsaved_theme(Seeds::Themes::DEFINITIONS.first)
      css = described_class.css_for([ theme ])

      Theme::DEFAULT_EXTENDED_TOKENS.each_value do |group_tokens|
        group_tokens.each do |key, value|
          expect(scoped_blocks(css, theme)).to all(include("--#{key}: #{value};"))
        end
      end
    end

    it "reflects a theme's stored extended token group overrides instead of the default" do
      definition = Seeds::Themes::DEFINITIONS.first
      theme = unsaved_theme(definition.merge(tokens: definition.fetch(:tokens).merge("shape" => { "radius-panel" => "1rem" })))

      css = described_class.css_for([ theme ])

      expect(scoped_blocks(css, theme)).to all(include("--radius-panel: 1rem;"))
      expect(css).not_to include("--radius-panel: 0.5rem;")
    end

    it "includes a do-not-edit generated file header" do
      css = described_class.css_for([])
      expect(css).to include("GENERATED FILE. Do not edit by hand.")
      expect(css).to include("bin/generate-theme-css")
    end

    it "renders themes in the order given" do
      themes = Seeds::Themes::DEFINITIONS.map { |d| unsaved_theme(d) }
      css = described_class.css_for(themes)

      positions = themes.map { |t| css.index(%(:root[data-theme="#{t.slug}"] {)) }
      expect(positions).to eq(positions.sort)
    end
  end

  describe "the checked-in generated file" do
    it "matches exactly what regenerating from db/seeds/themes.rb would produce" do
      themes = Seeds::Themes::DEFINITIONS.sort_by { |d| d.fetch(:slug) }.map { |d| unsaved_theme(d) }
      expected = described_class.css_for(themes)

      actual = File.read(ThemeCssGenerator::OUTPUT_PATH)
      expect(actual).to eq(expected),
        "app/assets/tailwind/generated/themes.generated.css is stale — run bin/generate-theme-css"
    end
  end
end
