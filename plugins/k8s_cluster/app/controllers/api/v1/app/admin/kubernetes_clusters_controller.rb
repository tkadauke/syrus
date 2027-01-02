module Api
  module V1
    module App
      module Admin
        class KubernetesClustersController < Syrus::Host::AppAdminController
          before_action :require_k8s_cluster_enabled

          before_action :check_action_account
          rescue_from Syrus::Host::Actions::Stale, with: -> { head :conflict }

          def index
            clusters = Syrus::Host::KubernetesCluster.order(:label).to_a
            credentials = K8sCluster::ClusterCredential.credentials_by_id_for(clusters)
            render json: {
              kubernetes_clusters: clusters.map { |cluster| cluster_json(cluster, credential: credentials[cluster.credential_store_credential_id]) },
              credential_scope_options: management_authorization.manageable_options
            }
          end

          def create
            cluster = Syrus::Host::KubernetesCluster.new(cluster_params)

            ActiveRecord::Base.transaction do
              apply_kubeconfig!(cluster, require_kubeconfig: true)
              raise ActiveRecord::RecordInvalid.new(cluster) if cluster.errors.any?

              cluster.save!
              K8sCluster::ClusterCredential.upsert!(cluster: cluster, kubeconfig: pending_kubeconfig, user: Syrus::Host::Current.user, **requested_scope) if cluster.persisted? && pending_kubeconfig.present?
              cluster.save!
            end
            render json: { kubernetes_cluster: cluster_json(cluster) }, status: :created
          rescue ActiveRecord::RecordInvalid => e
            render_error("validation_failed", e.record.errors.full_messages.to_sentence, status: :unprocessable_content)
          rescue K8sCluster::KubeconfigParser::ParseError, K8sCluster::ClusterCredential::DependencyDisabled,
            K8sCluster::ClusterCredential::ExpiredCredential, ArgumentError => e
            render_error("validation_failed", e.message, status: :unprocessable_content)
          end

          def update
            cluster = find_cluster

            cluster.with_lock do
              check_revision(cluster)
              cluster.assign_attributes(cluster_params)
              apply_kubeconfig!(cluster, require_kubeconfig: false)
              raise ActiveRecord::RecordInvalid.new(cluster) if cluster.errors.any?

              credential = K8sCluster::ClusterCredential.credential_for(cluster)
              scope = requested_scope(default_type: credential&.scope_type || "instance", default_id: credential&.scope_id)
              if pending_kubeconfig.present?
                K8sCluster::ClusterCredential.upsert!(cluster: cluster, kubeconfig: pending_kubeconfig, user: Syrus::Host::Current.user, **scope)
              elsif credential && (credential.scope_type != scope[:scope_type] || credential.scope_id != scope[:scope_id])
                credential.update!(scope)
              end
              cluster.save!
            end
            render json: { kubernetes_cluster: cluster_json(cluster) }
          rescue ActiveRecord::RecordInvalid => e
            render_error("validation_failed", e.record.errors.full_messages.to_sentence, status: :unprocessable_content)
          rescue K8sCluster::KubeconfigParser::ParseError, K8sCluster::ClusterCredential::DependencyDisabled,
            K8sCluster::ClusterCredential::ExpiredCredential, ArgumentError => e
            render_error("validation_failed", e.message, status: :unprocessable_content)
          end

          def destroy
            cluster = find_cluster
            cluster.with_lock do
              check_revision(cluster)
              cluster.destroy!
            end
            head :no_content
          end

          def test_connection
            result = params[:id].present? ? test_existing_cluster : test_draft_cluster
            render json: result
          end

          private

          def test_existing_cluster
            cluster = find_cluster
            kubeconfig = params.dig(:kubernetes_cluster, :kubeconfig)
            return K8sCluster::ConnectionTester.test(cluster, context: admin_context) if kubeconfig.blank?

            with_parsed_kubeconfig(kubeconfig) do |parsed|
              K8sCluster::ConnectionTester.test_params(
                api_server_url: parsed.api_server_url,
                token: parsed.credentials["token"],
                client_cert: parsed.credentials["client_cert"],
                client_key: parsed.credentials["client_key"],
                ca_data: parsed.credentials["ca_data"],
                insecure_skip_tls_verify: cluster.insecure_skip_tls_verify
              )
            end
          end

          def test_draft_cluster
            kubeconfig = params.dig(:kubernetes_cluster, :kubeconfig)
            insecure_skip_tls_verify = ActiveModel::Type::Boolean.new.cast(params.dig(:kubernetes_cluster, :insecure_skip_tls_verify))

            with_parsed_kubeconfig(kubeconfig) do |parsed|
              K8sCluster::ConnectionTester.test_params(
                api_server_url: parsed.api_server_url,
                token: parsed.credentials["token"],
                client_cert: parsed.credentials["client_cert"],
                client_key: parsed.credentials["client_key"],
                ca_data: parsed.credentials["ca_data"],
                insecure_skip_tls_verify: insecure_skip_tls_verify
              )
            end
          end

          def with_parsed_kubeconfig(kubeconfig)
            parsed = K8sCluster::KubeconfigParser.parse(kubeconfig)
            yield parsed
          rescue K8sCluster::KubeconfigParser::ParseError => e
            { success: false, error: e.message }
          end

          def apply_kubeconfig!(cluster, require_kubeconfig:)
            kubeconfig = params.dig(:kubernetes_cluster, :kubeconfig)
            return if kubeconfig.blank? && !require_kubeconfig

            if kubeconfig.blank?
              cluster.errors.add(:base, "kubeconfig is required")
              return
            end

            parsed = K8sCluster::KubeconfigParser.parse(kubeconfig)
            cluster.api_server_url = parsed.api_server_url
            cluster.credential_kind = parsed.credential_kind
            @pending_kubeconfig = kubeconfig
          rescue K8sCluster::KubeconfigParser::ParseError => e
            cluster.errors.add(:base, e.message)
          end

          def pending_kubeconfig = @pending_kubeconfig

          def check_action_account
            return unless params[:account] || params[:revision]

            head :conflict unless current_user.id.to_s == params[:account].to_s && !Syrus::Host::Current.delegated_repository_ids
          end

          def check_revision(cluster)
            return unless params[:revision]
            raise Syrus::Host::Actions::Stale unless cluster.updated_at.utc.iso8601(6) == params[:revision]
          end

          def find_cluster
            Syrus::Host::KubernetesCluster.find(params[:id]).tap { |cluster| check_revision(cluster) }
          end

          def cluster_params
            params.require(:kubernetes_cluster).permit(:label, :agentic_access_enabled, :allow_writes, :insecure_skip_tls_verify)
          end

          def cluster_json(cluster, credential: K8sCluster::ClusterCredential.credential_for(cluster))
            {
              id: cluster.id,
              revision: cluster.updated_at.utc.iso8601(6),
              label: cluster.label,
              api_server_url: cluster.api_server_url,
              agentic_access_enabled: cluster.agentic_access_enabled,
              allow_writes: cluster.allow_writes,
              insecure_skip_tls_verify: cluster.insecure_skip_tls_verify,
              credential_kind: cluster.credential_kind,
              credential_scope_type: credential&.scope_type,
              credential_scope_id: credential&.scope_id,
              legacy_credentials: cluster.credential_store_credential_id.blank?,
              credential_health: credential_health(cluster, credential),
              credential_expires_at: credential&.expires_at&.iso8601,
              credential_refreshable: credential_refreshable?(credential),
              credential_refresh_error: cluster.credential_refresh_error,
              created_at: cluster.created_at.iso8601,
              updated_at: cluster.updated_at.iso8601
            }
          end

          def credential_health(cluster, credential)
            return "legacy" unless credential
            return "operator_action_required" if cluster.credential_refresh_status == "operator_action_required"
            return "failed" if cluster.credential_refresh_status == "failed"
            return "expired" if credential.expired?
            return "expiring" if credential.expires_at && credential.expires_at <= 15.minutes.from_now

            credential.expires_at ? "healthy" : "unknown"
          end

          def credential_refreshable?(credential)
            credential&.safe_metadata.to_h["refreshable"] == "true"
          end

          def requested_scope(default_type: "instance", default_id: nil)
            scope_type = params.dig(:kubernetes_cluster, :credential_scope_type).presence || default_type
            requested_id = params.dig(:kubernetes_cluster, :credential_scope_id).presence
            scope_id = if scope_type == "instance"
              nil
            elsif requested_id
              requested_id
            elsif scope_type == default_type
              default_id
            elsif scope_type == "user"
              Syrus::Host::Current.user.id
            end
            raise ArgumentError, "credential scope is not manageable by the current user" unless management_authorization.can_manage_scope?(scope_type, scope_id)

            { scope_type: scope_type, scope_id: scope_id }
          end

          def management_authorization
            @management_authorization ||= ::CredentialStore::ManagementAuthorization.new(Syrus::Host::Current.user)
          end

          def admin_context
            Syrus::Host::ToolContext.new(surface: :admin, role: nil, user: Syrus::Host::Current.user)
          end

          def require_k8s_cluster_enabled
            return if ::K8sCluster.enabled?

            render_error("plugin_disabled", I18n.t("api.plugins.disabled", plugin: "k8s_cluster"), status: :not_found)
          end
        end
      end
    end
  end
end
