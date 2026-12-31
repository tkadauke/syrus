module HotfixSyncConfig
  # DeliveryPolicy reads the default branch from the worker's bare clone.
  # Supply just that file and leave other repositories and paths untouched.
  def stub_hotfix_config(*repositories, target: "develop", enabled: true)
    config = <<~YAML
      delivery:
        tracks:
          default:
            branch: #{target}
        hotfix_sync:
          enabled: #{enabled}
    YAML
    allow(RepositoryBareClone).to receive(:new).and_call_original
    repositories.each do |repository|
      clone = RepositoryBareClone.new(repository)
      allow(clone).to receive(:read_from_default_branch).and_call_original
      allow(clone).to receive(:read_from_default_branch).with(".syrus.yml").and_return(config)
      allow(RepositoryBareClone).to receive(:new).with(repository).and_return(clone)
    end
  end
end
