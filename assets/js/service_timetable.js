// One service's whole run, opened from a departure on a station's board
// (Transitmaps.Services): every stop it calls at that day, with its times,
// platforms, and live times where the agency publishes them. It takes the
// board's place in the details panel until "Back to departures". With live times
// it asks /api/service again every 30 seconds; a timetable alone doesn't
// change, so it is read once. Each stop shows its time, in its own station's
// zone, and its name; opening it shows its platform and the rest, and a way
// to its station on the map.

import {
  REFRESH_MS,
  DEPARTURE_STATES,
  escapeHtml,
  safeColor,
  clockFormat,
  dayFormat,
  dayKey,
  zoneName,
  utcOffset,
  serverNow,
  liveAgeHtml,
  tickLiveAge,
} from "./departure_format"

// A stop counts as passed this long after the train leaves it.
const PASSED_AFTER_S = 30

export class ServiceTimetable {
  // `service` is the departure's service, `here` the ids of the station it
  // was opened from, `onBack` returns to the board and `onStation` opens a
  // stop's station on the map. `clockOffset` is how far the server's clock is
  // ahead of the browser's, as the board found it.
  constructor(panel, service, {here = [], clockOffset = 0, onBack, onStation} = {}) {
    this.panel = panel
    this.service = service
    this.here = new Set(here)
    this.clockOffset = clockOffset
    this.onBack = onBack
    this.onStation = onStation
    this.result = null
    this.error = null
    this.request = 0
    this.placed = false
    // The stops opened to show their details, kept across refreshes.
    this.expanded = new Set()
    // The stop picked on the map before the stops were loaded.
    this.pendingStop = null
  }

  start() {
    this.panel.classList.add("tm-service-panel")
    this.panel.innerHTML = this.headWrap(this.backHtml()) + `<p class="tm-detail-empty" role="status">Loading stops…</p>`
    if (this.scroller()) this.scroller().scrollTop = 0
    this.bind()
    this.panel.querySelector("[data-service-back]")?.focus()
    this.load()
    this.ageTimer = setInterval(() => tickLiveAge(this.panel, serverNow(this.clockOffset)), 1000)
  }

  stop() {
    this.stopped = true
    this.panel.classList.remove("tm-service-panel")
    clearInterval(this.refreshTimer)
    clearInterval(this.ageTimer)
    this.controller?.abort()
  }

  // Opens the stop picked on the map, brings it into view and focuses it.
  selectStop({station, name}) {
    const calls = this.result?.calls
    this.pendingStop = calls ? null : {station, name}
    if (!calls) return

    let index = calls.findIndex((call) => station != null && call.station === station)
    if (index < 0) index = calls.findIndex((call) => call.name === name)
    const button = this.panel.querySelector(`[data-service-call="${index}"]`)
    if (!button) return

    this.setOpen(button, index, true)
    this.bringIntoView(button.closest(".tm-call"))
    button.focus({preventScroll: true})
  }

  // The part of the details panel that scrolls.
  scroller() {
    return this.panel.closest(".tm-detail-scroll")
  }

  // Puts a stop a third of the way down what shows under the way back and the
  // service's name. It is moved by hand: scrollIntoView would also shift the
  // map's own boxes.
  bringIntoView(row) {
    const scroller = this.scroller()
    if (!scroller || !row) return
    const head = this.panel.querySelector(".tm-service-head")?.offsetHeight || 0
    const offset = row.getBoundingClientRect().top - scroller.getBoundingClientRect().top
    scroller.scrollTop += offset - head - (scroller.clientHeight - head) / 3
  }

  // The way back and what the service is, which stay in view as stops scroll.
  headWrap(html) {
    return `<div class="tm-service-head">${html}</div>`
  }

  setOpen(button, index, open) {
    if (open) this.expanded.add(index)
    else this.expanded.delete(index)
    button.setAttribute("aria-expanded", String(open))
    button.querySelector(".tm-call-mark").textContent = open ? "▾" : "▸"
    this.panel.querySelector(`#tm-call-details-${index}`).hidden = !open
  }

