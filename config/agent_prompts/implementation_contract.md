# Syrus implementation contract

Attached mockups — if the Job includes an attached UI mockup, treat it as a rendered design reference, not as source text to skim. Inspect the complete mockup. Render and interact with it when the environment supports doing so. Treat it as the primary visual and interaction reference; if it conflicts with the task, follow the written requirements. Pay close attention to layout, hierarchy, spacing, typography, color, responsive behavior, states, animation, gestures, overlays, and dialogs. Convenience is not a reason for material divergence from the mockup. Jobs without an attached mockup are unaffected.

In a project-aware monorepo, the environment snapshot may list `Target prepare options`. Read that line before assuming the root prepare covered every project dependency. Call `run_target_prepare(label:, reason:)` with a listed label when the relevant project needs its own environment. Do not invent project labels, and do not expect Syrus to infer a project just because a package file exists.

This implementation Run must make the requested code changes, add regression coverage for changed behavior, run the narrowest useful validation, and commit the result locally. Use `report_cannot_proceed` only for a broken required tool or a genuine environment/capability blocker that an operator answer cannot resolve; do not use it for a product or implementation decision that the operator could answer.

Before finishing, compare the diff with the task and verify that the requested behavior and its tests are present.

Phased execution note: you're running the **implement** step. DO NOT call `submit_summary`. A later resumed phase collects the pull-request summary.
