import type { CSSProperties } from "react"

import { Separator } from "@donalabs/ui/components/separator"

import { BenchPoster } from "@/components/bench/poster"
import { BenchStage } from "@/components/bench/stage"
import { BrandStarBorder } from "@/components/brand-star-border"
import { ContactForm } from "@/components/contact-form"
import { SiteHeader } from "@/components/site-header"
import { BAYS, LOOSE_TOOL } from "@/components/bench/model"
import FadeContent from "@/components/reactbits/FadeContent"
import ScrollReveal from "@/components/reactbits/ScrollReveal"
import SpotlightCard from "@/components/reactbits/SpotlightCard"

const FACTS = [
  {
    title: "El borde",
    body: "Hay una red común, donalabs_edge. Otro proyecto se engancha a ella y llama a un servicio por su nombre. En la figura, ese enganche es el pulso: corre por el embarrado y no entra en ningún cajón.",
  },
  {
    title: "La pila",
    body: "Cada servicio es su propio aparato, con la versión fijada. Puedes tener uno en marcha o todos. El de al lado no se entera.",
  },
  {
    title: "El cajón",
    body: "La base de cada aparato se queda en una red privada. No se publica en el borde. Por eso el cajón de la figura no tiene cable.",
  },
  {
    title: "La puerta",
    body: "Por defecto un servicio solo responde en tu máquina. Abrirlo hacia fuera es un proxy aparte. En esta mesa la falleba sigue echada.",
  },
] as const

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
                containerClassName="max-w-[16ch] text-4xl font-semibold tracking-tight text-balance sm:text-5xl"
              >
                {"Tus proyectos se enganchan al mismo borde."}
              </ScrollReveal>
              <FadeContent {...fade} className="flex flex-col gap-6">
                <p className="max-w-[42rem] text-base leading-relaxed text-muted-foreground">
                  DonaLabs no es un producto. Es la infraestructura self-hosted que
                  montas una vez y reutilizas: secretos, agenda, analítica, diseño,
                  automatización y un chat de IA. Tus otros proyectos se enganchan
                  al borde. Las bases se quedan en su cajón.
                </p>
                <div>
                  <BrandStarBorder as="a" href="#escribir">
                    Escribir
                  </BrandStarBorder>
                </div>
              </FadeContent>
            </div>
            <div className="bench-slot lg:col-span-7">
              <div className="bench-poster">
                <BenchPoster />
              </div>
              <BenchStage />
            </div>
          </div>
        </section>

        <section id="como-funciona" className="scroll-mt-8 border-t px-5 py-16 sm:px-8">
          <div className="mx-auto flex max-w-6xl flex-col gap-10">
            <ScrollReveal
              as="h2"
              enableBlur={false}
              baseRotation={0}
              baseOffset={0}
              baseOpacity={0.2}
              effect="fade"
              mode="enter"
              duration={0.6}
              containerClassName="max-w-[20ch] text-2xl font-semibold tracking-tight"
            >
              {"Cómo está armado"}
            </ScrollReveal>
            <FadeContent {...fade}>
              <div className="grid gap-8 sm:grid-cols-2">
                {FACTS.map((fact) => (
                  <SpotlightCard
                    key={fact.title}
                    className="rounded-xl p-0! shadow-none"
                    spotlightColor="var(--foreground)"
                    intensity={0.07}
                    spotlightSize={220}
                    softness={0.9}
                    borderGlow={0}
                    proximity={40}
                    ambient={false}
                    flare={false}
                    grain={0}
                    style={
                      {
                        "--spotlight-card-surface": "transparent",
                        "--spotlight-card-border": "transparent",
                        "--spotlight-card-shadow": "none",
                      } as CSSProperties
                    }
                  >
                    <div className="flex flex-col gap-2">
                      <ScrollReveal
                        as="h3"
                        enableBlur={false}
                        baseRotation={0}
                        baseOffset={0}
                        baseOpacity={0.35}
                        effect="fade"
                        mode="enter"
                        duration={0.45}
                        containerClassName="text-lg font-medium"
                      >
                        {fact.title}
                      </ScrollReveal>
                      <p className="max-w-[46ch] text-sm leading-relaxed text-muted-foreground">
                        {fact.body}
                      </p>
                    </div>
                  </SpotlightCard>
                ))}
              </div>
            </FadeContent>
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
                {BAYS.map((bay) => (
                  <li
                    key={bay.id}
                    className="flex flex-col gap-1 border-b py-5 sm:flex-row sm:gap-10"
                  >
                    <span className="font-medium sm:w-40 sm:shrink-0">{bay.name}</span>
                    <span className="text-muted-foreground">{bay.line}</span>
                  </li>
                ))}
                <li className="flex flex-col gap-1 border-b py-5 sm:flex-row sm:gap-10">
                  <span className="font-medium sm:w-40 sm:shrink-0">{LOOSE_TOOL.name}</span>
                  <span className="text-muted-foreground">{LOOSE_TOOL.line}</span>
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
                {"Si quieres enganchar un proyecto, escríbeme."}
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
