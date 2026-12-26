// A station's departure board, inside the details panel: the timetable, with live
// times where the agency publishes them (Transitmaps.Departures). It asks
// /api/departures when the station opens and every 30 seconds while it stays
// open, keeping the last list on screen while a new one loads. In between, the
// waits and the age of the live times count on by the server's clock. A
// departure opens to its service's whole run (ServiceTimetable), which takes
// the board's place until it goes back.

import {
  REFRESH_MS,
  DEPARTURE_STATES,
  waitWord,
  escapeHtml,
  safeColor,
  clockFormat,
  dayFormat,
  dayKey,
  zoneName,
  viewerZone,
  serverNow,
  liveAgeHtml,
  tickLiveAge,
} from "./departure_format"
import {ServiceTimetable} from "./service_timetable"

const PAGE = 10
const MAX_DEPARTURES = 60
const REDRAW_MS = 10_000
// A turn-up train stays on the board this long after it leaves.
const GONE_AFTER_S = 30

export class DepartureBoard {
  // `onStation` opens a station on the map, from a stop on a service's run;
  // `onService` hears when a departure's run opens, and closes (null).
  constructor(panel, ids, {onStation, onService} = {}) {
    this.panel = panel
    this.ids = ids
    this.onStation = onStation
    this.onService = onService
    this.limit = PAGE
    this.result = null
    this.error = null
    this.loading = false
    this.loadingMore = false
    this.request = 0
    // How far the server's clock is ahead of the browser's, in seconds.
    this.clockOffset = 0
    // The list as it was last drawn, to leave it alone while nothing moves.
    this.drawnList = null
  }

  start() {
    this.renderLoading()
    this.load()
    this.startTimers()
  }

  startTimers() {
    this.refreshTimer = setInterval(() => this.load(), REFRESH_MS)
    this.ageTimer = setInterval(() => !this.serviceView && tickLiveAge(this.panel, this.now()), 1000)
    this.redrawTimer = setInterval(() => this.redraw(), REDRAW_MS)
  }

  now() {
    return serverNow(this.clockOffset)
  }

  pause() {
    clearInterval(this.refreshTimer)
    clearInterval(this.ageTimer)
    clearInterval(this.redrawTimer)
    this.controller?.abort()
    this.request++
    this.loading = false
  }

  stop() {
    this.stopped = true
    this.pause()
    this.serviceView?.stop()
  }

  // The board steps aside for one departure's whole run, and comes back
  // with the focus on that departure.
  openService(departure) {
    this.pause()
    // Where the board was read to, to come back to.
    this.boardScroll = this.scroller()?.scrollTop || 0
    this.serviceView = new ServiceTimetable(this.panel, departure.service, {
      here: this.ids,
      clockOffset: this.clockOffset,
      onStation: this.onStation,
      onBack: () => this.closeService(departure.service),
    })
    this.serviceView.start()
    this.onService?.(departure)
  }

  // Picks a stop out in the run that is open, from its mark on the map.
  selectStop(stop) {
    this.serviceView?.selectStop(stop)
  }

  closeService(service) {
    this.serviceView?.stop()
    this.serviceView = null
    this.onService?.(null)
    this.render()
    if (this.scroller()) this.scroller().scrollTop = this.boardScroll
    ;(this.serviceButton(service) || this.panel.querySelector("[data-service]"))?.focus()
    this.load()
    this.startTimers()
  }

  // The part of the details panel that scrolls.
  scroller() {
    return this.panel.closest(".tm-detail-scroll")
  }

  async load() {
    if (this.stopped || this.serviceView) return
    this.controller?.abort()
    this.controller = new AbortController()
    const request = ++this.request
    this.loading = true

    try {
      const params = new URLSearchParams({stops: this.ids.join(","), limit: String(this.limit)})
      const response = await fetch(`/api/departures?${params}`, {signal: this.controller.signal, headers: {accept: "application/json"}})
      if (!response.ok) throw new Error(`HTTP ${response.status}`)
      const result = await response.json()
      if (this.stopped || this.serviceView || request !== this.request) return
      this.result = result
      this.error = null
      this.clockOffset = result.now ? result.now - Date.now() / 1000 : 0
      this.loadingMore = false
    } catch (error) {
      if (error.name === "AbortError" || this.stopped || request !== this.request) return
      this.error = error.message.startsWith("HTTP") ? error.message : "no answer"
      this.loadingMore = false
    } finally {
      if (request === this.request) this.loading = false
    }

    this.render()
  }

