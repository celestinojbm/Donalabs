import { Separator } from "@donalabs/ui/components/separator"

import { BrandStarBorder } from "@/components/brand-star-border"
import { ContactForm } from "@/components/contact-form"
import { SiteHeader } from "@/components/site-header"
import { ToolDiagram } from "@/components/tool-diagram"
import FadeContent from "@/components/reactbits/FadeContent"
import ScrollReveal from "@/components/reactbits/ScrollReveal"
import { MEDIA_TOOL, TOOLS } from "@/lib/tools"

const fade = {
  effect: "fade" as const,
  blur: false,
  duration: 0.6,
  initialOpacity: 0.45,
  threshold: 0.2,
}

export default function HomePage() {
  return (
    <>
      <a
        href="#contenido"
        className="sr-only focus:not-sr-only focus:fixed focus:top-3 focus:left-3 focus:z-50 focus:rounded-lg focus:bg-primary focus:px-3 focus:py-2 focus:text-primary-foreground"
      >
        Saltar al contenido
      </a>
      <SiteHeader />
      <main id="contenido">
        <section className="px-5 py-14 sm:px-8 sm:py-20">
          <div className="mx-auto grid max-w-6xl items-start gap-12 lg:grid-cols-12 lg:gap-10">
            <div className="flex flex-col gap-6 lg:col-span-5">
              <ScrollReveal
                as="h1"
                enableBlur={false}
                baseRotation={0}
                baseOffset={0}
                baseOpacity={0.2}
                effect="fade"
                mode="enter"
                duration={0.7}
                containerClassName="max-w-[18ch] text-4xl font-semibold tracking-tight text-balance sm:text-5xl"
              >
                {"Tus proyectos usan las mismas herramientas."}
              </ScrollReveal>
              <FadeContent {...fade} className="flex flex-col gap-6">
                <p className="max-w-[42rem] text-base leading-relaxed text-muted-foreground">
                  DonaLabs no es un producto. Lo montas una vez en tu máquina y
                  lo reutilizas: contraseñas, agenda, analítica, diseño,
                  automatizaciones y un chat de IA. Tus proyectos se conectan a
                  esas herramientas.
                </p>
                <div>
                  <BrandStarBorder as="a" href="#escribir">
                    Escribir
                  </BrandStarBorder>
                </div>
              </FadeContent>
            </div>
            <div className="lg:col-span-7">
              <ToolDiagram />
            </div>
          </div>
        </section>

        <section id="servicios" className="scroll-mt-8 border-t px-5 py-16 sm:px-8">
          <div className="mx-auto flex max-w-6xl flex-col gap-8">
            <ScrollReveal
              as="h2"
              enableBlur={false}
              baseRotation={0}
              baseOffset={0}
              baseOpacity={0.2}
              effect="fade"
              mode="enter"
              duration={0.6}
              containerClassName="text-2xl font-semibold tracking-tight"
            >
              {"Servicios"}
            </ScrollReveal>
            <FadeContent {...fade}>
              <ul className="flex flex-col">
                {TOOLS.map((tool) => (
                  <li
                    key={tool.id}
                    id={tool.id}
                    className="flex scroll-mt-8 flex-col gap-1 border-b py-5 sm:flex-row sm:gap-10"
                  >
                    <span className="font-medium sm:w-40 sm:shrink-0">{tool.name}</span>
                    <span className="text-muted-foreground">{tool.line}</span>
                  </li>
                ))}
                <li
                  id={MEDIA_TOOL.id}
                  className="flex scroll-mt-8 flex-col gap-1 border-b py-5 sm:flex-row sm:gap-10"
                >
                  <span className="font-medium sm:w-40 sm:shrink-0">
                    {MEDIA_TOOL.name}
                  </span>
                  <span className="text-muted-foreground">{MEDIA_TOOL.line}</span>
                </li>
              </ul>
            </FadeContent>
          </div>
        </section>

        <section id="escribir" className="scroll-mt-8 border-t px-5 py-16 sm:px-8">
          <div className="mx-auto flex max-w-6xl flex-col gap-6">
            <FadeContent {...fade} className="flex max-w-xl flex-col gap-3">
              <ScrollReveal
                as="h2"
                enableBlur={false}
                baseRotation={0}
                baseOffset={0}
                baseOpacity={0.2}
                effect="fade"
                mode="enter"
                duration={0.6}
                containerClassName="text-2xl font-semibold tracking-tight"
              >
                {"Si quieres usar esto en un proyecto, escríbeme."}
              </ScrollReveal>
              <p className="text-sm leading-relaxed text-muted-foreground">
                Deja tu correo. Si la hoja está conectada, lo anoto. Desde aquí
                no te mando ningún mensaje.
              </p>
            </FadeContent>
            <ContactForm />
          </div>
        </section>
      </main>
      <Separator />
      <footer className="px-5 py-8 text-sm text-muted-foreground sm:px-8">
        <div className="mx-auto flex max-w-6xl flex-col gap-2">
          <p>DonaLabs · infraestructura self-hosted</p>
          <p className="text-xs">
            Movimiento: React Bits de David Haz, MIT con Commons Clause. Va dentro
            de esta página y no es un kit para redistribuir.
          </p>
        </div>
      </footer>
    </>
  )
}
