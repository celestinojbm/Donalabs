"use client"

import { useEffect, useState } from "react"
import type { ComponentProps } from "react"

import StarBorder from "@/components/reactbits/StarBorder"

type Props = ComponentProps<typeof StarBorder>

function channels(color: string) {
  const parts = color.match(/[\d.]+/g)?.map(Number) ?? []
  return {
    red: parts[0] ?? 0,
    green: parts[1] ?? 0,
    blue: parts[2] ?? 0,
  }
}

function readToken(name: string) {
  const probe = document.createElement("span")
  probe.style.color = `var(${name})`
  document.documentElement.append(probe)
  const value = getComputedStyle(probe).color
  probe.remove()
  return value
}

/**
 * StarBorder in the existing primary colors. The surface and label are CSS
 * variables, so light and dark stay on the DonaLabs palette. The canvas trail
 * needs a resolved color, read from the same token.
 */
export function BrandStarBorder({ className, ...props }: Props) {
  const [trail, setTrail] = useState("rgb(250, 250, 250)")
  const [onLight, setOnLight] = useState(false)

  useEffect(() => {
    const read = () => {
      const surface = channels(readToken("--primary"))
      const luminance =
        (0.2126 * surface.red + 0.7152 * surface.green + 0.0722 * surface.blue) /
        255
      setOnLight(luminance > 0.6)
      const foreground = readToken("--primary-foreground")
      if (foreground) setTrail(foreground)
    }

    read()
    const observer = new MutationObserver(read)
    observer.observe(document.documentElement, {
      attributes: true,
      attributeFilter: ["class", "style"],
    })
    return () => observer.disconnect()
  }, [])

  return (
    <StarBorder
      {...props}
      className={className}
      color={trail}
      trailColor={trail}
      backgroundColor="var(--primary)"
      textColor="var(--primary-foreground)"
      borderColor="color-mix(in srgb, var(--primary-foreground) 22%, transparent)"
      thickness={1}
      radius={8}
      glow={0.28}
      sparkle={false}
      stars={1}
      duration={6}
      hover="brighten"
      clickPulse={false}
      theme={onLight ? "light" : "dark"}
    />
  )
}
