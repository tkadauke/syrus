module Api
  module V1
    module App
      class SmartFoldersController < BaseController
        def create
          subject_type = smart_folder_subject
          tree = parsed_filter_tree
          filter_ast = ::Filters::Ast.parse(tree || legacy_filter_tree(subject_type))
          filter = ::Filters::Ast.serialize(filter_ast)

          if empty_filter?(filter_ast)
            render_error("validation_failed", "Choose at least one filter before saving a smart folder.", status: :unprocessable_content)
            return
          end

          folder = Current.user.smart_folders.new(
            name: smart_folder_params[:name],
            kind: "user_defined",
            subject_type: subject_type,
            filter: filter,
            position: next_position(subject_type)
          )

          if folder.save
            render json: {
              message: "Smart folder saved.",
              redirect_to: dashboard_path_for(subject_type, smart_folder_id: folder.id),
              smart_folder: smart_folder_json(folder)
            }, status: :created
          else
            render_error("validation_failed", folder.errors.full_messages.to_sentence, status: :unprocessable_content)
          end
        rescue ArgumentError => e
          render_error("validation_failed", "Couldn't save filter: #{e.message}", status: :unprocessable_content)
        end

        def update
          smart_folder = Current.user.smart_folders.where(subject_type: SmartFolder.subject_types).find(params[:id])
          tree = parsed_filter_tree
          attributes = smart_folder_params.to_h

          if tree
            filter_ast = ::Filters::Ast.parse(tree)
            if empty_filter?(filter_ast)
              render_error("validation_failed", "Choose at least one filter before saving a smart folder.", status: :unprocessable_content)
              return
            end

            attributes[:filter] = ::Filters::Ast.serialize(filter_ast)
          end

          if smart_folder.update(attributes)
            render json: { message: "Smart folder updated.", smart_folder: smart_folder_json(smart_folder) }
          else
            render_error("validation_failed", smart_folder.errors.full_messages.to_sentence,
                         status: :unprocessable_content)
          end
        rescue ArgumentError => e
          render_error("validation_failed", "Couldn't save filter: #{e.message}", status: :unprocessable_content)
        end

        def destroy
          smart_folder = Current.user.smart_folders.where(subject_type: SmartFolder.subject_types).find(params[:id])
          smart_folder.destroy!

          render json: { message: "Smart folder deleted.", deleted_id: smart_folder.id }
        end

        private

        def smart_folder_json(folder)
          {
            id: folder.id,
            name: folder.name,
            position: folder.position,
            filter: folder.filter
          }
        end

        def smart_folder_params
          params.expect(smart_folder: [ :name, :position ])
        end

        def smart_folder_subject
          subject = params[:subject_type].to_s.presence || "job"
          raise ActiveRecord::RecordNotFound unless SmartFolder.subject_types.include?(subject)

          subject
        end

        SUBJECT_DASHBOARD_ROUTE = {
          "admin_user"      => :admin_users_path,
          "admin_queue"     => :admin_queue_root_path,
          "workflow"        => :dashboard_workflows_path,
          "epic"            => :dashboard_epics_path,
          "spawned_process" => :admin_processes_path,
          "repository"      => :repositories_path
        }.freeze

        SUBJECT_LEGACY_FILTER = {
          "admin_user"      => ->(params, user) { Admin::Users::Filter.from_params(params, user: user).to_h },
          "admin_queue"     => ->(params, _)    { Admin::Queue::Filter.from_params(params, tab: :active).to_h },
          "workflow"        => ->(params, _)    { Workflows::Filter.from_params(params).to_h },
          "epic"            => ->(params, _)    { Epics::Filter.from_params(params).to_h },
          "spawned_process" => ->(params, _)    { Admin::SpawnedProcesses::Filter.from_params(params).to_h },
          "repository"      => ->(params, _)    { Repositories::Filter.from_params(params).to_h }
        }.freeze

        DEFAULT_LEGACY_FILTER = ->(params, _) { Jobs::Filter.from_params(params).to_h }

        def dashboard_path_for(subject_type, **query)
          plugin_path = SmartFolder.path_for_subject(subject_type, **query)
          return plugin_path if plugin_path.present?

          route = SUBJECT_DASHBOARD_ROUTE.fetch(subject_type, :dashboard_jobs_path)
          send(route, query)
        end

        def legacy_filter_tree(subject_type)
          SUBJECT_LEGACY_FILTER.fetch(subject_type, DEFAULT_LEGACY_FILTER).call(params, Current.user)
        end

        def parsed_filter_tree
          raw = params[:filter]
          return nil if raw.blank?

          JSON.parse(raw)
        rescue JSON::ParserError
          nil
        end

        def next_position(subject_type)
          (Current.user.smart_folders.where(subject_type: subject_type).maximum(:position) || -1) + 1
        end

        def empty_filter?(filter_ast)
          filter_ast.is_a?(::Filters::Ast::AndNode) && filter_ast.children.empty?
        end
      end
    end
  end
end
