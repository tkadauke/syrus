// Whether a step runs. A step disabled with an expiry runs again once the
// expiry has passed; the saved definition is never rewritten.
export function stepEnabled(step, now = new Date()) {
  if (step.enabled !== false) return true;
  if (step.disabled_until == null) return false;
  const expiry = new Date(step.disabled_until);
  if (Number.isNaN(expiry.getTime())) return false;
  return expiry <= now;
}
