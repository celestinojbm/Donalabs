import FadeContent from "@/components/reactbits/FadeContent"
import { TOOLS } from "@/lib/tools"

export function ToolDiagram() {
  return (
    <div id="herramientas" className="scroll-mt-8">
      <div className="grid items-center gap-4 sm:grid-cols-[auto_minmax(0,1fr)] sm:gap-x-0">
        <p className="w-fit rounded-lg border bg-card px-4 py-3 text-sm font-semibold sm:mr-6">
          Tus proyectos
        </p>
        <div className="border-l border-border pl-4">
          <FadeContent
            effect="fade"
            blur={false}
            duration={0.45}
            initialOpacity={0.4}
            stagger={0.07}
            staggerFrom="start"
            threshold={0.2}
            className="flex flex-col gap-2"
          >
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
                    <span className="block text-sm text-muted-foreground">
                      {tool.line}
                    </span>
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
