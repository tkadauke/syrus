import { WorkStatusPill, WorkStatusProgress, WorkStatusStripe } from "../components/WorkStatus"
import { resolveEpicStatus, resolveJobStatus } from "../lib/workStatus"
import { useState } from "react"
import type { CSSProperties, ReactNode } from "react"
import { useQuery } from "@tanstack/react-query"
import { useSearchParams } from "react-router-dom"
import { fetchTheme } from "../api/themes"
import {
  Badge,
  Button,
  Card,
  Checkbox,
  Cluster,
  Inline,
  Input,
  Modal,
  Notice,
  Page,
  PanelMessage,
  Pill,
  PILL_TONE_CLASSES,
  Section,
  SectionHeading,
  Select,
  Skeleton,
  Stack,
  StatusPill,
  Surface,
  Text,
  Toggle,
  TonePill,
  Toolbar,
  type PillTone
} from "../components/ui"
import { useTheme } from "../contexts/ThemeContext"
import { useT } from "../hooks/useT"
import { usePageTitle } from "../hooks/usePageTitle"
import { useColorTokens } from "../lib/colorTokens"
import { EXTENDED_TOKEN_GROUPS, extendedTokenProperties } from "../lib/extendedThemeTokens"
import { semanticColorProperties } from "../lib/semanticColorTokens"

const TOKEN_SPECS: { key: string; cssVar: string }[] = [
  { key: "brand", cssVar: "--color-brand" },
  { key: "brand-emphasis", cssVar: "--color-brand-emphasis" },
  { key: "surface", cssVar: "--color-surface" },
  { key: "surface-raised", cssVar: "--color-surface-raised" },
  { key: "border", cssVar: "--color-border" },
  { key: "text-primary", cssVar: "--color-text-primary" },
  { key: "text-secondary", cssVar: "--color-text-secondary" },
  { key: "success", cssVar: "--color-success" },
  { key: "warning", cssVar: "--color-warning" },
  { key: "danger", cssVar: "--color-danger" },
  { key: "info", cssVar: "--color-info" },
  { key: "neutral", cssVar: "--color-neutral" },
  { key: "on-brand", cssVar: "--color-on-brand" }
]

// Mirrors Theme::EXTENDED_TOKEN_GROUPS (app/models/theme.rb): the non-color
// token groups every primitive below (Button, Surface, Page, ...) is also
// styled from, via the same `var(--token-name)` mechanism as the color
// tokens above. Grouped for display since these read as plain CSS values
// (lengths, font stacks, a shadow), not paintable swatches.
const EXTENDED_TOKEN_GROUP_SPECS: { group: string; key: string; cssVar: string }[] = [
  { group: "shape", key: "radius-control", cssVar: "--radius-control" },
  { group: "shape", key: "radius-panel", cssVar: "--radius-panel" },
  { group: "shape", key: "radius-pill", cssVar: "--radius-pill" },
  { group: "shape", key: "border-width", cssVar: "--border-width" },
  { group: "shadow", key: "shadow-panel", cssVar: "--shadow-panel" },
  { group: "spacing", key: "space-page-x", cssVar: "--space-page-x" },
  { group: "spacing", key: "space-page-y", cssVar: "--space-page-y" },
  { group: "spacing", key: "space-section", cssVar: "--space-section" },
  { group: "spacing", key: "space-section-compact", cssVar: "--space-section-compact" },
  { group: "density", key: "control-height-sm", cssVar: "--control-height-sm" },
  { group: "density", key: "control-height-md", cssVar: "--control-height-md" },
  { group: "density", key: "table-row-height", cssVar: "--table-row-height" },
  { group: "typography", key: "font-sans", cssVar: "--font-sans" },
  { group: "typography", key: "font-mono", cssVar: "--font-mono" },
  { group: "typography", key: "text-page-title", cssVar: "--text-page-title" },
  { group: "typography", key: "text-section-title", cssVar: "--text-section-title" },
  { group: "typography", key: "text-body", cssVar: "--text-body" },
  { group: "typography", key: "text-caption", cssVar: "--text-caption" }
]

