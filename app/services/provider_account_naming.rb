require "base64"

# Generates the user-visible subscription name for a ProviderAccount.
#
# OAuth/login connections whose identity carries an email are named
# "<Provider> - <email>"; everything else gets a deterministic
# "<Provider> - Subscription <n>". Generated names are made unique per
# user/provider (case-insensitively) so they never trip the label uniqueness
# validation. Explicit operator-supplied names are never rewritten here.
module ProviderAccountNaming
  module_function

  def generate(user:, provider_key:, email: nil, exclude: nil)
    taken = taken_labels(user, provider_key, exclude)
    provider_label = App::Presentation.agent_provider_label(provider_key)
    email = email.to_s.strip.presence

    if email
      base = "#{provider_label} - #{email}"
      return unique(base, taken)
    end

    count = user.provider_accounts.where(provider_key: provider_key).count
    number = count + 1
    number += 1 while taken.include?("#{provider_label} - Subscription #{number}".downcase)
    "#{provider_label} - Subscription #{number}"
  end

  # The email claim inside a Codex ChatGPT-login auth.json id_token, if any.
  def email_from_codex_auth_json(auth_json)
    token = JSON.parse(auth_json.to_s).dig("tokens", "id_token").to_s
    payload = token.split(".")[1]
    return nil if payload.blank?

    claims = JSON.parse(Base64.urlsafe_decode64(payload + "=" * ((4 - payload.length % 4) % 4)))
    claims["email"].to_s.strip.presence
  rescue JSON::ParserError, ArgumentError, TypeError
    nil
  end

  def taken_labels(user, provider_key, exclude)
    scope = user.provider_accounts.where(provider_key: provider_key)
    scope = scope.where.not(id: exclude.id) if exclude&.persisted?
    scope.pluck(:label).compact.map(&:downcase).to_set
  end

  def unique(base, taken)
    return base unless taken.include?(base.downcase)

    suffix = 2
    suffix += 1 while taken.include?("#{base} (#{suffix})".downcase)
    "#{base} (#{suffix})"
  end
  private_class_method :taken_labels, :unique
end
