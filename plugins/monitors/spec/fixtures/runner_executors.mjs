// Fake step executors for the runner specs. A step's config.behavior picks what
// it does, so a definition can drive every path of the runner.
export const executors = {
  fake: {
    async execute(step) {
      console.log("this goes to stderr, never to the protocol");
      switch (step.config.behavior) {
        case "pass":
          return { outcome: "passed", fields: {} };
        case "fail":
          return {
            outcome: "assertion_failed",
            fields: { assertion: "status_ok", expected: 200, actual: 503, observed_at: "response" },
            artifacts: [{ kind: "response_body", content: "upstream said: Bearer abc123secret", content_type: "text/plain" }],
          };
        case "screenshot":
          return {
            outcome: "passed",
            fields: {},
            artifacts: [{ kind: "screenshot", content_base64: Buffer.from("png-bytes").toString("base64"), content_type: "image/png" }],
          };
        case "throw":
          throw new TypeError("boom");
        case "hang":
          await new Promise(() => {});
          return null;
        case "delay":
          await new Promise((resolve) => setTimeout(resolve, step.config.duration_ms));
          return { outcome: "passed", fields: {} };
        case "exit":
          process.exit(3);
          return null;
        default:
          return { outcome: "passed", fields: {} };
      }
    },
  },
};
