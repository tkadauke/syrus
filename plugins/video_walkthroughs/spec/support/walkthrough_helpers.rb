module WalkthroughHelpers
  def stored_walkthrough(chat_session:, format: "webm", **attributes)
    bytes = "#{format}-bytes"
    type = "video/#{format}"
    VideoWalkthroughs::Walkthrough.new(
      chat_session: chat_session, user: chat_session.user, content_type: type,
      byte_size: bytes.bytesize, duration_seconds: 95, title: "Checkout run", **attributes
    ).tap do |record|
      record.file.attach(io: StringIO.new(bytes), filename: "walkthrough.#{format}", content_type: type)
      record.save!
    end
  end

  # Keep the host runner intact for unrelated processes. Only ffmpeg's
  # version probe succeeds, all actual media work times out.
  def simulate_media_timeout
    commands = []
    allow(Syrus::Host::ProcessRunner).to receive(:new).and_wrap_original do |original, *args, **options|
      runner = original.call(*args, **options)
      next runner unless options[:command]&.first == "ffmpeg"

      allow(runner).to receive(:capture) do
        commands << options
        probe = options[:command].include?("-version")
        result = Syrus::Host::ProcessRunner::Result.new(
          exit_status: probe ? 0 : nil, timed_out: !probe, stopped: false, silent_timed_out: false,
          operator_killed: false, aliveness_failed: false, duration_s: 0, spawned_process_id: nil
        )
        Syrus::Host::ProcessRunner::CaptureResult.new(
          result: result, stdout: "", stderr: "", stdout_truncated: false, stderr_truncated: false
        )
      end
      runner
    end
    commands
  end

  def stub_models_for(key, *models)
    stub_request(:get, %r{https://generativelanguage\.googleapis\.com/v1beta/models(?:\?|$)})
      .with(headers: { "x-goog-api-key" => key })
      .to_return_json(body: { models: models.map { |name| { name: "models/#{name}" } } })
  end

  def upload_url
    "https://generativelanguage.googleapis.com/upload/v1beta/files"
  end

  def stub_video_upload(name)
    uri = "https://generativelanguage.googleapis.com/v1beta/files/#{name}"
    file = { name: "files/#{name}", uri: uri }
    stub_request(:post, upload_url).to_return(headers: { "x-goog-upload-url" => "#{upload_url}?upload_id=test" })
    stub_request(:post, "#{upload_url}?upload_id=test").to_return_json(body: { file: file.merge(state: "PROCESSING") })
    stub_request(:get, uri).to_return_json(body: file.merge(state: "ACTIVE"))
  end

  # Only the fallback model is available, so skipping model discovery cannot succeed.
  def stub_analysis(result, quota: nil)
    stub_models_for("gk-test", "gemini-2.5-flash")
    stub_request(:post, "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:generateContent")
      .with(headers: { "x-goog-api-key" => "gk-test" }).to_return do |request|
        body = JSON.parse(request.body)
        generations << body
        if quota == :always || (quota == :full && !body.dig("generationConfig", "mediaResolution"))
          { status: 429 }
        else
          { body: { candidates: [ { content: { parts: [ { text: result.to_json } ] } } ] }.to_json }
        end
      end
  end

  def generations
    @generations ||= []
  end

  def resolutions
    generations.map { |body| body.fetch("generationConfig").fetch("mediaResolution", "default") }
  end

  def parts(body)
    body.fetch("contents").flat_map { |content| content.fetch("parts") }
  end

  def video_part(body)
    parts(body).find { |part| part.key?("file_data") }
  end
end

module WalkthroughFrameHelpers
  def self.included(group)
    group.around do |example|
      original = VideoWalkthroughs::Gemini::FrameExtractor.runner
      example.run
    ensure
      VideoWalkthroughs::Gemini::FrameExtractor.runner = original
    end
  end

  def capture_frames(&jpeg_at)
    captures = []
    VideoWalkthroughs::Gemini::FrameExtractor.runner = lambda do |cmd|
      next [ "", 0 ] if cmd.include?("-version")

      seconds = Integer(cmd.fetch(cmd.index("-ss") + 1))
      captures << {
        seconds: seconds, quality: Integer(cmd.fetch(cmd.index("-q:v") + 1)),
        video_bytes: File.binread(cmd.fetch(cmd.index("-i") + 1))
      }
      jpeg = jpeg_at.call(seconds)
      File.binwrite(cmd.last, jpeg) if jpeg
      [ "", 0 ]
    end
    captures
  end
end