const STATUS_PILL_EXAMPLE_STATES = ["queued", "running", "succeeded", "failed", "cancelled"]

export function DesignSystemRoute() {
  const { t } = useT("settings")
  usePageTitle(t("design_system.heading"))
  const { resolvedTheme } = useTheme()
  const [searchParams] = useSearchParams()
  const themeIdParam = searchParams.get("theme_id")
  const themeId = themeIdParam ? Number(themeIdParam) : null

  const previewQuery = useQuery({
    queryKey: ["design-system-theme-preview", themeId],
    queryFn: () => fetchTheme(themeId as number),
    enabled: themeId != null && Number.isFinite(themeId),
    retry: false
  })

  const previewTheme = previewQuery.data?.theme ?? null
  const contrastWarnings = previewQuery.data?.contrast_warnings ?? []
  // Applied on this page's own root <main> only (via inline style below) --
  // never on document.documentElement -- so a draft theme preview can never
  // leak into the surrounding app chrome, sidebar, or other open tabs. Both
  // the color tokens (--color-*) and the non-color shape/shadow/spacing/
  // density/typography tokens (--radius-*, --space-*, --font-*, ...) are
  // scoped the same way, so a preview that only changes non-color tokens
  // still visibly changes the gallery below (control height, corner
  // radius, type scale) instead of just the swatch list.
  const previewColorTokens = previewTheme ? semanticColorProperties(previewTheme.tokens[resolvedTheme] ?? {}) : null
  const previewExtendedTokens = previewTheme ? extendedTokenProperties(previewTheme.tokens) : null
  const previewStyle = previewColorTokens
    ? (Object.fromEntries([
        ...Object.entries(previewColorTokens).map(([key, value]) => [`--color-${key}`, value]),
        ...Object.entries(previewExtendedTokens ?? {}).map(([key, value]) => [`--${key}`, value])
      ]) as CSSProperties)
    : undefined

  const liveTokenValues = useColorTokens(TOKEN_SPECS.map((spec) => spec.cssVar))
  const tokenValues = previewColorTokens ? TOKEN_SPECS.map((spec) => previewColorTokens[spec.key] ?? "") : liveTokenValues

  const liveExtendedTokenValues = useColorTokens(EXTENDED_TOKEN_GROUP_SPECS.map((spec) => spec.cssVar))
  const extendedTokenValues = previewExtendedTokens ? EXTENDED_TOKEN_GROUP_SPECS.map((spec) => previewExtendedTokens[spec.key] ?? "") : liveExtendedTokenValues

  const [checked, setChecked] = useState(true)
  const [toggleOn, setToggleOn] = useState(true)
  const [modalOpen, setModalOpen] = useState(false)

  return (
    <Page.Root aria-label={t("aria_design_system")} data-design-system-preview={previewTheme?.slug} gutter="responsive" size="narrow" style={previewStyle}>
      <Page.Header>
        <Page.HeadingGroup>
          <Page.Title>{t("design_system.heading")}</Page.Title>
          <Page.Description>{t("design_system.description")}</Page.Description>
        </Page.HeadingGroup>
      </Page.Header>

      {themeId != null && previewTheme ? <PanelMessage tone="success">{t("design_system.preview_banner", { name: previewTheme.name })}</PanelMessage> : null}
      {themeId != null && previewQuery.isError ? <PanelMessage tone="error">{t("design_system.preview_not_found")}</PanelMessage> : null}
      {themeId != null && previewTheme && contrastWarnings.length > 0 ? (
        <PanelMessage tone="warning">
          <p className="font-medium">{t("design_system.preview_contrast_warnings_heading")}</p>
          <ul className="mt-1 list-disc space-y-0.5 pl-5">
            {contrastWarnings.map((warning) => (
              <li key={warning}>{warning}</li>
            ))}
          </ul>
        </PanelMessage>
      ) : null}

      <TokenSwatchesSection tokenValues={tokenValues} />
      <ExtendedTokenSwatchesSection tokenValues={extendedTokenValues} />
      <ButtonsSection />
      <FormControlsSection checked={checked} onCheckedChange={setChecked} onToggleChange={setToggleOn} toggleOn={toggleOn} />
      <CardsSection />
      <ModalSection onClose={() => setModalOpen(false)} onOpen={() => setModalOpen(true)} open={modalOpen} />
      <StatusPillsSection />
      <WorkStatusSection />
      <HeadingsSection />
      <SemanticPrimitivesSection />
    </Page.Root>
  )
}

