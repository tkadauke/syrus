class Coworkers::OperationLock
  class Busy < StandardError
    attr_reader :blockers

    def initialize(message = "coworker is busy", blockers: [])
      @blockers = blockers
      super(message)
    end
  end
  WAIT_SECONDS = 0

  def self.with(coworker_or_id, wait: WAIT_SECONDS, &block)
    key = "coworker:#{coworker_or_id.respond_to?(:id) ? coworker_or_id.id : coworker_or_id}"
    mysql? ? with_mysql_lock(key, wait:, &block) : local_lock(key).synchronize(&block)
  end

  def self.with_many(coworkers_or_ids, wait: WAIT_SECONDS, &block)
    ids = coworkers_or_ids.map { |coworker| coworker.respond_to?(:id) ? coworker.id : coworker }.uniq.sort
    acquire_many(ids, wait:, &block)
  end

  def self.mysql?
    Syrus::Host::Record.connection.adapter_name.match?(/mysql/i)
  end

  def self.with_mysql_lock(key, wait:)
    connection = Syrus::Host::Record.connection
    quoted = connection.quote(key)
    acquired = connection.select_value("SELECT GET_LOCK(#{quoted}, #{Integer(wait)})").to_i == 1
    raise Busy, "#{key} is busy" unless acquired

    yield
  ensure
    connection&.select_value("SELECT RELEASE_LOCK(#{quoted})") if acquired
  end

  def self.local_lock(key)
    mutex_guard.synchronize { mutexes[key] ||= Mutex.new }
  end

  def self.acquire_many(ids, wait:, &block)
    id, *rest = ids
    return yield unless id

    with(id, wait:) { acquire_many(rest, wait:, &block) }
  end

  def self.mutex_guard = (@mutex_guard ||= Mutex.new)
  def self.mutexes = (@mutexes ||= {})

  private_class_method :mysql?, :with_mysql_lock, :local_lock, :acquire_many, :mutex_guard, :mutexes
end
