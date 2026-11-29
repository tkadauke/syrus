import type { NativeIntakeHandler } from "../routes/chat/nativeIntake"

export {}

declare global {
  interface Window {
    webkit?: {
      messageHandlers?: {
        syrusIntake?: NativeIntakeHandler
        syrusAppSettings?: {
          postMessage(message: null): void
        }
      }
    }
  }
}
