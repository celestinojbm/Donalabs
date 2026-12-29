import type { Metadata } from "next"
import localFont from "next/font/local"

import "@donalabs/ui/globals.css"
import { cn } from "@donalabs/ui/lib/utils"
import { TooltipProvider } from "@donalabs/ui/components/tooltip"
import { Toaster } from "@donalabs/ui/components/sonner"
import { SidebarProvider, SidebarInset } from "@donalabs/ui/components/sidebar"

import { ThemeProvider } from "@/components/theme-provider"
import { AppSidebar } from "@/components/app-sidebar"
import { SiteHeader } from "@/components/site-header"

const geist = localFont({
  // Geist (variable, latin subset), self-hosted via @fontsource-variable (OFL-1.1)
  src: "../node_modules/@fontsource-variable/geist/files/geist-latin-wght-normal.woff2",
  weight: "100 900",
  style: "normal",
  variable: "--font-sans",
  preload: true,
})

const fontMono = localFont({
  // Geist Mono (variable, latin subset), self-hosted via @fontsource-variable (OFL-1.1)
  src: "../node_modules/@fontsource-variable/geist-mono/files/geist-mono-latin-wght-normal.woff2",
  weight: "100 900",
  style: "normal",
  variable: "--font-mono",
  preload: true,
})

export const metadata: Metadata = {
  title: {
    default: "DonaLabs Design System",
    template: "%s · DonaLabs Design System",
  },
  description:
    "The shared design platform for DonaLabs — Tailwind v4, shadcn/ui, Radix UI, Motion, Magic UI, and Lucide, unified for every future project.",
}

export default function RootLayout({
  children,
}: Readonly<{
  children: React.ReactNode
}>) {
  return (
    <html
      lang="en"
      suppressHydrationWarning
      className={cn("antialiased", fontMono.variable, "font-sans", geist.variable)}
    >
      <body>
        <ThemeProvider>
          <TooltipProvider delayDuration={200}>
            <SidebarProvider>
              <AppSidebar />
              <SidebarInset>
                <SiteHeader />
                <div className="flex min-w-0 flex-1 flex-col gap-6 p-4 md:gap-8 md:p-10">
                  {children}
                </div>
              </SidebarInset>
            </SidebarProvider>
            <Toaster />
          </TooltipProvider>
        </ThemeProvider>
      </body>
    </html>
  )
}
