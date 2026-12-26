import {boundsForTimeZone} from "./time_zone_views"

// Where the map opens when the address doesn't name a view: the middle of
// Britain, where the server warms its cache for the agencies (GeoJsonCache's
// @opening_view).
export const DEFAULT_VIEW = {center: [-2.0, 53.8], zoom: 5.5}

// The last view chosen in this browser, as "zoom/lat/lng" (MapLibre's own hash
// format, without the bearing and pitch the map never sets).
const STORAGE_KEY = "transitmaps:view"
const SAVE_INTERVAL = 1000
const ZOOM_RANGE = [4, 19]

const inVisualTest = () => new URLSearchParams(location.search).get("visual_test") === "1"

// The view the map starts on, as options for `new maplibregl.Map`. An address
// with a `#map=` view wins: it is given the default view here, and MapLibre's
// hash handling moves the map to the address's view afterwards.
export const startView = () => {
  if (inVisualTest() || location.hash.startsWith("#map=")) return {...DEFAULT_VIEW}

  const saved = savedView()
  if (saved) return saved

  const box = boundsForTimeZone(Intl.DateTimeFormat().resolvedOptions().timeZone)
  if (box) return {bounds: [[box[0], box[1]], [box[2], box[3]]], fitBoundsOptions: {padding: 24}}

  return {...DEFAULT_VIEW}
}

// Keeps the view as the map settles, at most once a second, so a visitor who
// comes back finds the same place. `chosenView` gives the `{center, zoom}` to
// keep, or null for none. Browsers that refuse storage (private windows) just
// don't remember it.
export const rememberView = (map, chosenView) => {
  if (inVisualTest()) return

  let last = 0
  let timer = null
  const save = () => {
    const view = chosenView()
    if (!view) return

    last = Date.now()
    const {lat, lng} = view.center
    try {
      localStorage.setItem(STORAGE_KEY, `${view.zoom.toFixed(2)}/${lat.toFixed(5)}/${lng.toFixed(5)}`)
    } catch {
      // Storage is unavailable; the view is simply not kept.
    }
  }

  map.on("moveend", () => {
    const wait = SAVE_INTERVAL - (Date.now() - last)
    if (wait <= 0) save()
    else if (!timer) {
      timer = setTimeout(() => {
        timer = null
        save()
      }, wait)
    }
  })
}

// The saved view as map options, or null when there is none or it is out of range.
const savedView = () => {
  try {
    const [zoom, lat, lng] = (localStorage.getItem(STORAGE_KEY) || "").split("/").map(Number)
    const valid =
      [zoom, lat, lng].every(Number.isFinite) &&
      zoom >= ZOOM_RANGE[0] &&
      zoom <= ZOOM_RANGE[1] &&
      Math.abs(lat) <= 85 &&
      Math.abs(lng) <= 180
    return valid ? {center: [lng, lat], zoom} : null
  } catch {
    return null
  }
}