function TokenSwatchesSection({ tokenValues }: { tokenValues: string[] }) {
  const { t } = useT("settings")

  return (
    <section>
      <SectionHeading>{t("design_system.tokens.heading")}</SectionHeading>
      <p className="mt-1 text-sm text-text-secondary">{t("design_system.tokens.description")}</p>
      <div className="mt-4 grid grid-cols-2 gap-3 sm:grid-cols-3 lg:grid-cols-4">
        {TOKEN_SPECS.map((spec, index) => (
          <div className="flex items-center gap-3 rounded border border-border bg-surface p-3" key={spec.key}>
            <span aria-hidden="true" className="h-8 w-8 shrink-0 rounded border border-border" style={{ backgroundColor: tokenValues[index] || undefined }} />
            <div className="min-w-0">
              <div className="truncate text-sm font-medium text-text-primary">{spec.key}</div>
              <div className="truncate text-xs text-text-secondary">{tokenValues[index] || "—"}</div>
            </div>
          </div>
        ))}
      </div>
    </section>
  )
}

function ExtendedTokenSwatchesSection({ tokenValues }: { tokenValues: string[] }) {
  const { t } = useT("settings")
  const valueFor = (key: string) => {
    const index = EXTENDED_TOKEN_GROUP_SPECS.findIndex((spec) => spec.key === key)
    return index === -1 ? "" : tokenValues[index] || ""
  }

  return (
    <section>
      <SectionHeading>{t("design_system.extended_tokens.heading")}</SectionHeading>
      <p className="mt-1 text-sm text-text-secondary">{t("design_system.extended_tokens.description")}</p>
      <div className="mt-4 grid grid-cols-1 gap-4 sm:grid-cols-2 lg:grid-cols-3">
        {EXTENDED_TOKEN_GROUPS.map((group) => (
          // min-w-0 keeps this grid item sized to its track instead of growing to
          // fit a long nowrap value below (e.g. a full font-stack string) -- without
          // it, the card's own auto min-width is its max-content width, which can
          // exceed the track/viewport and force the whole grid (and page) to
          // overflow horizontally, especially at mobile widths.
          <div className="min-w-0 rounded border border-border bg-surface p-3" key={group}>
            <div className="flex items-center justify-between gap-2">
              <span className="text-sm font-medium text-text-primary">{t(`design_system.extended_tokens.groups.${group}`)}</span>
              <ExtendedTokenGroupDemo group={group} valueFor={valueFor} />
            </div>
            <dl className="mt-2 space-y-1">
              {EXTENDED_TOKEN_GROUP_SPECS.filter((spec) => spec.group === group).map((spec) => (
                <div className="flex items-center justify-between gap-2" key={spec.key}>
                  {/* shrink-0 (and no truncate) on the label: these are short, fixed
                      key names that should never lose the shrink fight against a long
                      value sharing the row -- only the value below truncates. */}
                  <dt className="shrink-0 text-xs text-text-secondary">{spec.key}</dt>
                  <dd className="min-w-0 truncate font-mono text-xs text-text-primary" title={valueFor(spec.key) || undefined}>
                    {valueFor(spec.key) || "—"}
                  </dd>
                </div>
              ))}
            </dl>
          </div>
        ))}
      </div>
    </section>
  )
}

