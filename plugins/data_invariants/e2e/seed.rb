reader = Syrus::Host::Users.where(email_address: "ada@syrus.local").first!
target = DataInvariants::Target.find_or_create_by!(name: "Preview inventory", adapter: "syrus")
rule = target.rules.find_or_create_by!(name: "Missing owners")
rule.view_grants.find_or_create_by!(resource: "rules", user_id: reader.id)
