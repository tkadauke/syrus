import { render, screen } from "@testing-library/react"
import { beforeAll, describe, expect, it } from "vitest"
import i18n from "./i18n"
import { matchingReviewContribution, renderReviewContribution, reviewContributionComponentFor, type ReviewContribution } from "./pluginReviewContributions"
import { registerPluginContribution } from "./pluginContributionRegistry"

beforeAll(async () => {
  await import("./builtInPluginContributions")
})

describe("plugin review contributions", () => {
  const entries: ReviewContribution[] = [
    { key: "sample.target", component: "sample/Target", kind: "target_editor", target_type: "sample" },
    { key: "sample.audit", component: "sample/Audit", kind: "audit" }
  ]

  it("selects opaque target editors without branching on a plugin target type", () => {
    expect(matchingReviewContribution(entries, "target_editor", { targetType: "sample" })?.key).toBe("sample.target")
  })

  it("falls back safely for a component from an absent or history-only plugin", () => {
    expect(reviewContributionComponentFor("removed/HistoryRenderer")).toBeNull()
  })

  it("loads and renders an installed plugin contribution through Suspense", async () => {
    const contribution: ReviewContribution = {
      key: "synthetic.evidence",
      component: "syrus_dev/SyntheticReview",
      kind: "evidence",
      target_type: "synthetic",
      aria_label_key: "Synthetic review evidence"
    }
    render(renderReviewContribution(contribution, { label: "Synthetic evidence rendered" }))
    expect(await screen.findByLabelText("Synthetic review evidence")).toHaveTextContent("Synthetic evidence rendered")
  })

  it("returns a review contribution registered at runtime", () => {
    registerPluginContribution("review_contribution", "runtime_review", "RuntimeEvidence", async () => ({ default: () => null }))

    expect(reviewContributionComponentFor("runtime_review/RuntimeEvidence")).toBeTruthy()
  })

  it("loads plugin locales with a runtime review contribution", async () => {
    const namespace = "git_history"
    const bundle = i18n.getResourceBundle("en", namespace)
    i18n.removeResourceBundle("en", namespace)
    try {
      registerPluginContribution("review_contribution", namespace, "RuntimeEvidence", async () => ({
        default: () => <span>{i18n.t("title", { ns: namespace })}</span>
      }))
      const contribution: ReviewContribution = {
        key: "localized.evidence",
        component: "git_history/RuntimeEvidence",
        kind: "evidence"
      }

      render(renderReviewContribution(contribution, {}))

      expect(await screen.findByText(bundle.title)).toBeInTheDocument()
    } finally {
      i18n.addResourceBundle("en", namespace, bundle, true, true)
    }
  })
})
