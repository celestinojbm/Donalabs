import {
  CalendarIcon,
  ChartColumnIcon,
  KeyRoundIcon,
  MessageSquareIcon,
  PenLineIcon,
  WorkflowIcon,
  type LucideIcon,
} from "lucide-react"

export type Tool = {
  id: string
  name: string
  line: string
  Icon: LucideIcon
}

export const TOOLS: Tool[] = [
  {
    id: "vaultwarden",
    name: "Vaultwarden",
    line: "Guarda tus contraseñas y claves",
    Icon: KeyRoundIcon,
  },
  {
    id: "cal",
    name: "Cal.com",
    line: "Agenda y reservas",
    Icon: CalendarIcon,
  },
  {
    id: "plausible",
    name: "Plausible",
    line: "Analítica sin cookies",
    Icon: ChartColumnIcon,
  },
  {
    id: "penpot",
    name: "Penpot",
    line: "Diseño y prototipos",
    Icon: PenLineIcon,
  },
  {
    id: "n8n",
    name: "n8n",
    line: "Automatizaciones entre servicios",
    Icon: WorkflowIcon,
  },
  {
    id: "webui",
    name: "Open WebUI",
    line: "Chat de IA privado",
    Icon: MessageSquareIcon,
  },
]

export const PROJECTS = [
  { name: "Dona", line: "Asistente de tu negocio" },
  { name: "Fluvia", line: "Pagos de tu negocio" },
  { name: "nova-context", line: "Memoria de tu contexto" },
] as const

export const MEDIA_TOOL = {
  id: "ytdlp",
  name: "yt-dlp",
  line: "Descarga medios cuando lo pides",
} as const
