import {expect, test} from "@playwright/test"
import {mergeColocatedStops, pickStation} from "../../assets/js/station_merge.js"

// One agency's station, as /api/stops.geojson serves it. `words` and `core`
// default to the name's own words, as `Transitmaps.StationNames` finds them.
const stop = (feed, name, [lng, lat], {words, core, lines = [], station = true, ids, names} = {}) => ({
  feed,
  feature: {
    type: "Feature",
    geometry: {type: "Point", coordinates: [lng, lat]},
    properties: {
      name,
      station,
      categories: [station ? "rail" : "bus"],
      lines: lines.map((line) => ({name: line, agency: line, key: line})),
      ...(ids && {ids}),
      ...(station && {names: names || [name], words, core: core || words}),
    },
  },
})

const namesOf = (markers) => markers.map((marker) => marker.properties.name).sort()

test("joins King's Cross as three agencies name it", () => {
  const merged = mergeColocatedStops([
    stop("tfl", "King's Cross & St Pancras International", [-0.1238, 51.5308], {
      words: "cross kings pancras st",
      lines: ["Victoria"],
    }),
    stop("gb-rail", "London Kings Cross", [-0.1231, 51.5320], {words: "cross kings london", core: "cross kings"}),
    stop("gb-rail", "London St Pancras International", [-0.1262, 51.5317], {
      words: "london pancras st",
      core: "pancras st",
    }),
    stop("eurostar", "St-Pancras-International", [-0.1261, 51.5316], {words: "pancras st"}),
  ])

  expect(merged).toHaveLength(1)
  expect(merged[0].properties.words).toBe("cross kings pancras st")
})

test("keeps Waterloo East apart from Waterloo", () => {
  const merged = mergeColocatedStops([
    // Nearer than it is, so that only its own agency's other name keeps it out.
    stop("gb-rail", "London Waterloo East", [-0.1108, 51.5036], {words: "east london waterloo", core: "east waterloo"}),
    stop("gb-rail", "London Waterloo", [-0.1132, 51.5032], {words: "london waterloo", core: "waterloo"}),
    stop("tfl", "Waterloo", [-0.1134, 51.5035], {words: "waterloo"}),
  ])

  expect(namesOf(merged)).toEqual(["London Waterloo East", "Waterloo"])
})

test("keeps Times Sq apart from Bryant Park", () => {
  const merged = mergeColocatedStops([
    stop("mta", "Times Sq-42 St", [-73.98705, 40.75529], {words: "42 sq st times"}),
    stop("other", "42 St-Bryant Pk", [-73.98457, 40.75422], {words: "42 bryant pk st"}),
  ])

  expect(merged).toHaveLength(2)
})

test("calls Penn Station what most agencies call it", () => {
  const merged = mergeColocatedStops([
    stop("amtrak", "Ny Moynihan Train Hall At Penn Station", [-73.9950, 40.7505], {
      words: "at hall moynihan ny penn train",
    }),
    stop("njt", "New York Penn Station", [-73.9937, 40.7506], {words: "new penn york", core: "penn"}),
    stop("lirr", "Penn Station", [-73.9930, 40.7507], {words: "penn"}),
    stop("mta", "34 St-Penn Station", [-73.9911, 40.7506], {words: "34 penn st"}),
  ])

  // The subway's own station says more than the others, and stays its own.
  expect(namesOf(merged)).toEqual(["34 St-Penn Station", "Penn Station"])
  expect(merged.find((marker) => marker.properties.name === "Penn Station").properties.names).toHaveLength(3)
})

test("reaches as far north and south as east and west, wherever it is", () => {
  const joins = (lat, north) =>
    mergeColocatedStops([
      stop("a", "Fulton St", [-74.0077, lat], {words: "fulton st"}),
      stop("b", "Fulton St", [-74.0077, lat + north], {words: "fulton st"}),
    ]).length === 1

  for (let step = 0; step <= 20; step++) {
    const lat = 40.7 + step * 0.0007
    expect(joins(lat, 0.0022), `243 m north of ${lat}`).toBe(true)
    expect(joins(lat, 0.0023), `254 m north of ${lat}`).toBe(false)
  }
})

