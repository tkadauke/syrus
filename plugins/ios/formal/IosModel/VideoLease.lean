/-!
# Simulator video lease safety and liveness

`RelayHandler.handle_watch_video` serializes access to a map with one
`VideoStreamer` value per session. A watch renews that value while it is
running and replaces it only after it has stopped. `discard_video` removes the
value before stopping it. This representation makes two concurrently running
streamers for one session unreachable through the handler.

The streamer records the last keepalive as a lease deadline. `finished?`
becomes true at that deadline, and `run` does not restart after observing it.
While `video_stream` is blocked waiting for output, the driver's idle timeout
is the maximum additional delay before control returns to `run`; therefore a
stream stops no later than the lease TTL plus that timeout after its final
keepalive.

The named `before_fix_stopping_keepalive_starts_streamer` example preserves
the pre-fix provider bug: `RuntimeSession#active?` included `stopping`, so a
keepalive racing session teardown could call `watch_video` after the worker's
old streamer had been discarded. The fixed provider rejects every terminal or
stopping state before making that call.
-/

namespace IosModel
namespace VideoLease

inductive SessionState where
  | starting | building | running | idle | failed | stopping | stopped
  deriving DecidableEq, Repr

structure Streamer where
  running : Bool
  leaseUntil : Nat
  deriving DecidableEq, Repr

structure SessionVideo where
  streamer : Option Streamer
  deriving DecidableEq, Repr

def oldKeepaliveAllowed (state : SessionState) : Bool :=
  state != .failed && state != .stopped

def keepaliveAllowed (state : SessionState) : Bool :=
  state != .failed && state != .stopping && state != .stopped

def watch (video : SessionVideo) (now ttl : Nat) : SessionVideo :=
  match video.streamer with
  | some current =>
      if current.running then { streamer := some { current with leaseUntil := now + ttl } }
      else { streamer := some { running := true, leaseUntil := now + ttl } }
  | none => { streamer := some { running := true, leaseUntil := now + ttl } }

def discard (_video : SessionVideo) : SessionVideo := { streamer := none }

def finished (streamer : Streamer) (now : Nat) : Bool :=
  !streamer.running || now >= streamer.leaseUntil

def keepalive (state : SessionState) (video : SessionVideo) (now ttl : Nat) : SessionVideo :=
  if keepaliveAllowed state then watch video now ttl else video

def stoppedBy (lastKeepalive ttl driverIdleTimeout : Nat) : Nat :=
  lastKeepalive + ttl + driverIdleTimeout

/-- The part of `VideoStreamer#run` immediately after `video_stream` returns.
The driver-return time is observed, `finished?` is checked, and an expired
lease takes the loop to its `ensure` state instead of another stream attempt. -/
structure RunLoop where
  now : Nat
  leaseUntil : Nat
  running : Bool
  deriving DecidableEq, Repr

def afterDriverReturn (leaseUntil driverReturnedAt : Nat) : RunLoop :=
  let observed := { now := driverReturnedAt, leaseUntil := leaseUntil, running := true }
  if finished { running := true, leaseUntil := leaseUntil } driverReturnedAt then
    { observed with running := false }
  else
    observed

theorem before_fix_stopping_keepalive_starts_streamer :
    oldKeepaliveAllowed .stopping = true ∧
      (watch { streamer := none } 10 25).streamer = some { running := true, leaseUntil := 35 } := by
  decide

theorem stopping_keepalive_does_not_start_or_renew
    (video : SessionVideo) (now ttl : Nat) :
    keepalive .stopping video now ttl = video := by
  simp [keepalive, keepaliveAllowed]

theorem one_streamer_per_session (video : SessionVideo) (now ttl : Nat) :
    ((watch video now ttl).streamer.toList.length ≤ 1) := by
  cases video.streamer <;> simp [watch]

theorem discard_prevents_restart_without_watch (video : SessionVideo) :
    (discard video).streamer = none := by
  rfl

theorem lease_expires_at_last_keepalive_plus_ttl (lastKeepalive ttl now : Nat)
    (expired : lastKeepalive + ttl ≤ now) :
    finished { running := true, leaseUntil := lastKeepalive + ttl } now = true := by
  simp [finished, expired]

theorem run_stops_within_lease_plus_driver_idle_timeout
    (lastKeepalive ttl driverIdleTimeout driverReturnedAt : Nat)
    (leaseExpired : lastKeepalive + ttl ≤ driverReturnedAt)
    (driverBound : driverReturnedAt ≤ stoppedBy lastKeepalive ttl driverIdleTimeout) :
    let result := afterDriverReturn (lastKeepalive + ttl) driverReturnedAt
    result.running = false ∧
      result.now ≤ lastKeepalive + ttl + driverIdleTimeout := by
  simp [afterDriverReturn, finished, leaseExpired]
  exact driverBound

end VideoLease
end IosModel
