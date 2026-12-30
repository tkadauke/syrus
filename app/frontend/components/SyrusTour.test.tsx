import { render, screen } from "@testing-library/react"
import { describe, expect, it, vi } from "vitest"
import { SyrusTour } from "./SyrusTour"

vi.mock("react-joyride", () => ({
  Joyride: ({ styles }: { styles: { buttonPrimary: React.CSSProperties } }) => (
    <button style={styles.buttonPrimary}>Next</button>
  )
}))

describe("SyrusTour", () => {
  it("uses token-derived text color for the Joyride primary button", () => {
    const style = document.documentElement.style
    const previous = style.getPropertyValue("--color-on-brand")
    try {
      style.setProperty("--color-on-brand", "rgb(255, 252, 248)")
      render(<SyrusTour run steps={[{ target: "body", content: "Tour step" }]} />)
      expect(screen.getByRole("button", { name: "Next" })).toHaveStyle({ color: "rgb(255, 252, 248)" })
    } finally {
      style.setProperty("--color-on-brand", previous)
    }
  })
})