  async load() {
    if (this.stopped) return
    this.controller?.abort()
    this.controller = new AbortController()
    const request = ++this.request

    try {
      const params = new URLSearchParams({
        feed: String(this.service.feed),
        trip: this.service.trip,
        date: this.service.date,
        ...(this.service.seq != null ? {seq: String(this.service.seq)} : {}),
        ...(this.service.at != null ? {at: String(this.service.at)} : {}),
      })
      const response = await fetch(`/api/service?${params}`, {signal: this.controller.signal, headers: {accept: "application/json"}})
      if (!response.ok) throw new Error(`HTTP ${response.status}`)
      const result = await response.json()
      if (this.stopped || request !== this.request) return
      this.result = result
      this.error = null
      // A timetable alone doesn't change; live times are asked for again.
      if (result.live === "live" && !this.refreshTimer) this.refreshTimer = setInterval(() => this.load(), REFRESH_MS)
    } catch (error) {
      if (error.name === "AbortError" || this.stopped || request !== this.request) return
      this.error = error.message
    }

    this.render()
  }

  backHtml() {
    return (
      `<div class="tm-service-back">` +
      `<button type="button" class="ui-button ui-button--quiet ui-button--small" data-service-back>Back to departures</button>` +
      `</div>`
    )
  }

  render() {
    if (this.stopped) return

    if (!this.result) {
      const sentence =
        this.error === "HTTP 404"
          ? `<p class="ui-empty tm-departures-empty">Service not found. Its timetable may have changed since the board loaded.</p>`
          : `<div class="ui-notice" data-status="failure" role="alert">` +
            `<span>Stops failed to load (${escapeHtml(this.error || "no answer")}).</span>` +
            `<button type="button" class="ui-button ui-button--quiet ui-button--small ui-notice-end" data-service-retry>Retry</button></div>`
      this.panel.innerHTML = this.headWrap(this.backHtml()) + sentence
      this.bind()
      return
    }

    // A failed refresh keeps the last stops and says so above them.
    const failure = this.error
      ? `<div class="ui-notice" data-status="failure" role="alert">` +
        `<span>Live times failed to load (${escapeHtml(this.error)}).</span>` +
        `<button type="button" class="ui-button ui-button--quiet ui-button--small ui-notice-end" data-service-retry>Retry</button></div>`
      : ""

    const scroll = this.scroller()?.scrollTop || 0
    const focused = document.activeElement
    const focusedStation = this.panel.contains(focused) ? focused.getAttribute("data-service-station") : null
    const focusedCall = this.panel.contains(focused) ? focused.getAttribute("data-service-call") : null
    const backFocused = this.panel.contains(focused) && focused.hasAttribute("data-service-back")

    this.panel.innerHTML = this.headWrap(this.backHtml() + failure + this.headHtml()) + this.callsHtml()
    this.bind()

    // The first time, the station it was opened from is brought into view;
    // a refresh keeps the reader's place and focus.
    if (!this.placed) {
      this.placed = true
      this.bringIntoView(this.panel.querySelector(".tm-call[aria-current]"))
    } else if (this.scroller()) {
      this.scroller().scrollTop = scroll
    }

    // Focus comes back without scrolling, or the Back button would pull the
    // list to its top.
    if (backFocused) this.panel.querySelector("[data-service-back]")?.focus({preventScroll: true})
    else if (focusedStation) this.panel.querySelector(`[data-service-station="${focusedStation}"]`)?.focus({preventScroll: true})
    else if (focusedCall) this.panel.querySelector(`[data-service-call="${focusedCall}"]`)?.focus({preventScroll: true})

    if (this.pendingStop) this.selectStop(this.pendingStop)
  }

  // When the list has the train at a stop. As on the board, that is when a
  // turn-up train will be there, and the timetable's time for any other.
  shownTime(call) {
    return this.result.turn_up ? call.time : call.scheduled
  }

