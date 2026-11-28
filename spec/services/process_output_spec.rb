require "rails_helper"

RSpec.describe ProcessOutput do
  describe ".utf8" do
    it "reinterprets raw process bytes as UTF-8 instead of transcoding them to replacement marks" do
      decoded = described_class.utf8("\xE2\x9C\x93 passed".b)

      expect(decoded).to eq("✓ passed")
      expect(decoded.encoding).to eq(Encoding::UTF_8)
      expect { JSON.generate("output" => decoded) }.not_to raise_error
    end

    it "replaces bytes that are not valid UTF-8" do
      expect(described_class.utf8("a\xFFb".b)).to eq("a�b")
      expect(described_class.utf8("a\xFFb".b, replace: "")).to eq("ab")
      expect(described_class.utf8("a\xFFb".dup.force_encoding(Encoding::UTF_8))).to eq("a�b")
    end

    it "transcodes text in other encodings" do
      expect(described_class.utf8("café".encode(Encoding::ISO_8859_1))).to eq("café")
    end

    it "never mutates its argument" do
      raw = "\xE2\x9C\x93".b

      described_class.utf8(raw)

      expect(raw.encoding).to eq(Encoding::ASCII_8BIT)
    end
  end

  describe ".tail" do
    it "drops a character the cut lands inside" do
      expect(described_class.tail("\xE2\x9C\x93 ok \xE2\x9C\x93".b, 8)).to eq(" ok ✓")
    end

    it "returns short output whole" do
      expect(described_class.tail("\xE2\x9C\x93".b, 8)).to eq("✓")
    end
  end

  describe ".append_tail" do
    it "rejoins a character split across chunks and bounds the buffer" do
      buffer = +""
      [ "abc \xE2\x9C".b, "\x93 ok \xE2\x9C".b, "\x93".b ].each { |chunk| described_class.append_tail(buffer, chunk, 8) }

      expect(buffer.bytesize).to be <= 8
      expect(described_class.utf8(buffer)).to eq(" ok ✓")
    end

    it "accepts UTF-8 and raw chunks in one buffer" do
      buffer = +""
      described_class.append_tail(buffer, "é ", 64)
      described_class.append_tail(buffer, "\xE2\x9C\x93".b, 64)

      expect(described_class.utf8(buffer)).to eq("é ✓")
    end
  end
end
