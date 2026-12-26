require "spec_helper"
require "json"
require "open3"

RSpec.describe "Monitors runner HTTP body limit" do
  it "stops reading and cancels the stream at the cap instead of buffering an endless body" do
    http_step = File.expand_path("../../runner/lib/steps/http.mjs", __dir__)
    script = <<~JS
      import { http } from "#{http_step}";
      let pulled = 0, cancelled = false;
      const body = new ReadableStream({
        pull(controller) { pulled += 1; controller.enqueue(new Uint8Array(1024 * 1024).fill(97)); },
        cancel() { cancelled = true; },
      }, { highWaterMark: 0 });
      const context = { vars: {}, target: { base_url: "http://h.test", allowed_hosts: ["h.test"] }, fetch: async () => new Response(body, { status: 200 }) };
      const out = await http.observe({ config: { path: "/x" }, assertions: [] }, context);
      console.log(JSON.stringify({ pulled, cancelled, length: out.result.body.length }));
    JS

    output, status = Open3.capture2("node", "--input-type=module", "-e", script)

    expect(status).to be_success
    expect(JSON.parse(output)).to eq("pulled" => 4, "cancelled" => true, "length" => 4 * 1024 * 1024)
  end
end
