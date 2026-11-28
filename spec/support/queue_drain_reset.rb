# Syrus::QueueDrain's local drain flag is process-wide and, in a real worker,
# never cleared. A spec that drains its process would otherwise leave every
# later RunJob in the same spec process handing its successors back.
RSpec.configure do |config|
  config.after do
    Syrus::QueueDrain.reset_local_draining!
  end
end
