require "rails_helper"

RSpec.describe StorageConnectivity do
  FakeService = Struct.new(:name, :error) do
    def exist?(_key)
      raise error if error

      false
    end
  end

  it "reports available when the configured service can answer a probe" do
    result = described_class.check(service: FakeService.new("test", nil))

    expect(result).to have_attributes(
      available: true,
      service: "test",
      error_class: nil,
      message: nil
    )
  end

  it "reports transient connection failures as unavailable" do
    result = described_class.check(service: FakeService.new("minio", Errno::ECONNREFUSED.new("minio:9000")))

    expect(result).to have_attributes(
      available: false,
      service: "minio",
      error_class: "Errno::ECONNREFUSED"
    )
  end

  it "does not swallow non-transient storage errors" do
    expect {
      described_class.check(service: FakeService.new("test", ActiveStorage::FileNotFoundError.new("missing")))
    }.to raise_error(ActiveStorage::FileNotFoundError)
  end

  def aws_error_with_status(klass, status)
    response = Struct.new(:status_code).new(status)
    context = Struct.new(:http_response).new(response)
    klass.new(context, "boom")
  end

  it "reports a 5xx AWS service error as transient from its HTTP status" do
    error = aws_error_with_status(Aws::S3::Errors::ServiceError, 503)

    expect(described_class.transient_error?(error)).to be(true)
  end

  it "does not treat a 4xx AWS error as transient even when its message says to try again" do
    error = aws_error_with_status(Aws::S3::Errors::NoSuchKey, 404)
    allow(error).to receive(:message).and_return("timed out, please try again later")

    expect(described_class.transient_error?(error)).to be(false)
  end

  # Regression: MinIO answered IncompleteBody (a 400) while its drive stalled,
  # and the thumbnail requests that hit it surfaced as 500s.
  it "treats an S3 IncompleteBody from a stalled upload as transient" do
    error = Aws::S3::Errors::IncompleteBody.new(nil, "You did not provide the number of bytes specified by the Content-Length HTTP header.")

    expect(described_class.transient_error?(error)).to be(true)
  end

  it "does not treat an unrelated error whose message mentions a timeout as transient" do
    expect(described_class.transient_error?(RuntimeError.new("connection refused: try again, timed out"))).to be(false)
  end

  it "finds a transient class anywhere in the cause chain" do
    wrapped = begin
      begin
        raise Errno::ECONNRESET
      rescue Errno::ECONNRESET
        raise "storage wrapper"
      end
    rescue RuntimeError => e
      e
    end

    expect(described_class.transient_error?(wrapped)).to be(true)
  end
end
