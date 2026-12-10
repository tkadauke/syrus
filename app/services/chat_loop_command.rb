class ChatLoopCommand
  Result = Data.define(:handled, :message, :chat_loop)
  PATTERN = /\A\s*\/loop(?:\s+(?<body>.*))?\z/im
  CONTROL_ACTIONS = %w[pause resume stop].freeze
  INTERVAL_PATTERN = /\A(?<amount>\d+)(?<unit>[mhd])\z/i

  def self.parse(text)
    match = text.to_s.match(PATTERN)
    return unless match

    body = match[:body].to_s.strip
    return { action: body.downcase, prompt: nil } if CONTROL_ACTIONS.include?(body.downcase)

    first, remainder = body.split(/\s+/, 2)
    interval = parse_interval(first)
    interval ? { action: "start", prompt: remainder.to_s.strip, interval_seconds: interval } : { action: "start", prompt: body, interval_seconds: nil }
  end

  def self.parse_interval(token)
    match = token.to_s.match(INTERVAL_PATTERN)
    return unless match

    match[:amount].to_i * { "m" => 60, "h" => 3600, "d" => 86_400 }.fetch(match[:unit].downcase)
  end

  def initialize(chat_session:, user:)
    @chat_session = chat_session
    @user = user
  end

  def call(text)
    parsed = self.class.parse(text)
    return Result.new(handled: false, message: nil, chat_loop: nil) unless parsed

    if parsed.fetch(:action) == "start"
      loop_record = start(prompt: parsed.fetch(:prompt), interval_seconds: parsed[:interval_seconds])
      return Result.new(handled: true, message: confirmation(loop_record), chat_loop: loop_record)
    end

    loop_record = nil
    @chat_session.with_lock do
      current = @chat_session.active_loop
      case parsed.fetch(:action)
      when "pause"
        loop_record = require_loop!(current)
        loop_record.pause!
      when "resume"
        loop_record = require_loop!(current)
        loop_record.resume!
      when "stop"
        loop_record = require_loop!(current)
        loop_record.stop!(reason: "operator_stopped")
      end
    end
    Result.new(handled: true, message: confirmation(loop_record), chat_loop: loop_record.reload)
  end

  def start(prompt:, interval_seconds: nil)
    raise ArgumentError, "Usage: /loop [interval] <prompt>" if prompt.blank?
    if interval_seconds && interval_seconds < ChatLoop::MIN_INTERVAL_SECONDS
      raise ArgumentError, "Loop interval must be at least 1m."
    end

    loop_record = nil
    @chat_session.with_lock do
      @chat_session.active_loop&.stop!(reason: "replaced")
      loop_record = @chat_session.chat_loops.create!(
        user: @user, prompt: prompt, cadence: interval_seconds ? "periodic" : "immediate",
        interval_seconds: interval_seconds, status: "active", expires_at: ChatLoop::DEFAULT_LIFETIME.from_now
      )
    end
    ChatLoopScheduler.schedule!(loop_record)
    loop_record.reload
  end

  private

  def require_loop!(chat_loop)
    raise ActiveRecord::RecordNotFound, "Active loop was not found." unless chat_loop
    chat_loop
  end

  def confirmation(chat_loop)
    cadence = chat_loop.immediate? ? "after each completed turn" : "every #{chat_loop.interval_seconds} seconds"
    "Loop ##{chat_loop.id} is #{chat_loop.status}: #{cadence}; next run #{chat_loop.next_fire_at&.iso8601 || 'after the active turn'}; prompt: #{chat_loop.prompt}"
  end
end
