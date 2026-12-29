namespace :plugin_manifest do
  desc "Generate and store the plugin desired-state signing key"
  task keygen: :environment do
    key = PluginDesiredState::SigningKey.generate!
    puts "SYRUS_PLUGIN_MANIFEST_PUBLIC_KEY=#{key.public_key}"
  end
end

namespace :plugin_desired_state do
  desc "Publish the current plugin selection if the signed manifest is missing or stale"
  task publish: :environment do
    manifest = PluginDesiredState::Publisher.publish!(if_needed: true)
    puts "Plugin desired state is current at revision #{JSON.parse(manifest).fetch('revision')}."
  end
end
