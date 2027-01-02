module Api
  module V1
    module App
      class TagsController < BaseController
        include PersonalActionGuard

        def index
          render json: tags_payload
        end

        def create
          tag = Current.user.tags.new(tag_params)

          if tag.save
            render json: { tag: tag_json(tag, jobs_count: 0), message: I18n.t("api.tags.created") }, status: :created
          else
            render_error("validation_failed", tag.errors.full_messages.to_sentence,
                         status: :unprocessable_content)
          end
        end

        def update
          tag = Current.user.tags.find(params[:id])

          if tag.update(tag_params)
            render json: { tag: tag_json(tag, jobs_count: tag.job_tags.count), message: I18n.t("api.tags.updated") }
          else
            render_error("validation_failed", tag.errors.full_messages.to_sentence,
                         status: :unprocessable_content)
          end
        end

        def destroy
          tag = Current.user.tags.find(params[:id])
          tag.destroy!

          render json: { deleted_id: tag.id, message: I18n.t("api.tags.deleted") }
        end

        private

        def personal_action_current?
          action_name.in?(%w[index create]) || reviewed?(Current.user.tags.lock.find_by(id: params[:id]))
        end

        def tags_payload
          tags = Current.user.tags.ordered.to_a
          tag_counts = JobTag.where(tag_id: tags.map(&:id)).group(:tag_id).count

          {
            palette: Tag::PALETTE.map do |key, colors|
              {
                key: key,
                label: key.titleize,
                bg: colors[:bg],
                text: colors[:text]
              }
            end,
            tags: tags.map { |tag| tag_json(tag, jobs_count: tag_counts.fetch(tag.id, 0)) }
          }
        end

        def tag_json(tag, jobs_count:)
          {
            id: tag.id,
            name: tag.name,
            color: tag.color,
            jobs_count: jobs_count,
            created_at: tag.created_at.iso8601,
            updated_at: tag.updated_at.iso8601
          }
        end

        def tag_params
          params.expect(tag: [ :name, :color ])
        end
      end
    end
  end
end
