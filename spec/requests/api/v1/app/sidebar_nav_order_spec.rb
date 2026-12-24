require "rails_helper"

RSpec.describe "API: /api/v1/app/sidebar_nav_order", type: :request do
  def parse_body = JSON.parse(response.body)

  it "persists the signed-in user's chosen nav order" do
    user = Factories.user
    sign_in_as(user)

    patch "/api/v1/app/sidebar_nav_order", params: { order: %w[ repositories dashboard terminal ] }, as: :json

    expect(response).to have_http_status(:ok)
    expect(parse_body["sidebar_nav_order"]).to eq(%w[ repositories dashboard terminal ])
    expect(user.reload.sidebar_nav_order).to eq(%w[ repositories dashboard terminal ])
  end

  it "overwrites a previously saved order" do
    user = Factories.user
    user.update_sidebar_nav_order!(%w[ dashboard repositories ])
    sign_in_as(user)

    patch "/api/v1/app/sidebar_nav_order", params: { order: %w[ terminal dashboard ] }, as: :json

    expect(response).to have_http_status(:ok)
    expect(user.reload.sidebar_nav_order).to eq(%w[ terminal dashboard ])
  end

  it "leaves the saved order unchanged when order is omitted" do
    user = Factories.user
    user.update_sidebar_nav_order!(%w[ dashboard repositories ])
    sign_in_as(user)

    patch "/api/v1/app/sidebar_nav_order", params: { hidden: %w[ terminal ] }, as: :json

    expect(response).to have_http_status(:ok)
    expect(parse_body["sidebar_nav_order"]).to eq(%w[ dashboard repositories ])
    expect(parse_body["sidebar_nav_hidden"]).to eq(%w[ terminal ])
  end

  it "persists hidden ids, stripping dashboard and duplicates, and leaves order unchanged" do
    user = Factories.user
    user.update_sidebar_nav_order!(%w[ dashboard repositories ])
    sign_in_as(user)

    patch "/api/v1/app/sidebar_nav_order", params: { hidden: %w[ terminal dashboard terminal ] }, as: :json

    expect(parse_body["sidebar_nav_hidden"]).to eq(%w[ terminal ])
    expect(user.reload.sidebar_nav_hidden).to eq(%w[ terminal ])
    expect(user.sidebar_nav_order).to eq(%w[ dashboard repositories ])
  end

  it "leaves hidden unchanged when hidden is omitted" do
    user = Factories.user
    user.update_sidebar_nav_hidden!(%w[ terminal ])
    sign_in_as(user)

    patch "/api/v1/app/sidebar_nav_order", params: { order: %w[ dashboard ] }, as: :json

    expect(parse_body["sidebar_nav_hidden"]).to eq(%w[ terminal ])
  end

  it "requires authentication" do
    Factories.user

    patch "/api/v1/app/sidebar_nav_order", params: { order: %w[ dashboard ] }, as: :json

    expect(response).to have_http_status(:unauthorized)
  end
end
