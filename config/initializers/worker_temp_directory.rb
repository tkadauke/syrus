# Before anything spawns a child process: see Syrus::WorkerTempDirectory.
require "syrus/worker_temp_directory"

Syrus::WorkerTempDirectory.apply! unless Rails.env.test?
