import {expect, test} from "@playwright/test"
import {addressSearch, readAddress} from "../../assets/js/address.js"

const station = {lat: 51.5308, lng: -0.1238, name: "King's Cross & St Pancras International"}
const train = {feed: 12, trip: "a~b, c&d=e#f", date: "2026-03-02", seq: 4, at: 1793030000}
const line = {category: "metro", agency: "MTA New York City Transit", name: "A C E", color: "#2850AD"}

test("writes and reads a station, its train and its tab", () => {
  const search = addressSearch("?modes=metro,tram&visual_test=1", {station, train, tab: "lines"})
  expect(search).toContain("modes=metro,tram&visual_test=1&station=51.53080,-0.12380,King")
  // A "#" would end the query string.
  expect(search).not.toContain("#")
  expect(readAddress(search)).toEqual({station, line: null, train, tab: "lines"})
})

test("writes and reads a line, and clears what was there", () => {
  const search = addressSearch(addressSearch("?hide=3", {station, train}), {line})
  expect(search).toContain("?hide=3&line=metro~MTA+New+York+City+Transit~A+C+E~%232850AD")
  expect(readAddress(search)).toEqual({station: null, line, train: null, tab: null})
  expect(addressSearch(search, {})).toBe("?hide=3")
  expect(addressSearch("?station=1,2,x", {})).toBe("")
})

test("keeps a departure's missing stop order", () => {
  const read = readAddress(addressSearch("", {station, train: {...train, seq: null}}))
  expect(read.train).toEqual({...train, seq: null})
})

test("ignores what is malformed", () => {
  const nothing = {station: null, line: null, train: null, tab: null}
  const bad = [
    "",
    "station=51.5,-0.1",
    "station=91,0,North",
    "station=here,0,Name",
    "station=1e2,0,Name",
    `station=1,2,${"x".repeat(201)}`,
    "line=metro~Agency~Name",
    "line=plane~Agency~Name~%23ffffff",
    "line=metro~Agency~~%23ffffff",
    "line=metro~Agency~Name~red",
    "train=1~T~2026-03-02~1~2",
    "tab=lines",
  ]
  bad.forEach((search) => expect(readAddress(search), search).toEqual(nothing))

  const good = "station=1,2,Name"
  for (const extra of ["train=0~T~2026-03-02~1~2", "train=1~T~today~1~2", "train=1~T~2026-03-02~x~2", "train=1~T", "tab=nope"]) {
    expect(readAddress(`${good}&${extra}`), extra).toEqual({...nothing, station: {lat: 1, lng: 2, name: "Name"}})
  }
})

test("keeps the commas in a station's name", () => {
  expect(readAddress("station=1,2,Foo, Bar").station.name).toBe("Foo, Bar")
})