// A small live visual per group so shape/shadow/density/typography changes
// are seen, not just read as text -- the same values, rendered directly
// from the resolved token values rather than relying on other sections'
// primitives to pick up the cascade.
function ExtendedTokenGroupDemo({ group, valueFor }: { group: string; valueFor: (key: string) => string }) {
  if (group === "shape") {
    return (
      <span
        aria-hidden="true"
        className="h-8 w-12 shrink-0 border-border bg-surface-raised"
        style={{ borderRadius: valueFor("radius-panel") || undefined, borderWidth: valueFor("border-width") || undefined, borderStyle: "solid" }}
      />
    )
  }
  if (group === "shadow") {
    return <span aria-hidden="true" className="h-8 w-12 shrink-0 rounded bg-surface-raised" style={{ boxShadow: valueFor("shadow-panel") || undefined }} />
  }
  if (group === "density") {
    return <span aria-hidden="true" className="w-12 shrink-0 rounded bg-brand" style={{ height: valueFor("control-height-sm") || undefined }} />
  }
  if (group === "typography") {
    return (
      <span
        aria-hidden="true"
        className="shrink-0 text-text-primary"
        style={{ fontFamily: valueFor("font-sans") || undefined, fontSize: valueFor("text-body") || undefined }}
      >
        Aa
      </span>
    )
  }
  return (
    <span
      aria-hidden="true"
      className="shrink-0 border border-dashed border-border bg-surface-raised"
      style={{ padding: valueFor("space-section-compact") || undefined }}
    >
      <span className="block h-2 w-2 bg-brand" />
    </span>
  )
}

function ButtonsSection() {
  const { t } = useT("settings")

  return (
    <section>
      <SectionHeading>{t("design_system.buttons.heading")}</SectionHeading>
      <p className="mt-1 text-sm text-text-secondary">{t("design_system.buttons.description")}</p>
      <div className="mt-4 flex flex-wrap items-center gap-3">
        <Button variant="primary">{t("design_system.buttons.primary")}</Button>
        <Button variant="secondary">{t("design_system.buttons.secondary")}</Button>
        <Button variant="danger">{t("design_system.buttons.danger")}</Button>
        <Button variant="success">{t("design_system.buttons.success")}</Button>
      </div>
      <div className="mt-3 flex flex-wrap items-center gap-3">
        <Button size="sm" variant="primary">
          {t("design_system.buttons.primary")}
        </Button>
        <Button size="sm" variant="secondary">
          {t("design_system.buttons.secondary")}
        </Button>
        <Button disabled variant="primary">
          {t("design_system.buttons.disabled")}
        </Button>
      </div>
    </section>
  )
}

function FormControlsSection({
  checked,
  onCheckedChange,
  toggleOn,
  onToggleChange
}: {
  checked: boolean
  onCheckedChange: (checked: boolean) => void
  toggleOn: boolean
  onToggleChange: (checked: boolean) => void
}) {
  const { t } = useT("settings")

  return (
    <section>
      <SectionHeading>{t("design_system.form.heading")}</SectionHeading>
      <p className="mt-1 text-sm text-text-secondary">{t("design_system.form.description")}</p>
      <div className="mt-4 grid gap-4 sm:grid-cols-2">
        <Field label={t("design_system.form.input_label")}>
          <Input placeholder={t("design_system.form.input_placeholder")} />
        </Field>
        <Field label={t("design_system.form.input_invalid_label")}>
          <Input defaultValue={t("design_system.form.input_invalid_value")} invalid />
        </Field>
        <Field label={t("design_system.form.select_label")}>
          <Select defaultValue="light">
            <option value="light">Light</option>
            <option value="dark">Dark</option>
            <option value="system">System</option>
          </Select>
        </Field>
        <div className="flex flex-col justify-center gap-3">
          <Checkbox checked={checked} label={t("design_system.form.checkbox_label")} onChange={(event) => onCheckedChange(event.target.checked)} />
          <Toggle checked={toggleOn} label={t("design_system.form.toggle_label")} onChange={onToggleChange} />
        </div>
      </div>
    </section>
  )
}

