class SignInIdentityResolver
  Result = Data.define(:user, :identity, :error)

  def self.resolve(identity)
    linked = SignInIdentity.find_by(provider: identity.provider, subject: identity.subject)
    return update_linked(linked, identity) if linked

    return Result.new(user: nil, identity: nil, error: :unverified_email) unless identity.email_verified

    user = User.find_by(email_address: identity.email.to_s.downcase)
    return Result.new(user: nil, identity: nil, error: :unknown_user) unless user

    record = user.sign_in_identities.create!(
      provider: identity.provider, subject: identity.subject, email: identity.email,
      name: identity.name, groups: Array(identity.groups)
    )
    Result.new(user:, identity: record, error: nil)
  rescue ActiveRecord::RecordNotUnique
    resolve(identity)
  end

  def self.update_linked(record, identity)
    record.update!(email: identity.email, name: identity.name, groups: Array(identity.groups))
    Result.new(user: record.user, identity: record, error: nil)
  end
  private_class_method :update_linked
end