test("never lets a bus stop join two stations", () => {
  const merged = mergeColocatedStops([
    stop("a", "West", [-0.1000, 51.5], {words: "west"}),
    stop("b", "Between", [-0.0995, 51.5], {station: false}),
    stop("c", "East", [-0.0989, 51.5], {words: "east"}),
  ])

  expect(namesOf(merged)).toEqual(["East", "West"])
  expect(merged.find((marker) => marker.properties.name === "West").properties.categories).toEqual(["rail", "bus"])
})

test("combines a marker's departures and lines without repeats", () => {
  const [marker] = mergeColocatedStops([
    stop("a", "Waterloo", [-0.1132, 51.5032], {words: "waterloo", lines: ["Jubilee", "Northern"], ids: [1, 2]}),
    stop("b", "Waterloo", [-0.1133, 51.5033], {words: "waterloo", lines: ["Northern"], ids: [2, 3]}),
  ])

  expect(marker.properties.lines.map((line) => line.name)).toEqual(["Jubilee", "Northern"])
  expect(marker.properties.ids).toEqual([1, 2, 3])
  expect(marker.properties.interchange).toBe(2)
})

// National Rail has the Elizabeth line and the Weaver as operators of one
// line each, the latter in a colour of its own.
const railLine = (name, agency, color, more = {}) => ({name, agency, category: "rail", color, key: `${name}|${agency}`, ...more})
const liverpoolStreet = (feed, lines) => {
  const made = stop(feed, "Liverpool Street", [-0.0823, 51.5178], {words: "liverpool st"})
  made.feature.properties.lines = lines
  return made
}

test("lists a line that another agency has as an operator once", () => {
  const tfl = liverpoolStreet("tfl", [
    railLine("Elizabeth line", "Transport for London", "#6950A1"),
    railLine("Weaver", "Transport for London", "#9B0058"),
    railLine("1", "Transport for London", "#112233"),
  ])
  const rail = liverpoolStreet("gb-rail", [
    railLine("Weaver", "Weaver", "#AD4F7C"),
    railLine("Elizabeth line", "Elizabeth line", "#6950A1"),
    railLine("1", "Greater Anglia", "#112233"),
  ])

  for (const entries of [[tfl, rail], [rail, tfl]]) {
    const [marker] = mergeColocatedStops(entries)
    const lines = marker.properties.lines.map(({name, agency}) => `${name}, ${agency}`).sort()
    expect(lines).toEqual([
      "1, Greater Anglia",
      "1, Transport for London",
      "Elizabeth line, Transport for London",
      "Weaver, Transport for London",
    ])
    expect(marker.properties.interchange).toBe(4)
  }
})

test("lists such a line as the operator has it where only that is drawn", () => {
  const [marker] = mergeColocatedStops([
    liverpoolStreet("tfl", [railLine("Weaver", "Transport for London", "#9B0058", {drawn: false})]),
    liverpoolStreet("gb-rail", [railLine("Weaver", "Weaver", "#AD4F7C")]),
  ])

  expect(marker.properties.lines.map(({agency}) => agency)).toEqual(["Weaver"])
})

test("joins stops served without name words by equal names only", () => {
  const bare = (feed, name, lng) => ({
    feed,
    feature: {type: "Feature", geometry: {type: "Point", coordinates: [lng, 51.5]}, properties: {name, station: true}},
  })
  const merged = mergeColocatedStops([bare("a", "Central", -0.1), bare("b", "central", -0.1005), bare("c", "Central Park", -0.101)])

  expect(merged).toHaveLength(2)
})

test("opens the station asked for, not the nearest", () => {
  const features = mergeColocatedStops([
    stop("mta", "42 St-Bryant Pk", [-73.98457, 40.75422], {words: "42 bryant pk st"}),
    stop("mta", "Times Sq-42 St", [-73.98705, 40.75529], {words: "42 sq st times", names: ["TIMES SQ-42 ST"]}),
  ])
  const at = {lng: -73.9846, lat: 40.7542}

  expect(pickStation(features, {...at, name: "times sq 42 st"})).toMatchObject({
    named: true,
    feature: {properties: {name: "Times Sq-42 St"}},
  })
  expect(pickStation(features, {...at, name: "Elsewhere"})).toMatchObject({
    named: false,
    feature: {properties: {name: "42 St-Bryant Pk"}},
  })
  expect(pickStation(features, {lng: -73.97, lat: 40.75, name: "Elsewhere"})).toBeNull()
})
