// Joins the stations of different agencies into one marker each, and finds
// the one a visitor asked for. `Transitmaps.Gtfs.merge_colocated_stops/1`
// does the same within one agency.

// Stations of different agencies this close together can be one interchange.
// Their names have to agree too (`words` and `core` from
// `Transitmaps.StationNames`): distance alone would take Times Square into
// Bryant Park. Bus stops only merge when practically on top of one another.
export const STATION_MERGE_KM = 0.25
const STOP_MERGE_KM = 0.05

const KM_PER_LAT = 110.57
export const kmScale = (lat) => [111.32 * Math.cos((lat * Math.PI) / 180), KM_PER_LAT]
export const lineKey = (line) => line.key || `${line.name}|${line.agency}`

// National Rail lists an operator as one line, and some of those are another
// agency's line (the Elizabeth line, TfL's Weaver). Such a line is listed
// once, as the agency that has more than that one line lists it, unless only
// the other has it drawn.
const mergedLines = (lines) => {
  const service = (line) => `${line.name}|${line.category}`
  const isOperator = (line) => line.agency === line.name
  const operators = new Set(lines.filter(isOperator).map(service))
  const rank = (line) => (line.drawn === false ? 2 : 0) + (isOperator(line) ? 1 : 0)

  const listed = new Map()
  lines.forEach((line) => {
    const key = operators.has(service(line)) ? service(line) : lineKey(line)
    if (!listed.has(key) || rank(line) < rank(listed.get(key))) listed.set(key, line)
  })
  return [...listed.values()]
}

// A list among a station's properties. MapLibre hands a drawn feature's
// arrays back as JSON.
export const listOf = (value) => {
  const list = typeof value === "string" ? JSON.parse(value) : value
  return Array.isArray(list) ? list : []
}

// The stops under a station marker that have departures to show
// (/api/departures).
export const departureIds = (props) => listOf(props.ids).filter(Number.isInteger)

// One stop as the merge sees it. A feature without name words (a fixture, a
// response cached before they were served) has its whole name as its one
// word, so it only joins an equal name.
const stopNode = ({feature, feed}, index) => {
  const {properties, geometry} = feature
  const [lon, lat] = geometry.coordinates
  const whole = String(properties.name || "").toLowerCase()
  const split = (value) => (typeof value === "string" ? value : whole).split(" ").filter(Boolean)
  const words = typeof properties.words === "string" ? split(properties.words) : whole ? [whole] : []
  const core = typeof properties.core === "string" ? split(properties.core) : words

  return {index, feature, feed, lon, lat, station: Boolean(properties.station), words, core}
}

// In kilometres, both longitudes scaled at one latitude: each at its own
// would add an east-west gap to a north-south one (at New York, 85 m to
// every 100 m).
const distance = (a, b) => {
  const [kx, ky] = kmScale((a.lat + b.lat) / 2)
  return Math.hypot((a.lon - b.lon) * kx, (a.lat - b.lat) * ky)
}
const subset = (part, whole) => part.every((word) => whole.includes(word))
const equal = (a, b) => a.length === b.length && subset(a, b)
const same = (a, b) => a.words.length > 0 && b.words.length > 0 && (equal(a.words, b.words) || equal(a.core, b.core))
const covers = (a, b) => b.words.length > 0 && (subset(b.words, a.words) || subset(b.core, a.core))

// The stop whose name covers the others'.
const hubOf = (nodes) => nodes.reduce((hub, node) => (covers(node, hub) && !covers(hub, node) ? node : hub))

// Whether a group is still one place: its hub's name covers every other, and
// the hub's own agency has no second name in it. National Rail's "Waterloo
// East" covers "Waterloo", but it has both, so they are two stations.
const fits = (nodes) => {
  const hub = hubOf(nodes)
  const hubFeeds = new Set(nodes.filter((node) => node === hub || same(node, hub)).map((node) => node.feed))
  return nodes.every((node) => node === hub || same(node, hub) || (covers(hub, node) && !hubFeeds.has(node.feed)))
}

