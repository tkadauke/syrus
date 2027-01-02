module Api
  module V1
    module App
      class NotificationsController < BaseController
        include PersonalActionGuard

        include Paginatable

        PER_PAGE = 20
        RECONCILE_LIMIT = 100

        def index
          relation = filtered_notifications
          fresh_when etag: notifications_etag(relation), public: false
          render json: notifications_payload(relation) unless performed?
        end

        def mark_all_read
          read_at = Time.current
          Current.user.notifications.unread.update_all(read_at: read_at)
          broadcast_read_update(all_read: true, read_at: read_at)

          render json: { unread_count: 0 }
        end

        # Reconciles only the bounded set the selected installation reports as
        # delivered. Read alerts and older alerts for the same subject are no
        # longer actionable and can be removed locally.
        def reconcile
          delivered_ids = parsed_notification_ids(params[:delivered_notification_ids])
          opened_ids = parsed_notification_ids(params[:opened_notification_ids])
          opened_ids |= parsed_notification_ids(params[:opened_notification_id])
          if delivered_ids.length > RECONCILE_LIMIT || opened_ids.length > RECONCILE_LIMIT
            return render_error(
              "too_many_notification_ids",
              I18n.t("mobile_devices.reconcile.too_many_ids", limit: RECONCILE_LIMIT),
              status: :unprocessable_content
            )
          end

          acknowledged_opened_ids = mark_opened_notifications_read(delivered_ids, opened_ids)
          candidates = Current.user.notifications.where(id: delivered_ids, read_at: nil).order(created_at: :desc, id: :desc)
          actionable_ids = candidates.to_a.uniq(&:mobile_grouping_identifier).map(&:id)

          render json: {
            unread_count: unread_count,
            actionable_notification_ids: actionable_ids,
            acknowledged_opened_notification_ids: acknowledged_opened_ids
          }
        end

        def mark_read
          notification = Current.user.notifications.find(params[:id])
          unless notification.read_at?
            notification.update!(read_at: Time.current)
            broadcast_read_update(notification_ids: [ notification.id ], read_at: notification.read_at)
          end

          render json: {
            notification: notification_json(notification.reload),
            unread_count: unread_count
          }
        end

        private

        def personal_action_current?
          return true if action_name == "index"

          unread = Current.user.notifications.unread
          return unread.exists? if action_name == "mark_all_read"

          item = unread.lock.find_by(id: params[:id])
          item && Actions::Providers::Personal.notification_revision(item) == params[:action_revision]
        end

        def parsed_notification_ids(value)
          Array(value).filter_map { |item| Integer(item, exception: false) }.uniq
        end

        def mark_opened_notifications_read(delivered_ids, opened_ids)
          notification_ids = opened_ids & delivered_ids
          notification_ids = Current.user.notifications.where(id: notification_ids).pluck(:id)
          unread_ids = Current.user.notifications.where(id: notification_ids, read_at: nil).pluck(:id)
          return notification_ids if unread_ids.empty?

          read_at = Time.current
          Current.user.notifications.where(id: unread_ids).update_all(read_at: read_at)
          broadcast_read_update(notification_ids: unread_ids, read_at: read_at)
          notification_ids
        end

        def notifications_payload(relation)
          page = page_param
          notifications = relation
            .recent
            .offset((page - 1) * PER_PAGE)
            .limit(PER_PAGE)

          payload = {
            notifications: notifications.map { |notification| notification_json(notification) },
            unread_count: unread_count
          }
          if include_pagination?
            total = relation.count
            payload[:pagination] = {
              page: page,
              per_page: PER_PAGE,
              total: total,
              total_pages: (total.to_f / PER_PAGE).ceil
            }
          end
          payload
        end

        def include_pagination?
          params[:pagination] != "false"
        end

        def notifications_etag(relation)
          [ relation.maximum(:read_at), relation.maximum(:id), unread_count, page_param, include_pagination? ]
        end

        def filtered_notifications
          notifications = Current.user.notifications.includes(:job)
          return notifications.unread if ActiveModel::Type::Boolean.new.cast(params[:unread])

          notifications
        end

        def notification_json(notification)
          {
            id: notification.id,
            kind: notification.kind,
            body: notification.body,
            read_at: notification.read_at&.iso8601,
            pr_url: notification.pr_url,
            job_id: notification.job_id,
            job_title: notification.job&.title,
            target_path: notification.target_path,
            created_at: notification.created_at.iso8601
          }
        end

        def unread_count
          Current.user.notifications.unread.count
        end

        def broadcast_read_update(notification_ids: [], all_read: false, read_at:)
          user = Current.user
          ActiveRecord.after_all_transactions_commit do
            AppUserChannel.broadcast_to(
              user,
              {
                v: ApiVersion::CURRENT,
                type: "notification_read",
                unread_count: user.notifications.unread.count,
                payload: {
                  notification_ids: notification_ids,
                  all_read: all_read,
                  read_at: read_at.iso8601
                }
              }.as_json
            )
          end
        end
      end
    end
  end
end