function Field({ label, children }: { label: string; children: ReactNode }) {
  return (
    <label className="block text-sm font-medium text-text-primary">
      {label}
      <div className="mt-2">{children}</div>
    </label>
  )
}

function CardsSection() {
  const { t } = useT("settings")

  return (
    <section>
      <SectionHeading>{t("design_system.cards.heading")}</SectionHeading>
      <p className="mt-1 text-sm text-text-secondary">{t("design_system.cards.description")}</p>
      <div className="mt-4 flex flex-wrap gap-4">
        <Card>
          <SectionHeading as="h3">{t("design_system.cards.base_title")}</SectionHeading>
          <p className="mt-1 text-sm text-text-secondary">{t("design_system.cards.base_body")}</p>
        </Card>
        <Card variant="preview">
          <SectionHeading as="h3">{t("design_system.cards.preview_title")}</SectionHeading>
          <p className="mt-1 text-sm text-text-secondary">{t("design_system.cards.base_body")}</p>
        </Card>
        <Card compact variant="preview">
          <Skeleton className="h-4 w-3/4" />
          <Skeleton className="mt-2 h-4 w-1/2" />
        </Card>
      </div>
    </section>
  )
}

function ModalSection({ open, onOpen, onClose }: { open: boolean; onOpen: () => void; onClose: () => void }) {
  const { t } = useT("settings")

  return (
    <section>
      <SectionHeading>{t("design_system.modal.heading")}</SectionHeading>
      <p className="mt-1 text-sm text-text-secondary">{t("design_system.modal.description")}</p>
      <div className="mt-4">
        <Button onClick={onOpen}>{t("design_system.modal.open")}</Button>
      </div>
      <Modal label={t("design_system.modal.title")} onClose={onClose} open={open}>
        <SectionHeading as="h3">{t("design_system.modal.title")}</SectionHeading>
        <p className="mt-2 text-sm text-text-secondary">{t("design_system.modal.body")}</p>
        <div className="mt-4 flex justify-end">
          <Button onClick={onClose} variant="secondary">
            {t("design_system.modal.close")}
          </Button>
        </div>
      </Modal>
    </section>
  )
}

function WorkStatusSection() {
  const { t } = useT("common")
  const counts = { queued: 1, running: 1, landing: 1, merged: 1 }
  return (
    <section>
      <SectionHeading>{t("work_status.heading")}</SectionHeading>
      <div className="mt-3 max-w-xl overflow-hidden rounded-[var(--radius-panel)] border border-border bg-surface">
        <div className="flex items-center gap-4 px-4 py-3">
          <WorkStatusPill status={resolveEpicStatus({ state: "in_progress" })} />
          <div className="min-w-0 flex-1">
            <WorkStatusProgress counts={counts} total={4} />
          </div>
        </div>
        {Object.keys(counts).map((state) => {
          const status = resolveJobStatus({ state })
          return (
            <div key={state} className="relative flex items-center justify-between gap-3 border-t border-border py-3 pe-4 ps-5">
              <WorkStatusStripe status={status} />
              <code className="text-xs text-text-secondary">job.{state}</code>
              <WorkStatusPill status={status} striped />
            </div>
          )
        })}
      </div>
      <div className="mt-4 flex flex-wrap gap-2">
        {["triaging", "coding", "repairing", "landing", "implemented", "approved", "failed", "paused", "restricted"].map((state) => (
          <WorkStatusPill key={state} status={resolveJobStatus({ state })} compact />
        ))}
      </div>
    </section>
  )
}

