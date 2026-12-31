require "rails_helper"

RSpec.describe "Mcp::Tools repository document tools" do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }
  let_it_be(:chat_session) { ChatSession.create!(user: user, repository: repository) }

  def server
    MCP::Server.new(
      name: "syrus-chat-sidecar",
      tools: [
        Mcp::Tools::ListRepoDocumentsTool,
        Mcp::Tools::ReadRepoDocumentTool
      ],
      server_context: { chat_session: chat_session }
    )
  end

  def call_tool(name, arguments = {})
    raw = server.handle_json({
      jsonrpc: "2.0",
      id: 1,
      method: "tools/call",
      params: { name: name, arguments: arguments }
    }.to_json)
    JSON.parse(raw, symbolize_names: true)
  end

  def upload(filename:, content_type:, content:)
    Rack::Test::UploadedFile.new(
      StringIO.new(content),
      content_type,
      original_filename: filename
    )
  end

  def text_content(response)
    response.dig(:result, :content, 0, :text)
  end

  def pdf_with_text(text)
    objects = []
    objects << "1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n"
    objects << "2 0 obj\n<< /Type /Pages /Kids [3 0 R] /Count 1 >>\nendobj\n"
    objects << "3 0 obj\n<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 4 0 R >> >> /Contents 5 0 R >>\nendobj\n"
    objects << "4 0 obj\n<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>\nendobj\n"
    stream = "BT /F1 24 Tf 100 700 Td (#{text}) Tj ET"
    objects << "5 0 obj\n<< /Length #{stream.bytesize} >>\nstream\n#{stream}\nendstream\nendobj\n"

    pdf = "%PDF-1.4\n"
    offsets = [ 0 ]
    objects.each do |object|
      offsets << pdf.bytesize
      pdf << object
    end
    xref = pdf.bytesize
    pdf << "xref\n0 #{objects.length + 1}\n0000000000 65535 f \n"
    offsets[1..].each { |offset| pdf << "%010d 00000 n \n" % offset }
    pdf << "trailer\n<< /Size #{objects.length + 1} /Root 1 0 R >>\nstartxref\n#{xref}\n%%EOF\n"
    pdf
  end

  it "lists file documents for the chat repository" do
    file_document = repository.repository_documents.create!(
      user: user,
      kind: "file",
      title: "API spec",
      file: upload(filename: "api.md", content_type: "text/markdown", content: "# API")
    )
    response = call_tool("list_repo_documents")
    payload = JSON.parse(text_content(response), symbolize_names: true)

    expect(payload).to eq([
      {
        id: file_document.id,
        kind: "file",
        title: "API spec",
        status: "attached",
        repository_id: repository.id,
        repository: repository.slug,
        content_type: "text/markdown",
        size_bytes: 5
      }
    ])
  end

  it "includes documents reachable through attached jobs" do
    other = Factories.repository(user: user)
    job = Factories.job_record(user: user, repository: other)
    document = other.repository_documents.create!(
      user: user,
      kind: "file",
      title: "Job context",
      file: upload(filename: "job.txt", content_type: "text/plain", content: "Job context")
    )
    chat_session.chat_attachments.create!(attachable: job)

    response = call_tool("list_repo_documents")
    payload = JSON.parse(text_content(response), symbolize_names: true)

    expect(payload).to include(
      id: document.id,
      kind: "file",
      title: "Job context",
      status: "attached",
      repository_id: other.id,
      repository: other.slug,
      content_type: "text/plain",
      size_bytes: 11
    )
  end

  it "rejects reads outside the chat attachment scope" do
    other = Factories.repository(user: user)
    document = other.repository_documents.create!(
      user: user,
      kind: "file",
      title: "Elsewhere",
      file: upload(filename: "elsewhere.txt", content_type: "text/plain", content: "Elsewhere")
    )

    response = call_tool("read_repo_document", id: document.id)

    expect(response.dig(:result, :isError)).to be true
    expect(text_content(response)).to include("document not found in this chat session's attachments")
  end

  it "returns text file content and caps large documents at 64 KB" do
    document = repository.repository_documents.create!(
      user: user,
      kind: "file",
      title: "Large notes",
      file: upload(filename: "large.txt", content_type: "text/plain", content: "x" * 70.kilobytes)
    )

    response = call_tool("read_repo_document", id: document.id)
    text = text_content(response)

    expect(text.bytesize).to eq(64.kilobytes)
    expect(text).to include("[Document truncated after 65536 bytes; omitted 6144 bytes.]")
  end

  it "returns image files as MCP image content blocks" do
    png = "\x89PNG\r\n\x1A\n".b
    document = repository.repository_documents.create!(
      user: user,
      kind: "file",
      title: "Screenshot",
      file: upload(filename: "screen.png", content_type: "image/png", content: png)
    )

    response = call_tool("read_repo_document", id: document.id)
    block = response.dig(:result, :content, 0)

    expect(block).to include(type: "image", mimeType: "image/png")
    expect(Base64.decode64(block[:data])).to eq(png)
  end

  it "extracts PDF text" do
    document = repository.repository_documents.create!(
      user: user,
      kind: "file",
      title: "API PDF",
      file: upload(filename: "api.pdf", content_type: "application/pdf", content: pdf_with_text("Hello PDF"))
    )

    response = call_tool("read_repo_document", id: document.id)

    expect(text_content(response)).to include("Hello PDF")
  end
end