// A grid of cells just over `radius` across, so everything within the radius
// of a point is in its cell or one touching it. Each row counts its columns
// at its own latitude.
const grid = (nodes, radius) => {
  const size = radius * 1.01
  const cells = new Map()
  const rowOf = ({lat}) => Math.floor((lat * KM_PER_LAT) / size)
  const columnOf = ({lon}, row) => Math.floor((lon * kmScale((row * size) / KM_PER_LAT)[0]) / size)
  nodes.forEach((node) => {
    const row = rowOf(node)
    const key = `${columnOf(node, row)},${row}`
    if (!cells.has(key)) cells.set(key, [])
    cells.get(key).push(node)
  })

  // The stops within the radius of `node`, itself left out, nearest first.
  return (node) => {
    const near = []
    const home = rowOf(node)
    for (let row = home - 1; row <= home + 1; row++) {
      const column = columnOf(node, row)
      for (let dx = -1; dx <= 1; dx++) {
        ;(cells.get(`${column + dx},${row}`) || []).forEach((other) => {
          const km = distance(node, other)
          if (other !== node && km <= radius) near.push({node: other, km})
        })
      }
    }
    return near.sort((a, b) => a.km - b.km)
  }
}

// Every pair of `nodes` within `radius` of each other, nearest first.
const pairsWithin = (nodes, radius) => {
  const near = grid(nodes, radius)
  return nodes
    .flatMap((a) => near(a).filter(({node}) => node.index > a.index).map(({node, km}) => ({a, b: node, km})))
    .sort((p, q) => p.km - q.km)
}

// Which group each stop is in: every stop starts alone.
const groupsOf = (nodes) => {
  const groups = new Map(nodes.map((node) => [node.index, [node]]))
  const groupId = new Map(nodes.map((node) => [node.index, node.index]))
  const of = (node) => groups.get(groupId.get(node.index))
  const join = (a, b) => {
    const [into, from] = [of(a), of(b)]
    if (into === from) return
    const id = groupId.get(a.index)
    groups.delete(groupId.get(b.index))
    from.forEach((node) => {
      groupId.set(node.index, id)
      into.push(node)
    })
  }

  return {of, join, all: () => [...groups.values()]}
}

const lineCount = (node) => (node.feature.properties.lines || []).length
const nameOf = (node) => String(node.feature.properties.name || "")
const agencies = (nodes) => new Set(nodes.map((node) => node.feed)).size

