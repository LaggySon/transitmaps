// Where a line ends and which stations it calls at, under its header in the
// details panel. /api/line works it out (Transitmaps.LineStops) from the feed
// the clicked line was drawn from. A line that runs more than one way has a
// route to choose, the one passing closest to the click shown first.

import {escapeHtml} from "./departure_format"
import {kmScale} from "./station_merge"

// The distance from `point` to the straight lines between a route's stops.
const distanceTo = (stops, {lng, lat}) => {
  const [kx, ky] = kmScale(lat)
  const at = stops.map((stop) => [(stop.lng - lng) * kx, (stop.lat - lat) * ky])

  return at.slice(1).reduce((best, b, i) => {
    const a = at[i]
    const [dx, dy] = [b[0] - a[0], b[1] - a[1]]
    const length = dx * dx + dy * dy
    const t = length === 0 ? 0 : Math.max(0, Math.min(1, -(a[0] * dx + a[1] * dy) / length))
    return Math.min(best, Math.hypot(a[0] + t * dx, a[1] + t * dy))
  }, Infinity)
}

const routeName = ({from, to, via}) => `${from} – ${to}${via ? ` via ${via}` : ""}`

export class LinePanel {
  // `near` is where the line was clicked, `onStation` opens a stop's station.
  constructor(el, {feed, line, near, onStation}) {
    this.el = el
    this.feed = feed
    this.line = line
    this.near = near
    this.onStation = onStation
    this.result = null
    this.route = 0
  }

  start() {
    this.load()
  }

  stop() {
    this.controller?.abort()
  }

  async load() {
    this.controller?.abort()
    const controller = new AbortController()
    this.controller = controller
    this.el.innerHTML = `<p class="tm-detail-empty" role="status">Loading stops…</p>`

    try {
      const {category, agency, name, color} = this.line
      const query = Object.entries({feed: this.feed, category, agency: agency ?? "", name: name ?? "", color: color ?? ""})
        .map(([key, value]) => `${key}=${encodeURIComponent(value)}`)
        .join("&")
      const response = await fetch(`/api/line?${query}`, {signal: controller.signal, headers: {accept: "application/json"}})
      if (!response.ok) throw new Error(`HTTP ${response.status}`)
      const result = await response.json()
      if (controller.signal.aborted) return
      this.result = result
      this.route = this.closestRoute(result.routes)
      this.render()
    } catch (error) {
      if (controller.signal.aborted) return
      const cause = error.message.startsWith("HTTP") ? error.message : "no answer"
      this.el.innerHTML =
        `<div class="ui-notice" data-status="failure" role="alert">` +
        `<span>Stops failed to load (${escapeHtml(cause)}).</span>` +
        `<button type="button" class="ui-button ui-button--quiet ui-button--small ui-notice-end" data-line-retry>Retry</button></div>`
      this.el.querySelector("[data-line-retry]").addEventListener("click", (event) => {
        event.stopPropagation()
        this.load()
      })
    }
  }

  closestRoute(routes) {
    const distances = routes.map((route) => distanceTo(route.stops, this.near))
    return Math.max(0, distances.indexOf(Math.min(...distances)))
  }

  render() {
    const {routes, stations} = this.result
    const route = routes[this.route]
    const stops = route ? route.stops : stations

    if (stops.length === 0) {
      this.el.innerHTML = ""
      return
    }

    const chooser =
      routes.length > 1
        ? `<label class="ui-field"><span class="ui-label">Route</span>` +
          `<select class="ui-select ui-input--compact" data-line-route>` +
          routes
            .map(
              (other, index) =>
                `<option value="${index}"${index === this.route ? " selected" : ""}>${escapeHtml(routeName(other))}</option>`
            )
            .join("") +
          `</select></label>`
        : ""

    const heading = route
      ? `<h3 class="tm-line-ends"><span>${escapeHtml(`${route.from} – ${route.to}`)}</span>` +
        `<span class="tm-line-count">${stops.length} ${stops.length === 1 ? "stop" : "stops"}</span></h3>`
      : `<h3 class="tm-line-ends"><span>Stations</span></h3>`

    this.el.innerHTML =
      chooser +
      heading +
      `<ol class="tm-stop-list">${stops
        .map(
          (stop, index) =>
            `<li><button type="button" class="tm-stop-row" data-line-stop="${index}">` +
            `<span class="ui-truncate" title="${escapeHtml(stop.name)}">${escapeHtml(stop.name)}</span></button></li>`
        )
        .join("")}</ol>`

    this.el.querySelector("[data-line-route]")?.addEventListener("change", (event) => {
      this.route = Number(event.target.value)
      this.render()
      this.el.querySelector("[data-line-route]").focus()
    })

    this.el.querySelectorAll("[data-line-stop]").forEach((button) =>
      button.addEventListener("click", (event) => {
        event.stopPropagation()
        const {lng, lat, name} = stops[Number(button.getAttribute("data-line-stop"))]
        this.onStation({lng, lat, name})
      })
    )
  }
}