  renderLoading() {
    this.panel.innerHTML = `<p class="tm-detail-empty" role="status">Loading departures…</p>`
  }

  render() {
    if (this.stopped || this.serviceView) return
    // A failed refresh keeps the last list and says so above it.
    const failure = this.error
      ? `<div class="ui-notice" data-status="failure" role="alert">` +
        `<span>Departures failed to load (${escapeHtml(this.error)}).</span>` +
        `<button type="button" class="ui-button ui-button--quiet ui-button--small ui-notice-end" data-departures-retry>Retry</button></div>`
      : ""

    if (!this.result) {
      if (!this.error) return this.renderLoading()
      this.panel.innerHTML = failure
      this.bind()
      return
    }

    const {timezone, live, more} = this.result
    const now = this.now()
    // A refresh keeps the reader's place: the scroll, and the focused button.
    const scroll = this.scroller()?.scrollTop || 0
    const focused = ["data-departures-more", "data-departures-retry"].find((name) =>
      document.activeElement?.hasAttribute?.(name)
    )
    const active = this.panel.contains(document.activeElement) ? document.activeElement : null
    const focusedService = active?.hasAttribute("data-service")
      ? {trip: active.getAttribute("data-trip"), at: active.getAttribute("data-at")}
      : null
    this.drawnList = this.listHtml(now)

    this.panel.innerHTML =
      failure +
      this.headHtml(timezone, live, now) +
      this.drawnList +
      (more && this.limit < MAX_DEPARTURES
        ? `<button type="button" class="ui-button ui-button--quiet ui-button--small tm-departures-more" data-departures-more` +
          (this.loadingMore ? ` disabled>Loading…</button>` : `>Later departures</button>`)
        : "")
    this.bind()
    if (this.scroller()) this.scroller().scrollTop = scroll
    if (focused) this.panel.querySelector(`[${focused}]`)?.focus()
    else if (focusedService) this.serviceButton(focusedService)?.focus()
  }

  // Counts the waits on from the last answer, drawing again only when a row
  // has changed.
  redraw() {
    if (this.stopped || this.serviceView || !this.result) return
    if (this.listHtml(this.now()) !== this.drawnList) this.render()
  }

  serviceButton({trip, at}) {
    return [...this.panel.querySelectorAll("[data-service]")].find(
      (button) => button.getAttribute("data-trip") === trip && button.getAttribute("data-at") === String(at)
    )
  }

  headHtml(timezone, live, now) {
    const zone =
      timezone && timezone !== viewerZone()
        ? `<span class="tm-departures-zone ui-mono" title="Times are the station's local time (${escapeHtml(timezone)})">` +
          `${escapeHtml(zoneName(timezone) || timezone)}</span>`
        : ""

    const age =
      live === "live" && this.result.updated_at
        ? liveAgeHtml(this.result.updated_at, now)
        : `<span class="tm-departures-updated">Timetable times</span>`

    // One agency's live times can be missing while another's are there.
    const missing = new Intl.ListFormat("en").format(this.result.missing || [])
    const notice = missing
      ? `<div class="ui-notice" data-status="warning" role="status">No live times from ${escapeHtml(missing)} right now.</div>`
      : ""

    return `<div class="tm-departures-head">${age}${zone}</div>` + notice
  }

  listHtml(now) {
    const {departures, timezone, live, timetable} = this.result
    const clock = clockFormat(timezone)
    const day = dayFormat(timezone)
    const key = dayKey(timezone)
    let shownDay = key.format(new Date(now * 1000))

    // The index stays the departure's own, for its button to find it by.
    const rows = departures.flatMap((departure, index) => {
      if (departure.turn_up && departure.time < now - GONE_AFTER_S) return []
      const at = new Date((departure.turn_up ? departure.time : departure.scheduled) * 1000)
      const thisDay = key.format(at)
      const separator =
        thisDay !== shownDay ? `<li class="tm-departures-day ui-label" aria-hidden="true">${escapeHtml(day.format(at))}</li>` : ""
      shownDay = thisDay
      return [separator + this.rowHtml(departure, {clock, now, live: live === "live"}, index)]
    })

    return rows.length ? `<ol class="tm-departures" aria-label="Departures">${rows.join("")}</ol>` : this.emptyHtml(live, timetable)
  }