  headHtml() {
    const {line = {}, destination, live, updated_at: updatedAt, timezone, cancelled, calls} = this.result
    const now = serverNow(this.clockOffset)
    // The run's day is the one its first stop is on there.
    const first = calls.find((call) => this.shownTime(call))
    const zone = first?.timezone || timezone
    const starts = first && new Date(this.shownTime(first) * 1000)
    const day =
      starts && dayKey(zone).format(starts) !== dayKey(zone).format(new Date(now * 1000))
        ? `<span class="ui-sep">·</span><span>${escapeHtml(dayFormat(zone).format(starts))}</span>`
        : ""
    const age = live === "live" && updatedAt ? `<span class="tm-departure-line">${liveAgeHtml(updatedAt, now)}</span>` : ""

    const notice = cancelled
      ? `<div class="ui-notice" data-status="${DEPARTURE_STATES.cancelled.role}" role="status">This service is cancelled.</div>`
      : live === "unavailable"
        ? `<div class="ui-notice" data-status="warning" role="status">Live times unavailable. Showing the timetable.</div>`
        : ""

    return (
      `<div class="tm-service-title">` +
      `<span class="tm-service-destination">${escapeHtml(destination ? `To ${destination}` : line.name || "Service")}</span>` +
      `<span class="tm-departure-line">` +
      `<span class="tm-swatch-line" style="--swatch: ${safeColor(line.color)}" aria-hidden="true"></span>` +
      `<span class="ui-truncate">${escapeHtml(line.name || "")}${line.agency && line.agency !== line.name ? ` · ${escapeHtml(line.agency)}` : ""}</span>` +
      day +
      `</span>${age}</div>` +
      notice
    )
  }

  // Where the clocks change along the run, each change is named above the
  // first stop it applies to, and the first zone above the first stop.
  zoneRows() {
    const {calls, timezone} = this.result
    const row = ({zone, at}, from) =>
      `<li class="tm-departures-day ui-label">` +
      escapeHtml(`${zone.split("/").pop().replace(/_/g, " ")} time${from} (${zoneName(zone, at)})`) +
      `</li>`

    // A stop without a time goes by the one before it.
    const times = calls.map((call) => this.shownTime(call))
    let time = times.find(Boolean) ?? serverNow(this.clockOffset)
    const clocks = calls.map((call, index) => {
      time = times[index] ?? time
      const [zone, at] = [call.timezone || timezone, new Date(time * 1000)]
      return {zone, at, offset: utcOffset(zone, at)}
    })

    const rows = clocks.map((clock, index) =>
      index > 0 && clock.offset !== clocks[index - 1].offset ? row(clock, " from here") : ""
    )
    if (rows.some(Boolean)) rows[0] = row(clocks[0], "")
    return rows
  }