// Lower is plainer: fewest words ("Waterloo" before "London Waterloo"), no
// brackets, most lines, the longest name.
const plainer = (a, b) =>
  a.words.length - b.words.length ||
  Number(/[([]/.test(nameOf(a))) - Number(/[([]/.test(nameOf(b))) ||
  lineCount(b) - lineCount(a) ||
  nameOf(b).length - nameOf(a).length ||
  nameOf(a).localeCompare(nameOf(b))

// What a marker joining several agencies' stations is called: the plainest
// of the names that mean what the hub's does. Where only one other name is
// joined and more agencies use it, it wins ("Penn Station" over Amtrak's
// "Ny Moynihan Train Hall At Penn Station").
const label = (stations) => {
  const hub = hubOf(stations)
  const hubNamed = stations.filter((node) => node === hub || same(node, hub))
  const others = stations.filter((node) => !hubNamed.includes(node))
  const oneOther = others.length > 0 && others.every((node) => same(node, others[0]))
  const pool = oneOther && agencies(others) > agencies(hubNamed) ? others : hubNamed
  const name = nameOf([...pool].sort(plainer)[0])
  const joined = new Set(stations.map(nameOf)).size > 1

  return (joined && name.replace(/\s*[([][^()[\]]*[)\]]\s*$/, "")) || name
}

// One marker out of several agencies' stops at the same place: every line
// and mode, sat at their middle. A bus stop never names a station.
const combineStops = (nodes) => {
  const features = nodes.map((node) => node.feature)
  const lines = mergedLines(features.flatMap((feature) => feature.properties.lines || []))
  const stations = nodes.filter((node) => node.station)
  const busiest = [...nodes].sort((a, b) => lineCount(b) - lineCount(a) || nameOf(b).length - nameOf(a).length)[0]
  const best = stations.length ? [...stations].sort(plainer)[0] : busiest
  const mean = (i) => features.reduce((sum, f) => sum + f.geometry.coordinates[i], 0) / features.length
  const worded = stations.filter((node) => typeof node.feature.properties.words === "string")
  const hub = worded.length ? hubOf(worded) : null

  return {
    type: "Feature",
    geometry: {type: "Point", coordinates: [mean(0), mean(1)]},
    properties: {
      ...best.feature.properties,
      name: stations.length ? label(stations) : nameOf(busiest),
      categories: [...new Set(features.flatMap((f) => f.properties.categories || []))],
      lines,
      ids: [...new Set(features.flatMap((f) => departureIds(f.properties)))],
      station: stations.length > 0,
      interchange: new Set(lines.map(lineKey)).size || best.feature.properties.interchange,
      ...(hub && {
        names: [...new Set(worded.flatMap((node) => node.feature.properties.names || []))],
        words: hub.words.join(" "),
        core: hub.core.join(" "),
      }),
    },
  }
}

// `entries` are stop features with the agency each came from, as
// `{feature, feed}`. Returns the features of the markers to draw.
export const mergeColocatedStops = (entries) => {
  const nodes = entries.map(stopNode)
  const stations = nodes.filter((node) => node.station)
  const others = nodes.filter((node) => !node.station)
  const groups = groupsOf(nodes)

  // Equal names first; then names that cover one another, nearest first,
  // while the group they make is still one place.
  const pairs = pairsWithin(stations, STATION_MERGE_KM)
  pairs.forEach(({a, b}) => {
    if (same(a, b)) groups.join(a, b)
  })
  pairs.forEach(({a, b}) => {
    if (groups.of(a) === groups.of(b) || !(covers(a, b) || covers(b, a))) return
    if (fits([...groups.of(a), ...groups.of(b)])) groups.join(a, b)
  })

  // A bus stop joins the nearest station, never linking two; those with no
  // station near them chain among themselves.
  const nearStations = grid(stations, STOP_MERGE_KM)
  const apart = others.filter((node) => {
    const [nearest] = nearStations(node)
    if (nearest) groups.join(nearest.node, node)
    return !nearest
  })
  pairsWithin(apart, STOP_MERGE_KM).forEach(({a, b}) => groups.join(a, b))

  return groups
    .all()
    .sort((a, b) => Math.min(...a.map((n) => n.index)) - Math.min(...b.map((n) => n.index)))
    .map((group) => (group.length === 1 ? group[0].feature : combineStops(group)))
}

// A name without case, accents and punctuation.
const plainName = (name) =>
  String(name || "")
    .normalize("NFD")
    .replace(/\p{M}|['’.]/gu, "")
    .toLowerCase()
    .replace(/[^\p{L}\p{N}]+/gu, " ")
    .trim()

// The marker a visitor asked for, as `{feature, named}`: the nearest one of
// that name (or any of `names`) within half a kilometre of `{lng, lat}`
// (`named`), else the nearest within 250 m. Stations come before other stops.
export const pickStation = (features, {lng, lat, name, title, names = []}) => {
  const [kx, ky] = kmScale(lat)
  const wanted = new Set([name, title, ...names].map(plainName).filter(Boolean))
  const near = features
    .map((feature) => {
      const [x, y] = feature.geometry.coordinates
      return {feature, km: Math.hypot((x - lng) * kx, (y - lat) * ky)}
    })
    .filter(({km}) => km <= 0.5)
    .sort((a, b) => Number(!a.feature.properties.station) - Number(!b.feature.properties.station) || a.km - b.km)

  const named = near.find(({feature: {properties}}) =>
    [properties.name, ...(properties.names || [])].some((candidate) => wanted.has(plainName(candidate)))
  )
  if (named) return {feature: named.feature, named: true}

  const nearest = near.find(({km}) => km <= STATION_MERGE_KM)
  return nearest ? {feature: nearest.feature, named: false} : null
}