  // A turn-up train leads with the wait and has the clock at its right; any
  // other leads with its timetable time and says how it is running.
  rowHtml(departure, {clock, now, live}, index) {
    const state = DEPARTURE_STATES[departure.status] || DEPARTURE_STATES.scheduled
    const format = (seconds) => clock.format(new Date(seconds * 1000))
    const expected = format(departure.time)
    const context = {now, live, expected}
    const line = departure.line || {}
    const destination = departure.destination || line.name || "—"
    const role = state.role ? ` data-status="${state.role}"` : ""

    let lead, word, spoken, aside
    if (departure.turn_up) {
      const wait = departure.time - now
      lead = wait < 3600 ? waitWord(wait) : expected
      word = state.wait(departure, context)
      spoken = state.spoken?.(departure, context) || word
      aside =
        `<span class="tm-departure-expected">` +
        (lead === expected ? "" : `<span class="ui-mono">${escapeHtml(expected)}</span>`) +
        (word ? `<span class="tm-departure-status"${role}>${escapeHtml(word)}</span>` : "") +
        `</span>`
    } else {
      lead = format(departure.scheduled)
      word = state.word(departure, context)
      spoken = state.spoken?.(departure, context) || word
      aside = word
        ? `<span class="tm-departure-status"${role}${state.spoken ? ` title="${escapeHtml(spoken)}"` : ""}>${escapeHtml(word)}</span>`
        : ""
    }

    const sub = [
      `<span class="tm-swatch-line" style="--swatch: ${safeColor(line.color)}" aria-hidden="true"></span>`,
      `<span class="ui-truncate" title="${escapeHtml(line.agency && line.agency !== line.name ? `${line.name} · ${line.agency}` : line.name)}">${escapeHtml(line.name || "")}</span>`,
      departure.platform ? `<span class="ui-sep">·</span><span class="tm-departure-platform" title="Platform ${escapeHtml(departure.platform)}">Plat. ${escapeHtml(departure.platform)}</span>` : "",
    ].join("")

    const label = [
      `${lead} to ${destination}`,
      line.name,
      departure.platform ? `platform ${departure.platform}` : null,
      departure.turn_up && lead !== expected ? `at ${expected}` : null,
      spoken || null,
    ]
      .filter(Boolean)
      .join(", ")

    const cells =
      `<span class="tm-departure-time ui-mono">${escapeHtml(lead)}</span>` +
      `<span class="tm-departure-main">` +
      `<span class="tm-departure-destination ui-truncate" title="${escapeHtml(destination)}">${escapeHtml(destination)}</span>` +
      `<span class="tm-departure-line">${sub}</span>` +
      `</span>${aside}`
    const cancelled = departure.status === "cancelled" ? " data-cancelled" : ""

    // A departure with its service's run kept opens it; TfL's live arrivals
    // have none.
    if (!departure.service) return `<li class="tm-departure"${cancelled} aria-label="${escapeHtml(label)}">${cells}</li>`

    return (
      `<li class="tm-departure tm-departure--service"${cancelled}>` +
      `<button type="button" class="tm-departure-open" data-service="${index}"` +
      ` data-trip="${escapeHtml(departure.service.trip)}" data-at="${escapeHtml(departure.service.at)}"` +
      ` aria-label="${escapeHtml(`${label}. Show all stops`)}">${cells}</button></li>`
    )
  }

  emptyHtml(live, timetable) {
    const sentence =
      timetable === "expired"
        ? "This timetable has run out. It comes back with the agency's next update."
        : timetable === "none" && live === "live"
          ? "No trains due right now."
          : timetable === "none"
            ? "No departures to show here."
            : "No departures in the coming week."
    return `<p class="ui-empty tm-departures-empty">${escapeHtml(sentence)}</p>`
  }

  bind() {
    this.panel.querySelector("[data-departures-retry]")?.addEventListener("click", (event) => {
      event.stopPropagation()
      this.load()
    })

    this.panel.querySelectorAll("[data-service]").forEach((button) =>
      button.addEventListener("click", (event) => {
        event.stopPropagation()
        const departure = this.result?.departures[Number(button.getAttribute("data-service"))]
        if (departure?.service) this.openService(departure)
      })
    )

    this.panel.querySelector("[data-departures-more]")?.addEventListener("click", (event) => {
      event.stopPropagation()
      const button = event.currentTarget
      button.disabled = true
      button.textContent = "Loading…"
      this.loadingMore = true
      this.limit = Math.min(this.limit + PAGE, MAX_DEPARTURES)
      this.load()
    })
  }
}