  callsHtml() {
    const {calls, timezone, live, turn_up: turnUp} = this.result
    const now = serverNow(this.clockOffset)
    const last = calls.length - 1
    const zoneRows = this.zoneRows()

    const rows = calls.map((call, index) => {
      const clock = clockFormat(call.timezone || timezone)
      const state = DEPARTURE_STATES[call.status] || DEPARTURE_STATES.scheduled
      const format = (seconds) => (seconds ? clock.format(new Date(seconds * 1000)) : "—")
      const context = {now, live: live === "live", expected: format(call.time)}
      const time = this.shownTime(call)
      const shown = format(time)
      const here = call.station != null && this.here.has(call.station)
      // A stop with no time can still be behind the train (a TfL run says so).
      const passed = call.status !== "cancelled" && (call.passed === true || (call.time != null && call.time + PASSED_AFTER_S < now))
      // Once the train has been, its wait is over and a missing live time is
      // no news. Nor is it where there is no time at all.
      const silent = (passed || !time) && (call.status === "live" || call.status === "scheduled")
      const word = silent ? "" : turnUp && call.status !== "live" ? state.wait(call, context) : state.word(call, context)
      const spoken = state.spoken?.(call, context)

      // A long stop shows when it arrives as well as when it leaves, by the
      // timetable as the rest of the list.
      const arrives =
        !turnUp && index > 0 && index < last && call.arrival && call.departure && call.departure - call.arrival >= 60
          ? `arr. ${clock.format(new Date(call.arrival * 1000))}`
          : null
      const only =
        index > 0 && index < last && !call.pickup ? "Set down only" : index > 0 && index < last && !call.drop_off ? "Pick up only" : null

      // A stop's details stay folded away until it is opened: its platform,
      // a long stop's arrival, who may board, and the way to its station.
      const notes = [
        call.platform ? `<span title="Platform ${escapeHtml(call.platform)}">Plat. ${escapeHtml(call.platform)}</span>` : null,
        arrives ? `<span class="ui-mono">${escapeHtml(arrives)}</span>` : null,
        only ? `<span>${only}</span>` : null,
        here ? `<span>This station</span>` : null,
      ].filter(Boolean)
      const onMap = call.station != null && call.lng != null && call.lat != null
      const openable = notes.length > 0 || onMap
      const open = openable && this.expanded.has(index)

      const label = [
        `${shown} ${index === last ? "arrives at" : "leaves"} ${call.name}`,
        here ? "this station" : null,
        passed ? "passed" : null,
        spoken || word || null,
      ]
        .filter(Boolean)
        .join(", ")

      // A stop left behind says so with a tick as well as its grey, unless
      // its live time already has a word.
      const status = word
        ? `<span class="tm-departure-status" ${state.role ? `data-status="${state.role}"` : ""}` +
          `${spoken ? ` title="${escapeHtml(spoken)}"` : ""}>${escapeHtml(word)}</span>`
        : passed
          ? `<span class="tm-departure-status" title="Passed"><span aria-hidden="true">✓</span></span>`
          : `<span></span>`

      const cells =
        `<span class="tm-departure-time ui-mono">${escapeHtml(shown)}</span>` +
        `<span class="tm-call-name ui-truncate">${escapeHtml(call.name || "—")}</span>` +
        status

      const attrs =
        `${here ? ` aria-current="location"` : ""}${passed ? " data-passed" : ""}${call.status === "cancelled" ? " data-cancelled" : ""}`

      if (!openable) return `${zoneRows[index]}<li class="tm-call"${attrs} aria-label="${escapeHtml(label)}">${cells}<span></span></li>`

      const details =
        `<div class="tm-call-details" id="tm-call-details-${index}"${open ? "" : " hidden"}>` +
        (notes.length ? `<span class="tm-departure-line">${notes.join(`<span class="ui-sep">·</span>`)}</span>` : "") +
        (onMap
          ? `<button type="button" class="ui-button ui-button--quiet ui-button--small" data-service-station="${index}">Show on map</button>`
          : "") +
        `</div>`

      return (
        zoneRows[index] +
        `<li class="tm-call"${attrs}>` +
        `<button type="button" class="tm-call-toggle" data-service-call="${index}" aria-expanded="${open}"` +
        ` aria-controls="tm-call-details-${index}" aria-label="${escapeHtml(label)}">` +
        `${cells}<span class="tm-call-mark" aria-hidden="true">${open ? "▾" : "▸"}</span></button>` +
        details +
        `</li>`
      )
    })

    return `<ol class="tm-departures tm-service" aria-label="Stops">${rows.join("")}</ol>`
  }

  bind() {
    this.panel.querySelector("[data-service-back]")?.addEventListener("click", (event) => {
      event.stopPropagation()
      this.onBack?.()
    })

    this.panel.querySelector("[data-service-retry]")?.addEventListener("click", (event) => {
      event.stopPropagation()
      this.load()
    })

    // Opening a stop unfolds its details in place, without drawing the list
    // again.
    this.panel.querySelectorAll("[data-service-call]").forEach((button) =>
      button.addEventListener("click", (event) => {
        event.stopPropagation()
        const index = Number(button.getAttribute("data-service-call"))
        this.setOpen(button, index, !this.expanded.has(index))
      })
    )

    this.panel.querySelectorAll("[data-service-station]").forEach((button) =>
      button.addEventListener("click", (event) => {
        event.stopPropagation()
        const call = this.result?.calls[Number(button.getAttribute("data-service-station"))]
        if (call) this.onStation?.({lng: call.lng, lat: call.lat, name: call.name})
      })
    )
  }
}
