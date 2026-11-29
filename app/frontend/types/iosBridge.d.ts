export {}

declare global {
  interface Window {
    webkit?: {
      messageHandlers?: {
        syrusAppSettings?: {
          postMessage(message: null): void
        }
      }
    }
  }
}
