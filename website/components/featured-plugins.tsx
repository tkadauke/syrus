import { localizedHref, type Locale } from "../lib/locales"
import { featuredPluginSectionCopy, type FeaturedPlugin } from "../lib/featured-plugins"
import { SectionHeader } from "./section"
import { RevealGroup, RevealItem } from "./reveal"

export function FeaturedPlugins({ plugins, locale }: { plugins: readonly FeaturedPlugin[]; locale: Locale }) {
  if (plugins.length === 0) return null

  if (locale !== "en" && locale !== "de") throw new Error(`No featured-plugin section copy for locale: ${locale}`)
  const copy = featuredPluginSectionCopy[locale]

  return (
    <section id="featured-plugins" className="relative py-24 sm:py-32" data-featured-plugin-count={plugins.length}>
      <div aria-hidden className="aurora -left-32 top-24 h-72 w-72 bg-clay/15" />
      <div className="wrap relative">
        <SectionHeader eyebrow={copy.eyebrow} title={copy.title} subtitle={copy.subtitle} />

        <RevealGroup className="mt-14 grid grid-cols-1 gap-5 md:grid-cols-2" stagger={0.09}>
          {plugins.map((plugin) => (
            <RevealItem key={plugin.slug} className={plugins.length === 1 ? "md:col-span-2" : undefined}>
              <article className="card group relative flex h-full flex-col overflow-hidden p-6 sm:p-8">
                <div aria-hidden className="absolute -right-20 -top-20 size-52 rounded-full bg-clay/10 blur-3xl" />
                <div className="relative flex items-start gap-4">
                  <span className="plugin-icon-tile size-14 shrink-0 rounded-xl">
                    <img src={plugin.iconUrl} alt="" aria-hidden="true" className="h-full w-full object-contain" />
                  </span>
                  <div className="min-w-0 pt-0.5">
                    <div className="flex flex-wrap items-center gap-2">
                      <p className="text-xl font-semibold tracking-tight text-cream">{plugin.displayName}</p>
                      <span className="rounded-full bg-white/8 px-2.5 py-1 font-mono text-[0.68rem] uppercase tracking-wide text-cream-dim">
                        {plugin.presentation?.badge || plugin.category}
                      </span>
                    </div>
                    <p className="mt-1 font-mono text-[0.7rem] uppercase tracking-[0.12em] text-cream-faint">{plugin.category}</p>
                  </div>
                </div>

                <div className="relative mt-7 flex flex-1 flex-col">
                  <h3 className="text-balance font-serif text-3xl leading-tight text-cream sm:text-4xl">{plugin.headline}</h3>
                  <p className="mt-4 max-w-2xl text-pretty text-[0.96rem] leading-7 text-cream-dim">{plugin.description}</p>
                  <div className="mt-7 flex flex-wrap items-center gap-x-5 gap-y-3">
                    <a
                      href={localizedHref(plugin.href, locale)}
                      className="rounded-lg bg-clay px-4 py-2.5 text-sm font-semibold text-on-accent transition-colors hover:bg-clay-bright"
                    >
                      {plugin.detailLabel} <span aria-hidden>→</span>
                    </a>
                    {plugin.externalLink ? (
                      <a
                        href={plugin.externalLink.href}
                        rel="noreferrer"
                        className="text-sm font-medium text-clay-bright underline decoration-clay/40 underline-offset-4 hover:text-cream"
                      >
                        {plugin.externalLink.label} <span aria-hidden>↗</span>
                      </a>
                    ) : null}
                  </div>
                </div>
              </article>
            </RevealItem>
          ))}
        </RevealGroup>
      </div>
    </section>
  )
}
