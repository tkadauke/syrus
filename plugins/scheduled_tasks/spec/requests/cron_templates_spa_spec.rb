require "rails_helper"

RSpec.describe "Cron templates", type: :request do
  let_it_be(:user) { Factories.user }

  it "requires authentication on index" do
    get "/cron_templates"
    expect(response).to redirect_to(new_session_path).or redirect_to(new_user_path)
  end

  context "signed in" do
    before { sign_in_as(user) }

    it "serves the React cron template index shell" do
      get "/cron_templates"

      expect(response).to be_successful
      expect(response.body).to include('id="syrus-spa-root"')
    end

    it "serves the React new template shell" do
      get new_cron_template_path

      expect(response).to be_successful
      expect(response.body).to include('id="syrus-spa-root"')
    end

    it "serves the React template detail shell" do
      template = Factories.cron_template(user:)

      get cron_template_path(template)

      expect(response).to be_successful
      expect(response.body).to include('id="syrus-spa-root"')
    end

    it "serves the React edit template shell" do
      template = Factories.cron_template(user:)

      get edit_cron_template_path(template)

      expect(response).to be_successful
      expect(response.body).to include('id="syrus-spa-root"')
    end

    it "serves the SPA shell for retired legacy HTML cron-template GET paths instead of 404ing" do
      [ "/cron_templates/legacy", "/cron_templates/legacy/new", "/cron_templates/legacy/1" ].each do |path|
        get path

        expect(response).to be_successful, "expected #{path} to serve the SPA shell"
        expect(response.body).to include('id="syrus-spa-root"')
      end
    end

    it "does not route the retired legacy HTML cron-template endpoints" do
      expect {
        Rails.application.routes.recognize_path("/cron_templates", method: :post)
      }.to raise_error(ActionController::RoutingError)
      expect {
        Rails.application.routes.recognize_path("/cron_templates/1", method: :patch)
      }.to raise_error(ActionController::RoutingError)
      expect {
        Rails.application.routes.recognize_path("/cron_templates/1", method: :delete)
      }.to raise_error(ActionController::RoutingError)
    end
  end
end
