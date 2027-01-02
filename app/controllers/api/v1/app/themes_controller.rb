module Api
  module V1
    module App
      class ThemesController < BaseController
        include PersonalActionGuard

        def index
          themes = Theme.selectable_by(Current.user).order(built_in: :desc, position: :asc, name: :asc)
          render json: { themes: themes.map { |theme| params[:full] == "1" ? editor_payload(theme) : theme.picker_payload } }
        end

        def create
          theme = Theme.new(
            name: theme_attributes[:name],
            slug: unique_slug_for(theme_attributes[:name]),
            owner_user: Current.user,
            built_in: false,
            position: next_position,
            tokens: @action_source ? @action_source.tokens.deep_dup : normalized_tokens(theme_attributes)
          )

          return render_contrast_errors(theme, action: "installing") if theme.contrast_issues.any?

          if theme.save
            @action_receipt&.save!
            render json: { theme: editor_payload(theme) }, status: :created
          else
            render_error("validation_failed", theme.errors.full_messages.to_sentence, status: :unprocessable_content)
          end
        end

        # Scoped to selectable_by so a user can't fetch another user's
        # custom (non-built-in) theme by guessing its id — same visibility
        # rule as #index, just for a single row (e.g. the Style Guide
        # page's ?theme_id= preview). contrast_warnings mirrors preview_theme's
        # non-blocking WCAG AA check so the live preview panel can show the
        # same warnings the chat tool surfaced, without gating the fetch on it.
        def show
          theme = Theme.selectable_by(Current.user).find(params[:id])
          render json: {
            theme: params.key?(:action_account) ? editor_payload(theme) : theme.public_payload,
            contrast_warnings: theme.contrast_warning_messages
          }
        end

        def update
          theme = editable_themes.find(params[:id])
          theme.name = theme_attributes[:name] if theme_attributes[:name].present?
          theme.tokens = merged_tokens(theme, theme_attributes) if token_update?(theme_attributes)

          return render_contrast_errors(theme, action: "saving") if theme.contrast_issues.any?

          if theme.save
            render json: { theme: editor_payload(theme) }
          else
            render_error("validation_failed", theme.errors.full_messages.to_sentence, status: :unprocessable_content)
          end
        end

        def destroy
          theme = editable_themes.find(params[:id])
          fallback = nil

          if Current.user.color_theme_id == theme.id
            fallback = Theme.terracotta
            Current.user.update!(color_theme: fallback)
          end

          theme.destroy!
          render json: { deleted_theme_id: theme.id, fallback_theme_id: fallback&.id }
        end

        def reorder
          raw_ids = params[:ids]
          unless raw_ids.is_a?(Array) && raw_ids.any?
            render_error("validation_failed", "ids is required.", status: :unprocessable_content)
            return
          end

          ids = raw_ids.map { |id| Integer(id, exception: false) }
          if ids.any?(&:nil?)
            render_error("validation_failed", "ids must contain only integers.", status: :unprocessable_content)
            return
          end

          if ids.uniq.size != ids.size
            render_error("validation_failed", "ids must not contain duplicates.", status: :unprocessable_content)
            return
          end

          themes_by_id = editable_themes.where(id: ids).index_by(&:id)
          if themes_by_id.size != ids.size
            render_error("not_found", "One or more themes were not found.", status: :not_found)
            return
          end

          ordered_themes = ids.map { |id| themes_by_id.fetch(id) }
          remaining_themes = editable_themes.where.not(id: ids).order(:position, :name, :id)

          Theme.transaction do
            (ordered_themes + remaining_themes).each_with_index do |theme, position|
              theme.update_columns(position: position, updated_at: Time.current)
            end
          end

          render json: { themes: editable_themes.order(:position, :name, :id).map { |theme| editor_payload(theme) } }
        end

        private

        def editor_payload(theme)
          theme.public_payload.merge(action_revision: Actions::Providers::Personal.revision(theme))
        end

        def personal_action_current?
          return true if action_name == "index"
          if action_name == "reorder"
            expected = editable_themes.order(:id).lock.map { |theme| [ theme.id.to_s, Actions::Providers::Personal.revision(theme) ] }
            return expected.size >= 2 && expected == params[:action_order] && Array(params[:ids]).map(&:to_s).sort == expected.map(&:first).sort
          end

          if action_name == "create"
            @action_source = Theme.selectable_by(Current.user).lock.find_by(id: params[:source_id])
            return false unless reviewed?(@action_source)

            # The guard holds the actor lock through both saves.
            @action_receipt = ThemeActionReceipt.for_submission(Current.user, params[:submission_key])
            return @action_receipt && !ThemeActionReceipt.exists?(submission_digest: @action_receipt.submission_digest)
          end

          scope = action_name == "show" ? Theme.selectable_by(Current.user) : editable_themes
          reviewed?(scope.lock.find_by(id: params[:id]))
        end

        def editable_themes
          Theme.owned_custom_by(Current.user)
        end

        def theme_attributes
          @theme_attributes ||= begin
            source = params[:theme].is_a?(ActionController::Parameters) ? params[:theme] : params
            plain_json(source).with_indifferent_access
          end
        end

        def normalized_tokens(attributes)
          token_payload = attributes[:tokens].presence || attributes.slice(*token_group_keys)
          raw_payload = plain_json(token_payload)
          payload = raw_payload.is_a?(Hash) ? raw_payload.with_indifferent_access : {}
          payload.slice(:light, :dark, *Theme::EXTENDED_TOKEN_GROUPS.keys).transform_values do |value|
            value.is_a?(Hash) ? plain_json(value).stringify_keys : value
          end
        end

        def token_update?(attributes)
          attributes.key?(:tokens) || token_group_keys.any? { |group| attributes.key?(group) }
        end

        def token_group_keys
          [ "light", "dark", *Theme::EXTENDED_TOKEN_GROUPS.keys ]
        end

        def merged_tokens(theme, attributes)
          overrides = normalized_tokens(attributes)
          merged = theme.tokens.deep_dup
          merged["light"] = merge_mode_tokens(merged["light"], overrides[:light]) if overrides.key?(:light)
          merged["dark"] = merge_mode_tokens(merged["dark"], overrides[:dark]) if overrides.key?(:dark)

          Theme::EXTENDED_TOKEN_GROUPS.each_key do |group|
            next unless overrides.key?(group)

            existing = merged[group].is_a?(Hash) ? merged[group] : {}
            supplied = overrides[group]
            merged[group] = supplied.is_a?(Hash) ? existing.merge(supplied) : supplied
          end

          merged
        end

        def merge_mode_tokens(existing, overrides)
          base = existing || {}
          supplied = (overrides || {}).stringify_keys
          Theme::TOKEN_KEYS.index_with { |key| supplied[key].presence || base[key] }.compact
        end

        def next_position
          (editable_themes.maximum(:position) || -1) + 1
        end

        def unique_slug_for(name)
          base = name.to_s.parameterize.presence || "theme"
          candidate = "#{base}-#{Current.user.id}"
          suffix = 1
          while Theme.exists?(slug: candidate)
            suffix += 1
            candidate = "#{base}-#{Current.user.id}-#{suffix}"
          end
          candidate
        end

        def render_contrast_errors(theme, action:)
          issues = theme.contrast_issues
          render json: {
            error: {
              code: "contrast_check_failed",
              message: "Contrast check failed -- fix these before #{action}: #{issues.map { |issue| issue.fetch(:message) }.join('; ')}.",
              issues: issues
            }
          }, status: :unprocessable_content
        end
      end
    end
  end
end
