import {expect, test} from "@playwright/test"
import {ServiceTimetable} from "../../assets/js/service_timetable.js"

// The rows of a run's stops, one string each, for calls given as {time} (ISO,
// by the timetable), {arrival} where it is earlier, and its live delay in
// seconds.
const rows = (calls, {turnUp = false, timezone = "Europe/London"} = {}) => {
  const run = new ServiceTimetable(null, {})
  run.clockOffset = Date.parse("2026-01-01T00:00:00Z") / 1000 - Date.now() / 1000
  run.result = {
    timezone,
    live: "live",
    turn_up: turnUp,
    calls: calls.map(({time, arrival, delay}, index) => {
      const scheduled = time && Date.parse(time) / 1000
      return {
        name: `Stop ${index + 1}`,
        arrival: arrival ? Date.parse(arrival) / 1000 : scheduled,
        departure: scheduled,
        scheduled,
        time: scheduled && scheduled + (delay ?? 0),
        delay,
        status: delay == null ? "scheduled" : Math.abs(delay) < 60 ? "on_time" : "late",
        pickup: true,
        drop_off: true,
      }
    }),
  }
  return run
    .callsHtml()
    .match(/<li.*?<\/li>/g)
    .map((row) => row.replace(/<[^>]+>/g, " ").replace(/\s+/g, " ").trim())
}

test("names the change when the clocks go back during a run", () => {
  const listed = rows([{time: "2026-11-01T05:50:00Z"}, {}, {time: "2026-11-01T06:10:00Z"}], {timezone: "America/New_York"})
  expect(listed).toEqual([
    expect.stringMatching(/^New York time \(.+\)$/),
    "01:50 Stop 1",
    "— Stop 2",
    expect.stringMatching(/^New York time from here \(.+\)$/),
    "01:10 Stop 3",
  ])
})

test("a turn-up train's stops say when it will be there, any other's the timetable's time", () => {
  const calls = [{time: "2026-01-01T12:00:00Z", delay: -20}, {time: "2026-01-01T12:05:00Z", delay: 120}, {time: "2026-01-01T12:09:00Z"}]
  expect(rows(calls, {turnUp: true})).toEqual(["11:59 Stop 1 On time", "12:07 Stop 2 2 min late", "12:09 Stop 3 Scheduled"])
  expect(rows(calls)).toEqual(["12:00 Stop 1 On time", "12:05 Stop 2 Exp. 12:07", "12:09 Stop 3"])
})

test("a turn-up train that runs late past a change of clocks has its times under the right one", () => {
  const calls = [{time: "2026-11-01T05:50:00Z"}, {time: "2026-11-01T05:58:00Z", delay: 300}]
  expect(rows(calls, {turnUp: true, timezone: "America/New_York"})).toEqual([
    expect.stringMatching(/^New York time \(.+\)$/),
    "01:50 Stop 1 Scheduled",
    expect.stringMatching(/^New York time from here \(.+\)$/),
    "01:03 Stop 2 5 min late",
  ])
})

test("a long stop says when the train arrives, by the timetable the list goes by", () => {
  const calls = [
    {time: "2026-01-01T12:00:00Z"},
    {arrival: "2026-01-01T12:10:00Z", time: "2026-01-01T12:15:00Z", delay: 120},
    {time: "2026-01-01T12:30:00Z"},
  ]
  expect(rows(calls)[1]).toContain("arr. 12:10")
  expect(rows(calls, {turnUp: true})[1]).not.toContain("arr.")
})

test("a stop without a time says nothing about one", () => {
  expect(rows([{time: "2026-01-01T12:00:00Z"}, {}, {time: "2026-01-01T12:09:00Z"}], {turnUp: true})[1]).toBe("— Stop 2")
})
