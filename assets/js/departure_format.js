// What a station's departure board and a service's run share: refresh
// timing, the state words, and the formats times are shown in.

export const REFRESH_MS = 30_000

// A departure's state: its role (DESIGN.md section 3.1) and its words. Every
// state the board shows is defined here. `word` sets a time against the
// timetable's, where `expected` is the live clock time; `wait` says how far
// out a turn-up train is running. `spoken` is the fuller form for screen
// readers and titles.
export const DEPARTURE_STATES = {
  on_time: {role: "success", word: () => "On time", wait: () => "On time"},
  late: {
    role: "warning",
    word: (d, {expected}) => `Exp. ${expected}`,
    wait: (d) => `${minutes(d.delay)} min late`,
    spoken: (d, {expected}) => `${plural(minutes(d.delay), "minute")} late, expected ${expected}`,
  },
  early: {
    role: null,
    word: (d, {expected}) => `Exp. ${expected}`,
    wait: (d) => `${minutes(-d.delay)} min early`,
    spoken: (d, {expected}) => `${plural(minutes(-d.delay), "minute")} early, expected ${expected}`,
  },
  cancelled: {role: "failure", word: () => "Cancelled", wait: () => "Cancelled"},
  // A live time with no timetable to set it against.
  live: {role: null, word: (d, {now}) => waitWord(d.time - now), wait: () => ""},
  // Only the timetable: said of a turn-up train where the rest of its board
  // is live.
  scheduled: {role: null, word: () => "", wait: (d, {live}) => (live ? "Scheduled" : "")},
}

export const minutes = (seconds) => Math.max(1, Math.round(seconds / 60))

// How long until a train leaves: whole minutes, rounded down.
export const waitWord = (seconds) => (seconds < 60 ? "Due" : `${Math.floor(seconds / 60)} min`)

const plural = (count, noun) => `${count} ${noun}${count === 1 ? "" : "s"}`

export const escapeHtml = (value) =>
  String(value ?? "").replace(/[&<>'"]/g, (char) => ({"&": "&amp;", "<": "&lt;", ">": "&gt;", "'": "&#39;", '"': "&quot;"})[char])

export const safeColor = (value) => (/^#[0-9a-f]{6}$/i.test(value || "") ? value : "#6e6e73")

// Times are the station's own (a London board in London time, wherever the
// visitor is), 24-hour (DESIGN.md section 11).
export const clockFormat = (timeZone) =>
  new Intl.DateTimeFormat(undefined, {timeZone, hour: "2-digit", minute: "2-digit", hourCycle: "h23"})
export const dayFormat = (timeZone) => new Intl.DateTimeFormat(undefined, {timeZone, weekday: "short", day: "numeric", month: "short"})
export const dayKey = (timeZone) => new Intl.DateTimeFormat("en-CA", {timeZone, year: "numeric", month: "2-digit", day: "2-digit"})
export const zoneName = (timeZone, at = new Date()) =>
  new Intl.DateTimeFormat(undefined, {timeZone, timeZoneName: "short"}).formatToParts(at).find((part) => part.type === "timeZoneName")?.value

// How far the zone's clock is from UTC, "GMT-04:00".
export const utcOffset = (timeZone, at) =>
  new Intl.DateTimeFormat("en", {timeZone, timeZoneName: "longOffset"}).formatToParts(at).find((part) => part.type === "timeZoneName")?.value

export const viewerZone = () => Intl.DateTimeFormat().resolvedOptions().timeZone

// The time (Unix) by the server's clock, `offset` seconds ahead of the
// browser's.
export const serverNow = (offset = 0) => Date.now() / 1000 + offset

// The age of the live times, "updated 20s ago" (DESIGN.md section 11). It
// turns to a warning once two refreshes have been missed.
export const liveAgeHtml = (updatedAt, now) =>
  `<span class="tm-departures-updated" aria-live="off" data-updated="${Number(updatedAt)}"` +
  `${stale(updatedAt, now) ? ` data-status="warning"` : ""}>${liveAge(updatedAt, now)}</span>`

// Counts the age on, in place.
export const tickLiveAge = (panel, now) => {
  const element = panel.querySelector("[data-updated]")
  if (!element) return
  const updatedAt = Number(element.getAttribute("data-updated"))
  element.textContent = liveAge(updatedAt, now)
  if (stale(updatedAt, now)) element.setAttribute("data-status", "warning")
  else element.removeAttribute("data-status")
}

const age = (updatedAt, now) => Math.max(0, Math.floor(now - updatedAt))
const stale = (updatedAt, now) => age(updatedAt, now) > (2 * REFRESH_MS) / 1000

const liveAge = (updatedAt, now) => {
  const seconds = age(updatedAt, now)
  const ago = seconds < 60 ? `${seconds}s` : `${Math.floor(seconds / 60)}m ${seconds % 60}s`
  return `Live times · updated ${ago} ago`
}
