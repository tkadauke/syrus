namespace :syrus do
  desc "Restore archived main chats of active and paused coworkers"
  task repair_coworker_main_chats: :environment do
    Coworkers::BranchLifecycle.repair_main_chats!
  end
end
