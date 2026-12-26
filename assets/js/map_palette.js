// The map paints itself from the page's colour tokens (tokens.css, and the
// basemap block in ui-local.css) rather than from colours of its own, so it
// follows light and dark mode with the rest of the page. Every token is a
// `light-dark()` pair; reading it back through an element's computed colour
// resolves it for the current mode, as an rgb() string MapLibre accepts.

const TOKENS = {
  background: "--background",
  foreground: "--foreground",
  muted: "--muted-foreground",
  land: "--map-land",
  water: "--map-water",
  park: "--map-park",
  building: "--map-building",
  road: "--map-road",
  roadCasing: "--map-road-casing",
  motorway: "--map-motorway",
  motorwayCasing: "--map-motorway-casing",
  boundary: "--map-boundary",
  label: "--map-label",
  waterLabel: "--map-water-label",
  areaLabel: "--map-area-label",
  buildingOutline: "--map-building-outline",
  pin: "--map-pin",
}

const channels = (color) => (color.match(/[\d.]+/g) || [0, 0, 0]).slice(0, 3).map(Number)

export const withAlpha = (color, alpha) => `rgba(${channels(color).join(", ")}, ${alpha})`

export const readPalette = () => {
  const probe = document.createElement("span")
  probe.hidden = true
  document.body.appendChild(probe)

  const palette = {}
  for (const [key, token] of Object.entries(TOKENS)) {
    probe.style.color = `var(${token})`
    palette[key] = getComputedStyle(probe).color
  }
  probe.remove()

  const [r, g, b] = channels(palette.background)
  palette.dark = 0.2126 * r + 0.7152 * g + 0.0722 * b < 128
  return palette
}

// Calls `onChange` whenever the mode changes: the OS setting, or a
// `data-theme` choice on <html>. Returns a function that stops listening.
export const watchColorScheme = (onChange) => {
  const query = window.matchMedia("(prefers-color-scheme: dark)")
  const observer = new MutationObserver(onChange)
  query.addEventListener("change", onChange)
  observer.observe(document.documentElement, {attributes: true, attributeFilter: ["data-theme"]})

  return () => {
    query.removeEventListener("change", onChange)
    observer.disconnect()
  }
}

// A line's colour comes from its agency's data, and a dark one (London's
// black Northern line, a navy metro) would vanish on the dark basemap. This
// is true for those lines: their perceived brightness, on a 0–255 scale, is
// low.
export const DARK_LINE = [
  "<",
  [
    "let",
    "rgba",
    ["to-rgba", ["to-color", ["get", "color"], "#6e6e73"]],
    [
      "+",
      ["*", 0.2126, ["at", 0, ["var", "rgba"]]],
      ["*", 0.7152, ["at", 1, ["var", "rgba"]]],
      ["*", 0.0722, ["at", 2, ["var", "rgba"]]],
    ],
  ],
  80,
]

// WCAG relative luminance of an sRGB colour given as [r, g, b] in 0–255.
const luminance = ([r, g, b]) => {
  const linear = (value) => {
    const c = value / 255
    return c <= 0.04045 ? c / 12.92 : ((c + 0.055) / 1.055) ** 2.4
  }
  return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
}

// The same relative luminance, as a MapLibre expression over a line's colour.
const lineLuminance = () => {
  const channel = (index) => [
    "let",
    "c",
    ["/", ["at", index, ["var", "rgba"]], 255],
    [
      "case",
      ["<=", ["var", "c"], 0.04045],
      ["/", ["var", "c"], 12.92],
      ["^", ["/", ["+", ["var", "c"], 0.055], 1.055], 2.4],
    ],
  ]

  return [
    "let",
    "rgba",
    ["to-rgba", ["to-color", ["get", "color"], "#6e6e73"]],
    [
      "+",
      ["*", 0.2126, channel(0)],
      ["*", 0.7152, channel(1)],
      ["*", 0.0722, channel(2)],
    ],
  ]
}

// A line's name is written in the line's own colour only where that colour
// reads against the background at WCAG's 4.5:1; otherwise in the foreground.
// The limit comes from the background's luminance: a dark line on a light map
// must be at or below it, a light one on a dark map at or above.
export const lineNameColor = (palette) => {
  const background = luminance(channels(palette.background))
  const readable = palette.dark
    ? [">=", lineLuminance(), 4.5 * (background + 0.05) - 0.05]
    : ["<=", lineLuminance(), (background + 0.05) / 4.5 - 0.05]

  // A colour that isn't one counts as readable above, and is the foreground here.
  return ["case", readable, ["to-color", ["get", "color"], palette.foreground], palette.foreground]
}

// A line's own colour mixed `amount` of the way to `background` (an rgb()
// string), opaque, for lines that step back while another has focus.
export const fadedLineColor = (background, amount) => {
  const target = channels(background)
  const rgba = ["to-rgba", ["to-color", ["get", "color"], "#6e6e73"]]
  return [
    "let",
    "rgba",
    rgba,
    ["rgb", ...target.map((value, i) => ["+", ["*", ["at", i, ["var", "rgba"]], 1 - amount], value * amount])],
  ]
}
