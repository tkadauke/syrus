// A step that cannot be prepared: the request is not allowed, a variable has
// no value, a credential is not available. Raised where it is found and turned
// into a `setup_failed` outcome that names the subject.
export class SetupError extends Error {
  constructor(subject) {
    super(`setup failed: ${subject}`);
    this.name = "SetupError";
    this.subject = subject;
  }
}
