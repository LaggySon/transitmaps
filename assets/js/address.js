// What is open, as the address says it (DESIGN.md section 12.2): `station`,
// `line`, `train` and `tab`, beside the filters and before the map's #hash.
// Reading and writing only, so anything can use it without a map. Values that
// don't make sense are left out rather than guessed at.

export const DETAIL_KEYS = ["station", "line", "train", "tab"]

const CATEGORIES = ["metro", "tram", "rail", "intercity", "bus", "coach", "ferry"]
const TABS = ["lines", "photos"]

const coordinate = (value, limit) => {
  if (!/^-?\d+(\.\d+)?$/.test(value)) return null
  const number = Number(value)
  return Math.abs(number) <= limit ? number : null
}

// "51.53080,-0.12380,King's Cross": the name may hold commas of its own.
const readStation = (value) => {
  const match = /^([^,]*),([^,]*),([\s\S]+)$/.exec(value || "")
  if (!match) return null
  const lat = coordinate(match[1], 90)
  const lng = coordinate(match[2], 180)
  return lat === null || lng === null || match[3].length > 200 ? null : {lat, lng, name: match[3]}
}

const readLine = (value) => {
  const parts = (value || "").split("~")
  if (parts.length !== 4) return null
  const [category, agency, name, color] = parts
  if (!CATEGORIES.includes(category) || !name || !/^#[0-9a-f]{6}$/i.test(color)) return null
  return {category, agency, name, color}
}

const optionalNumber = (value) => (value === "" ? null : /^\d+$/.test(value) ? Number(value) : undefined)

// A departure's service: feed, trip, date, seq and at. A trip id may hold any
// sign, so the parts are counted from both ends.
const readTrain = (value) => {
  const parts = (value || "").split("~")
  if (parts.length < 5) return null
  const feed = optionalNumber(parts[0])
  const [date, seq, at] = parts.slice(-3)
  const trip = parts.slice(1, -3).join("~")
  const service = {feed, trip, date, seq: optionalNumber(seq), at: optionalNumber(at)}
  if (!feed || !trip || !/^\d{4}-\d{2}-\d{2}$/.test(date)) return null
  return service.seq === undefined || service.at === undefined ? null : service
}

// `{station, line, train, tab}`, each null when the address doesn't say. A
// train only goes with a station, and a station rules out a line.
export const readAddress = (search) => {
  const params = new URLSearchParams(search)
  const station = readStation(params.get("station"))
  const tab = params.get("tab")

  return {
    station,
    line: station ? null : readLine(params.get("line")),
    train: station ? readTrain(params.get("train")) : null,
    tab: station && TABS.includes(tab) ? tab : null,
  }
}

// A query string with its separators left readable.
export const queryString = (params) => {
  const query = params.toString().replaceAll("%2C", ",").replaceAll("%7E", "~")
  return query ? `?${query}` : ""
}

// `search` with what is open set to `open`: its other parameters stay.
export const addressSearch = (search, {station, line, train, tab} = {}) => {
  const params = new URLSearchParams(search)
  DETAIL_KEYS.forEach((key) => params.delete(key))

  if (station) {
    params.set("station", `${station.lat.toFixed(5)},${station.lng.toFixed(5)},${station.name}`)
    if (train) {
      const {feed, trip, date, seq, at} = train
      params.set("train", [feed, trip, date, seq ?? "", at ?? ""].join("~"))
    }
    if (tab) params.set("tab", tab)
  } else if (line) {
    params.set("line", [line.category, line.agency ?? "", line.name, line.color].join("~"))
  }

  return queryString(params)
}
