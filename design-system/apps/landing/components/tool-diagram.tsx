import FadeContent from "@/components/reactbits/FadeContent"
import { PROJECTS, TOOLS } from "@/lib/tools"

const reveal = {
  effect: "fade" as const,
  blur: false,
  duration: 0.45,
  initialOpacity: 0.4,
  stagger: 0.07,
  staggerFrom: "start" as const,
  threshold: 0.2,
}

export function ToolDiagram() {
  return (
    <div id="herramientas" className="@container scroll-mt-8">
      <div className="flex flex-col gap-3 @min-[36rem]:grid @min-[36rem]:grid-cols-[minmax(0,0.9fr)_auto_minmax(0,1.15fr)] @min-[36rem]:items-center @min-[36rem]:gap-3">
        <div className="flex min-w-0 flex-col gap-2">
          <p className="text-xs font-medium text-muted-foreground">Tus proyectos</p>
          <FadeContent {...reveal} className="flex flex-col gap-2">
            {PROJECTS.map((project) => (
              <div key={project.name} className="rounded-lg border bg-card px-3 py-2.5">
                <span className="block text-sm font-medium">{project.name}</span>
                <span className="block text-sm text-muted-foreground">{project.line}</span>
              </div>
            ))}
          </FadeContent>
        </div>

        <p className="flex items-center gap-3 text-center text-xs whitespace-nowrap text-muted-foreground @min-[36rem]:flex-col @min-[36rem]:gap-2 @min-[36rem]:px-2">
          <span className="h-px w-8 bg-border @min-[36rem]:hidden" aria-hidden="true" />
          <span className="hidden h-8 w-px bg-border @min-[36rem]:block" aria-hidden="true" />
          se conectan a
          <span className="h-px w-8 bg-border @min-[36rem]:hidden" aria-hidden="true" />
          <span className="hidden h-8 w-px bg-border @min-[36rem]:block" aria-hidden="true" />
        </p>

        <div className="flex min-w-0 flex-col gap-2">
          <p className="text-xs font-medium text-muted-foreground">
            Herramientas compartidas
          </p>
          <FadeContent {...reveal} className="flex flex-col gap-2">
            {TOOLS.map((tool) => {
              const Icon = tool.Icon
              return (
                <a
                  key={tool.id}
                  href={`#${tool.id}`}
                  className="flex items-start gap-3 rounded-lg border bg-card px-3 py-2.5 transition-colors hover:bg-muted focus-visible:ring-3 focus-visible:ring-ring/50 focus-visible:outline-none"
                >
                  <Icon className="mt-0.5 size-4 shrink-0" aria-hidden="true" />
                  <span className="min-w-0">
                    <span className="block text-sm font-medium">{tool.name}</span>
                    <span className="block text-sm text-muted-foreground">{tool.line}</span>
                  </span>
                </a>
              )
            })}
          </FadeContent>
        </div>
      </div>
    </div>
  )
}
