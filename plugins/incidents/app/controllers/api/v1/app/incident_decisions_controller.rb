module Api
  module V1
    module App
      class IncidentDecisionsController < Syrus::Host::AppController
        TOKEN_ACTIONS = %w[index show options preview file create preview_attachment attach participants participate
                           timeline publish respond review draft_review request_review].freeze
        before_action :require_writer, if: :writer_action?
        before_action :require_human, unless: :writer_action?

        rescue_from ::Incidents::Decisions::Forbidden do
          render_error("forbidden", I18n.t("incidents.forbidden"), status: :forbidden)
        end
        rescue_from ::Incidents::Decisions::Conflict do
          render_error("decision_conflict", I18n.t("incidents.conflict"), status: :conflict)
        end
        rescue_from ::Incidents::Decisions::Invalid, ActiveRecord::RecordInvalid do
          render_error("invalid_request", I18n.t("incidents.invalid"), status: :unprocessable_content)
        end

        def related
          raise ::Incidents::Decisions::Forbidden unless ::Incidents::ActionProvider.filing?(@user)

          query = params.require(:query)
          raise ::Incidents::Decisions::Invalid unless query.is_a?(String) && query.length <= 256

          facts = ::Incidents::SearchFacts.new(@user)
          render json: { incidents: ::Incidents::RelatedIncidents.new(facts, query:).page(facts.policy.scope, limit: 20) }
        end

        def invitation
          render json: ::Incidents::Invitations.new(params[:id]).submit(**params.permit(:user_id, :request_id, :accept).to_h.symbolize_keys)
        end

        def preferences
          repositories = ::Incidents::Policy.new(@user).repositories.order(:owner, :name).to_a
          preference = ::Incidents::Preference.for(@user)
          render json: { repositories: repositories.map { |repo| { id: repo.id, slug: repo.slug } },
            repository_ids: preference.repository_ids & repositories.map(&:id),
            levels: preference.levels, channels: preference.channels }
        end

        def save_preferences
          ::Incidents::Preference.for(@user).save_choices!(params, ::Incidents::Policy.new(@user).repositories)
          preferences
        end

        def review
          render json: ::Incidents::Reviews.new(params[:id]).read(before: params[:before])
        end

        def draft_review
          render json: ::Incidents::Reviews.new(params[:id]).save(fields: review_payload.to_h["fields"], **review_arguments)
        end

        def request_review
          render json: ::Incidents::Reviews.new(params[:id]).request(review_revision: review_payload.require(:review_revision),
            follow_up_id: review_payload[:follow_up_id], **review_arguments)
        end

        def work
          id = Integer(params[:link_id], 10) if params[:link_id]
          render json: ::Incidents::Work.new(params[:id]).list(link_id: id)
        rescue ArgumentError, TypeError
          raise ::Incidents::Decisions::Invalid
        end

        def link_work
          args = params.permit(:target_type, :target_ref, :relationship, :certainty, :rationale, :show_recovery).to_h.symbolize_keys
          render json: ::Incidents::Work.new(params[:id]).link(**args)
        rescue ArgumentError
          raise ::Incidents::Decisions::Invalid
        end

        def disposition
          args = params.permit(:link_id, :follow_up_id, :replacement_job_id, :disposition, :owner_user_id, :due_on, :rationale).to_h.symbolize_keys
          render json: ::Incidents::FollowUps.new(params[:id]).decide(**args)
        rescue ArgumentError
          raise ::Incidents::Decisions::Invalid
        end

        def unlink_work
          render json: ::Incidents::Work.new(params[:id]).unlink(link_id: params[:link_id])
        end

        def backlinks
          type = params.require(:target_type)
          scope = ::Incidents::Policy.new(@user)
          resolver = ::Incidents::WorkTargets.new(@user, scope)
          if params.key?(:target_refs)
            refs = params.require(:target_refs)
            raise ::Incidents::Decisions::Invalid unless refs.is_a?(String) && refs.match?(/\A[1-9]\d{0,17}(?:,[1-9]\d{0,17}){0,99}\z/)

            targets = resolver.resolve_many(type, refs.split(","))
          else
            ref = params.require(:target_ref)
            target = resolver.resolve(type, ref) || raise(ActiveRecord::RecordNotFound)
            targets = { ref => target }
          end
          incoming = ::Incidents::Work.backlinks_by_ref(scope, type, targets.keys)
          results = targets.to_h do |id, resource|
            [ id, backlink_payload(type, id, resource, incoming.fetch(id, [])) ]
          end
          render json: params.key?(:target_refs) ? { targets: results } : results.fetch(ref)
        end

        def linked_incidents
          records = ::Incidents::ChatLink.context(@user, params[:group_id]).order(id: :desc)
          render json: { incidents: records.map { |row|
            { display_id: row.display_id, title: ::Incidents::SharedText.redact(row.title), level: row.level, web_path: row.web_path }
          } }
        end

        def chat
          render json: ::Incidents::GroupChat.new(params[:id]).status
        end

        def connect_chat
          render json: ::Incidents::GroupChat.new(params[:id]).connect(group_id: params[:group_id],
            member_id: params[:member_id], idempotency_key: params[:idempotency_key])
        end

        def chat_messages
          before = Integer(params[:before], 10) if params[:before]
          render json: ::Incidents::GroupChat.new(params[:id]).choices(before: before)
        rescue ArgumentError, TypeError
          raise ::Incidents::Decisions::Invalid
        end

        def chat_preview
          render json: ::Incidents::GroupChat.new(params[:id]).preview(message_id: params[:message_id], attachment_id: params[:attachment_id])
        end

        def promote
          render json: ::Incidents::GroupChat.new(params[:id]).promote(message_id: params[:message_id],
            attachment_id: params[:attachment_id], revision: params[:revision], confirmed: params[:confirmed])
        end

        def graph_card
          incident_id, pairs = Syrus::Host::McpTools.private_card_reference(params[:chat_id], "incidents.graphs", params[:token])
          raise ActiveRecord::RecordNotFound unless incident_id

          incident = ::Incidents::Policy.new(@user).find!(incident_id)
          roots = ::Incidents::TimelineEntry.where(incident: incident).where.not(body: nil).select(:id)
          visible = ::Incidents::GraphSnapshot.where(timeline_entry_id: roots)
          links = visible.where([ :timeline_entry_id, :version ] => pairs).pluck(:timeline_entry_id, :version) unless pairs.empty?
          render json: { incident: incident.display_id, links: pairs & Array(links) }
        end

        def graphs
          render json: ::Incidents::Graphs.new(params[:id]).list(pinned: params[:pinned] == "1", before: params[:before], graph: params[:graph], version: params[:version])
        end

        def create_graph
          raise ::Incidents::Decisions::Invalid unless request.media_type == "application/json" && request.raw_post.bytesize <= 600_000

          # Rails removes null array members from params. Preserve explicit gaps.
          # Keep the original decimal magnitude until underflow has been checked.
          body = JSON.parse(request.raw_post, decimal_class: BigDecimal)
          raise ::Incidents::Decisions::Invalid unless body.is_a?(Hash)

          render json: ::Incidents::Graphs.new(params[:id]).publish_graph(body["payload"])
        rescue JSON::ParserError
          raise ::Incidents::Decisions::Invalid
        end

        def media
          before = Integer(params[:before], 10) if params[:before]
          render json: ::Incidents::Media.new(params[:id]).list(before: before)
        rescue ArgumentError, TypeError
          raise ::Incidents::Decisions::Invalid
        end

        def upload
          service = ::Incidents::Media.new(params[:id])
          file = params[:payload]
          raise ::Incidents::Decisions::Invalid unless file.is_a?(ActionDispatch::Http::UploadedFile) && file.size <= ::Incidents::MediaFile::LIMIT

          parent = Integer(params[:parent_id], 10) if params[:parent_id]
          render json: service.publish_file(::Incidents::MediaFile.new(file.original_filename, file.read),
            body: params[:body], idempotency_key: params[:idempotency_key], parent_id: parent, response_revision: params[:response_revision])
        rescue ArgumentError, TypeError
          raise ::Incidents::Decisions::Invalid
        end

        def download
          upload = ::Incidents::Media.new(params[:id]).find(Integer(params[:media_id], 10))
          blob = upload.file.blob
          response.headers["X-Content-Type-Options"] = "nosniff"
          response.headers["Content-Security-Policy"] = "default-src 'none'; sandbox"
          if params[:preview] == "1" && blob.image?
            send_data ::Incidents::MediaFile.thumbnail(blob.download), type: "image/png", disposition: "inline"
          elsif params[:preview] == "1" && blob.video?
            send_clip(blob)
          else
            send_data blob.download, filename: blob.filename.to_s, type: "application/octet-stream", disposition: "attachment"
          end
        rescue ArgumentError, TypeError, ActiveStorage::FileNotFoundError
          head :not_found
        end

        def timeline
          entry = Integer(params[:entry_id], 10) if params[:entry_id]
          render json: ::Incidents::Timeline.new(params[:id]).page(
            before: params[:before], comments: params[:comments] == "1", digest: params[:digest] == "1", entry_id: entry)
        rescue ArgumentError, TypeError
          raise ::Incidents::Decisions::Invalid
        end

        def publish
          args = params.permit(:operation, :body, :parent_id, :entry_id, :version, :occurred_at, :reason, :response_revision).to_h
          render json: ::Incidents::Timeline.new(params[:id]).publish!(**args.symbolize_keys)
        rescue ArgumentError
          raise ::Incidents::Decisions::Invalid
        end

        def respond
          team = ::Incidents::Participation.new(params[:id])
          args = params.permit(:operation, :rationale, :evidence, :revision, :idempotency_key, proposal: {}).to_h
          render json: team.response!(**args.symbolize_keys.with_defaults(proposal: {}))
        rescue ArgumentError
          raise ::Incidents::Decisions::Invalid
        end

        def participants
          team = ::Incidents::Participation.new(params[:id])
          extra = Syrus::Host::Current.interactive_user ? ::Incidents::Invitations.new(params[:id]).options : {}
          render json: team.roster.merge(team.options).merge(extra)
        end

        def participate
          team = ::Incidents::Participation.new(params[:id])
          args = request.request_parameters.symbolize_keys.except(:operation, :incident_decision)
          operation = params.require(:operation)
          if operation == "preview"
            raise ::Incidents::Decisions::Invalid unless args.keys == [ :repository_id ]

            render json: team.preview(**args)
          else
            render json: team.change!(operation, **args)
          end
        end

        def index
          incident = ::Incidents::Policy.new(@user).find!(params[:incident_id]) if params[:incident_id].present?
          page = ::Incidents::DecisionPage.new(@user, incident: incident, before: params[:before], history: params[:history] == "1",
            pending: params[:pending] == "1", reviewable: params[:reviewable] == "1")
          ids = page.rows.filter_map { |row| row.proposal["canonical_id"] }
          @destination_titles = ::Incidents::Policy.new(@user).scope.where(id: ids).pluck(:id, :title).to_h
          @review_visibility = ::Incidents::Reviews::Visibility.new(page.rows.map(&:proposal), @user)
          rows = page.rows.map { |row| serialize(row, eligible: page.eligible?(row), decision: page.decision_for(row)) }
          render json: { decisions: rows, state: incident&.decision_state, next_before: page.next_before }
        end

        def options
          repos = ::Incidents::Policy.new(@user).repositories.where(id: Syrus::Host::RepositoryRecord.writable_by(@user).select(:id))
          members = ::Incidents::Filing.leads(repos.ids)
          render json: { user_id: @user.id, leads: members,
            repositories: repos.order(:owner, :name).map { |repo| { id: repo.id, slug: repo.slug } } }
        end

        def show
          row = ::Incidents::DecisionRequest.find_by!(action: %w[file expand_audience merge resolve reopen sign_off draft_review complete update mitigate reactivate activate], id: params[:id])
          raise ::Incidents::Decisions::Forbidden unless row.policy.visible?(@user)

          decision = serialize(row.filed_revision(@user))
          if (source = row.incident)
            decision[:source] = { display_id: source.display_id, title: ::Incidents::SharedText.redact(source.title), web_path: source.web_path }
          end
          render json: { decision: decision }
        end

        def preview
          render json: filing.preview
        end

        def preview_attachment
          render json: attachment.preview
        end

        def attach
          event = attachment.attach!(revision: params.require(:revision), key: params.require(:idempotency_key))
          render json: { event: event.attribution }
        end

        def file
          event = filing.file!(revision: params.require(:revision), key: params.require(:idempotency_key),
            replaces_id: params[:replaces_id], replaces_revision: params[:replaces_revision])
          render json: { event: event.attribution, request_id: event.decision_request_id }
        end

        def create
          attrs = params.expect(proposal: {}).to_h
          incident = ::Incidents::Policy.new(@user).find!(params[:incident_id]) if params[:incident_id].present?
          row = ::Incidents::Decisions.propose!(action: params.require(:operation), proposal: attrs,
            incident_id: incident&.id, rationale: params.require(:rationale), evidence: params.require(:evidence),
            idempotency_key: params.require(:idempotency_key), preview_revision: params[:preview_revision])
          render json: { decision: serialize(row) }
        end

        def decide
          event = ::Incidents::Decisions.decide!(id: params[:id], revision: params.require(:revision),
            outcome: params.require(:outcome), reason: params[:reason], acknowledge_restricted: params[:acknowledge_restricted])
          render json: { event: event.attribution }
        end

        private

        def review_payload
          @review_payload ||= params.expect(payload: {})
        end

        def review_arguments
          %i[revision rationale evidence idempotency_key].index_with { |key| review_payload.require(key) }
        end

        def backlink_payload(type, ref, target, incoming)
          links = incoming.map do |row|
            label = [ row[:display_id], row[:title], I18n.t("incidents.relations.#{row[:relationship]}"),
              (I18n.t("incidents.relations.#{row[:certainty]}") if row[:certainty]) ].compact.join(" · ")
            { label: label, path: row[:path] }
          end
          if %w[job failure].include?(type)
            query = { from: type, ref: ref, repo: target[:repository_id] }.compact.to_query
            actions = [
              { label: I18n.t("incidents.link"), path: "/incidents?#{query}&link=1" },
              { label: I18n.t("incidents.propose"), path: "/incidents?#{query}" }
            ]
            return { links: links, actions: actions } if type == "job"

            links.concat(actions)
          end
          { links: links }
        end

        def send_clip(blob)
          response.headers["Accept-Ranges"] = "bytes"
          ranges = Rack::Utils.byte_ranges(request.env, blob.byte_size, max_ranges: 1)
          return send_data(blob.download, type: blob.content_type, disposition: "inline") unless ranges

          if ranges.empty?
            response.headers["Content-Range"] = "bytes */#{blob.byte_size}"
            return head :range_not_satisfiable
          end

          range = ranges.first
          response.headers["Content-Range"] = "bytes #{range.begin}-#{range.end}/#{blob.byte_size}"
          send_data blob.download_chunk(range), type: blob.content_type, disposition: "inline", status: :partial_content
        end

        def attachment
          ::Incidents::EvidenceAttachment.new(reference: params.require(:incident_id), evidence: params.require(:evidence),
            replaces_id: params[:replaces_id], replaces_revision: params[:replaces_revision])
        end

        def filing
          source = params.permit(:from, :ref, :relation).to_h if params[:from]
          ::Incidents::Filing.new(proposal: params.expect(proposal: {}).to_h, source: source,
            rationale: params.require(:rationale), evidence: params.require(:evidence))
        end

        def writer_action?
          TOKEN_ACTIONS.include?(action_name) || (action_name == "decide" && params[:outcome] == "withdrawn")
        end

        def require_writer
          response.headers["Cache-Control"] = "private, no-store"
          @user = ::Incidents::Decisions.writer!.user
        end

        def require_human
          response.headers["Cache-Control"] = "private, no-store"
          @user = ::Incidents::Decisions.human!
        end

        def serialize(row, eligible: row.policy.eligible?(@user), decision: row.decision)
          data = ::Incidents::SharedText.fields(row.slice(:id, :action, :revision, :rationale, :evidence))
          preview = row.audience_preview || {}
          data[:proposal] = ::Incidents::SharedText.fields(row.proposal.except("repository_ids", "repository_id", "canonical_id"))
            .merge(::Incidents::SharedText.fields(preview.except("repositories")))
          if row.action == "sign_off"
            data[:proposal] = (@review_visibility || ::Incidents::Reviews::Visibility.new([ row.proposal ], @user)).fields(row.proposal)
          end
          if (destination = row.proposal["canonical_id"])
            title = @destination_titles ? @destination_titles[destination] : ::Incidents::Policy.new(@user).scope.find(destination).title
            raise ActiveRecord::RecordNotFound unless title
            data[:proposal]["canonical_title"] = ::Incidents::SharedText.redact(title)
          end
          data[:repository_ids] = row.proposal["repository_ids"] if row.action == "file"
          data[:repositories] = preview["repositories"]
          data[:requester] = row.requester.attribution
          data[:decision] = decision&.attribution
          data[:can_decide] = !decision && eligible && Syrus::Host::Current.api_user.nil?
          data[:can_withdraw] = !decision && row.requester.withdrawable_by?(@user)
          data
        end
      end
    end
  end
end
