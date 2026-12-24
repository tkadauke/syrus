require "rails_helper"

RSpec.describe Ios::Simulator::MjpegSplitter do
  let(:frame_a) { "\xFF\xD8AAAA\xFF\xD9".b }
  let(:frame_b) { "\xFF\xD8BB\xFF\xD9".b }

  it "emits whole frames regardless of chunk boundaries" do
    splitter = described_class.new
    data = frame_a + frame_b
    frames = data.each_char.flat_map { |byte| splitter.push(byte) }

    expect(frames).to eq([ frame_a, frame_b ])
  end

  it "skips leading garbage and holds a partial frame until it completes" do
    splitter = described_class.new

    expect(splitter.push("junk".b + frame_a.byteslice(0, 4))).to eq([])
    expect(splitter.push(frame_a.byteslice(4..))).to eq([ frame_a ])
  end

  it "drops an unterminated frame that grows past the cap" do
    splitter = described_class.new(max_frame_bytes: 8)

    expect(splitter.push("\xFF\xD8".b + "x" * 32)).to eq([])
    expect(splitter.push(frame_b)).to eq([ frame_b ])
  end
end
