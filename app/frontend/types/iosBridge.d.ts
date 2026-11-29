export {}

declare global {
  type SyrusNativeIntakeRequest = {
    action: "list" | "read" | "readChunk" | "acknowledge" | "capture" | "stopScreencast" | "cancelScreencast"
    id?: string
    source?: "camera" | "photos" | "files" | "scan" | "screencast"
    chatPath?: string
    offset?: number
    length?: number
  }

  interface Window {
    webkit?: {
      messageHandlers?: {
        syrusIntake?: {
          postMessage(request: SyrusNativeIntakeRequest): Promise<unknown>
        }
        syrusAppSettings?: {
          postMessage(message: null): void
        }
      }
    }
  }
}
