# Transient (retryable transport failure) versus permanent (rejected by the
# remote, or not a push) is decided by the host's structured push classifier.
class Coworkers::PushFailure
  attr_reader :error
  def self.for(error) = Syrus::Host::GitPushResult.classify(error).transient? ? Transient.new(error) : Permanent.new(error)
  def initialize(error) = @error = error
  def transient? = false
  def kind = "permanent"

  Transient = Class.new(self) do
    def transient? = true
    def kind = "transient"
  end
  Permanent = Class.new(self)
end
