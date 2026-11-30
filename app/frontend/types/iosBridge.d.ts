import type { NativeIntakeHandler } from "../routes/chat/nativeIntake"

// The iOS app's WKWebView script-message handlers. Every handler lives in this
// one declaration: a second `declare global` redeclaring `Window.webkit` with a
// different shape is a conflict that `skipLibCheck` hides inside a .d.ts, and
// whichever declaration wins silently drops the other handler from the type.
declare global {
  interface Window {
    webkit?: {
      messageHandlers?: {
        syrusAppSettings?: {
          postMessage(message: null): void
        }
        syrusIntake?: NativeIntakeHandler
        syrusLiveActivity?: {
          postMessage(message: { action: "start"; job_id: number }): void
        }
      }
    }
  }
}
