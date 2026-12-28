module Api
  module V1
    module App
      module Admin
        class DataInvariantsController < Syrus::Host::AppAdminController
          include ::DataInvariants::RuleActions

          private

          def rule_operator = Syrus::Host::Current.user
        end
      end
    end
  end
end