function StatusPillsSection() {
  const { t } = useT("settings")
  const tones = Object.keys(PILL_TONE_CLASSES) as PillTone[]

  return (
    <section>
      <SectionHeading>{t("design_system.status.heading")}</SectionHeading>
      <p className="mt-1 text-sm text-text-secondary">{t("design_system.status.description")}</p>
      <SectionHeading as="h3" className="mt-4 text-sm">
        {t("design_system.status.tones_heading")}
      </SectionHeading>
      <div className="mt-2 flex flex-wrap gap-2">
        {tones.map((tone) => (
          <TonePill key={tone} tone={tone}>
            {tone}
          </TonePill>
        ))}
      </div>
      <SectionHeading as="h3" className="mt-4 text-sm">
        {t("design_system.status.states_heading")}
      </SectionHeading>
      <div className="mt-2 flex flex-wrap gap-2">
        {STATUS_PILL_EXAMPLE_STATES.map((state) => (
          <StatusPill key={state} state={state} />
        ))}
      </div>
    </section>
  )
}

function HeadingsSection() {
  const { t } = useT("settings")

  return (
    <section>
      <SectionHeading>{t("design_system.headings.heading")}</SectionHeading>
      <p className="mt-1 text-sm text-text-secondary">{t("design_system.headings.description")}</p>
      <div className="mt-4 space-y-3 rounded border border-border bg-surface p-4">
        <Page.Title>{t("design_system.headings.page_example")}</Page.Title>
        <SectionHeading>{t("design_system.headings.section_example")}</SectionHeading>
        <SectionHeading as="h3">{t("design_system.headings.subsection_example")}</SectionHeading>
      </div>
    </section>
  )
}

function SemanticPrimitivesSection() {
  const { t } = useT("settings")

  return (
    <Section.Root>
      <Section.Header>
        <div>
          <Section.Title>{t("design_system.semantic.heading")}</Section.Title>
          <Section.Description>{t("design_system.semantic.description")}</Section.Description>
        </div>
        <Section.Actions>
          <Badge tone="info">{t("design_system.semantic.badge")}</Badge>
          <Pill active tone="success">
            {t("design_system.semantic.pill")}
          </Pill>
        </Section.Actions>
      </Section.Header>
      <Section.Body className="space-y-4" padding="md">
        <Notice title={t("design_system.semantic.notice_title")} tone="info">
          <Text as="span" tone="info">
            {t("design_system.semantic.notice_body")}
          </Text>
          <Notice.Actions>
            <Button size="sm" variant="secondary">
              {t("design_system.buttons.secondary")}
            </Button>
          </Notice.Actions>
        </Notice>
        <Toolbar aria-label={t("design_system.semantic.toolbar_aria")}>
          <Inline gap="xs" wrap>
            <Button size="sm" variant="primary">
              {t("design_system.buttons.primary")}
            </Button>
            <Button size="sm" variant="secondary">
              {t("design_system.buttons.secondary")}
            </Button>
          </Inline>
          <Cluster gap="xs">
            <Badge tone="warning">{t("design_system.semantic.warning_badge")}</Badge>
            <Badge tone="neutral">{t("design_system.semantic.neutral_badge")}</Badge>
          </Cluster>
        </Toolbar>
        <div className="grid gap-3 sm:grid-cols-3">
          <Surface variant="panel">
            <Stack gap="xs">
              <Text variant="label">{t("design_system.semantic.surface_panel_label")}</Text>
              <Text>{t("design_system.semantic.surface_panel_body")}</Text>
            </Stack>
          </Surface>
          <Surface variant="inset">
            <Stack gap="xs">
              <Text variant="label">{t("design_system.semantic.surface_inset_label")}</Text>
              <Text muted>{t("design_system.semantic.surface_inset_body")}</Text>
            </Stack>
          </Surface>
          <Surface variant="success">
            <Stack gap="xs">
              <Text tone="success" variant="label">
                {t("design_system.semantic.surface_success_label")}
              </Text>
              <Text tone="success">{t("design_system.semantic.surface_success_body")}</Text>
            </Stack>
          </Surface>
        </div>
      </Section.Body>
    </Section.Root>
  )
}
