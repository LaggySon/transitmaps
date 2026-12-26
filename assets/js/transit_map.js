import maplibregl from "../vendor/maplibre-gl"
import {
  PLACES_LAYER_ID,
  groupForClass,
  placeFilter,
  placeLabelPaint,
  placeLayer,
  placePinId,
  placeSubtitle,
  renderPlacePin,
} from "./map_places"
import {addressSearch, queryString, readAddress} from "./address"
import {LinePanel} from "./line_panel"
import {DARK_LINE, fadedLineColor, lineNameColor, readPalette, watchColorScheme, withAlpha} from "./map_palette"
import {NearbyPhotos, nearbyPhotosHtml} from "./nearby_photos"
import {DepartureBoard} from "./station_departures"
import {STATION_MERGE_KM, departureIds, kmScale, lineKey, listOf, mergeColocatedStops, pickStation} from "./station_merge"
import {rememberView, startView} from "./start_view"

const TILE_UPSTREAM = "https://tiles.openfreemap.org"
const tileProxyUrl = (path) => `${location.origin}/tiles${path}`
const BASEMAP_STYLE = tileProxyUrl("/styles/positron")

const routeThroughProxy = (url) =>
  url.startsWith(TILE_UPSTREAM) ? {url: tileProxyUrl(url.slice(TILE_UPSTREAM.length))} : {url}

// The query parameters MapLive reads the menu's state from.
const URL_STATE_KEYS = ["modes", "details", "places", "hide"]

// The map's credits fold this long after it loads, or at the first touch of
// the map (CREDITS_FOLD_EVENTS), whichever comes first.
const CREDITS_FOLD_DELAY = 5000
const CREDITS_FOLD_EVENTS = ["pointerdown", "wheel", "keydown", "touchstart"]

// The title while nothing is open, as the page's head writes it.
const DEFAULT_TITLE = "Transit Maps · Explore public transport"
// The modes a station is looked for in when it is opened by name (findStation).
const STATION_MODES = ["metro", "tram", "rail", "intercity"]
// Half the side of the box a station is looked for in, in km.
const FIND_STATION_KM = 0.6
// The tallest the panel gets on a computer, and its share of a phone's map.
const PANEL_MAX_PX = 36 * 16
const PANEL_SHARE = 0.55
// Something opened by a click is moved this far clear of the panel.
const CLEAR_PX = 40
// A place names the nearest station this close.
const NEAREST_STATION_KM = 1.5

// Agencies are loaded for a view padded by this fraction on every side, so
// lines are already there when a pan brings them on screen.
const LOAD_PADDING = 0.5

// How much of each line's detail the server sends (Gtfs.sanitize_detail/1).
// A zoomed-out view spans dozens of national networks, and their full track
// would not fit in a phone's memory: Belgium at zoom 5 is over 100 MB of it.
const detailForZoom = (zoom) => (zoom < 8 ? "low" : zoom < 11 ? "mid" : "full")

// Stations are drawn from zoom 10.5 (the stops layers' minzoom), so they
// load from 10 and not before.
const STOPS_MIN_ZOOM = 10

// Zoomed in, lines and stations come in grid cells of this many degrees
// (Transitmaps.Gtfs.Cells), each with only what crosses it: a national
// network sent whole to a view of Paris was over 80 MB.
const CELL_DEGREES = {mid: 4, full: 1, stops: 1}

// The cells, as "x,y", of a part's grid covering the view's overlap with an
// agency's service area.
const cellsFor = (part, [west, south, east, north], [[feedWest, feedSouth], [feedEast, feedNorth]]) => {
  const size = CELL_DEGREES[part]
  const [w, s, e, n] = [Math.max(west, feedWest), Math.max(south, feedSouth), Math.min(east, feedEast), Math.min(north, feedNorth)]
  if (w > e || s > n) return []

  const clamp = (value, low, high) => Math.min(Math.max(value, low), high)
  const xs = [clamp(Math.floor(w / size), -180, 179), clamp(Math.floor(e / size), -180, 179)]
  const ys = [clamp(Math.floor(s / size), -90, 89), clamp(Math.floor(n / size), -90, 89)]
  const cells = []
  for (let x = xs[0]; x <= xs[1]; x++) for (let y = ys[0]; y <= ys[1]; y++) cells.push(`${x},${y}`)
  return cells
}

const MODE_ORDER = ["ferry", "coach", "bus", "rail", "intercity", "tram", "metro"]
const MODE_LABEL = {
  ferry: "Ferry",
  coach: "Coach",
  bus: "Bus",
  intercity: "Intercity",
  tram: "Tram",
  metro: "Metro",
}
// A line's width in pixels at each zoom, interpolated linearly between these
// stops: lines thicken as the view comes in, so they keep their weight at
// street level.
const LINE_WIDTHS = [
  [5, 1.25],
  [8, 1.75],
  [11, 2.5],
  [13, 3.5],
  [15, 5],
  [17, 7],
]
// Rail modes draw at the widths above; the road and water modes draw thinner,
// so a bus route does not weigh as much as a metro line.
const LINE_SCALE = {ferry: 0.7, bus: 0.5, coach: 0.5}
// A width expression for a line, from the stops above: each one scaled and
// offset by `scale` and `offset` (in pixels), and never under a pixel. MapLibre
// takes `zoom` only as the input of a top-level interpolate, so each width is
// built as its own interpolate.
const lineWidth = (scale = 1, offset = 0) => [
  "interpolate",
  ["linear"],
  ["zoom"],
  ...LINE_WIDTHS.flatMap(([zoom, width]) => [zoom, Math.max(1, width * scale + offset)]),
]

// Reading order for a station's services: fixed rail modes first, then road,
// then water — the order a passenger scans an interchange, not alphabetical.
const STATION_MODE_ORDER = ["metro", "rail", "intercity", "tram", "bus", "coach", "ferry"]
const modeRank = (category) => {
  const index = STATION_MODE_ORDER.indexOf(category)
  return index === -1 ? STATION_MODE_ORDER.length : index
}
const titleCase = (value) =>
  String(value || "").replace(/(^|[\s-])\w/g, (match) => match.toUpperCase())
// What a mode is called. Rail is National Rail when it comes from the national
// feed, and regional rail otherwise (Transitmaps.Gtfs.RouteTypes.label/2).
const modeLabel = (category, nationalRail = false) => {
  if (category === "rail") return nationalRail ? "National Rail" : "Regional rail"
  return MODE_LABEL[category] || titleCase(category)
}

// Grows a marker dimension with the number of services meeting at a stop.
// Responses cached before interchange counts were served carry no count, so
// those stops fall back to the single-service size.
const interchangeScale = (busy) => [
  "interpolate",
  ["linear"],
  ["coalesce", ["get", "interchange"], 1],
  1,
  1,
  6,
  busy,
]

// MapLibre only accepts a `zoom` expression as the input of a top-level
// interpolate, so the interchange factor cannot wrap one — it multiplies each
// zoom stop's output instead.
const byZoomAndInterchange = (stops, busy) => [
  "interpolate",
  ["linear"],
  ["zoom"],
  ...stops.flatMap(([zoom, size]) => [zoom, ["*", size, interchangeScale(busy)]]),
]

// Stations fade in as the view reaches neighbourhood level; other stops
// (bus stops, platforms without a station) follow once streets are legible.
// Scaled by `factor` (an expression), which lets a focused line fade the
// stations that aren't on it.
const stopOpacity = (factor = 1) => [
  "interpolate",
  ["linear"],
  ["zoom"],
  10.5,
  0,
  11,
  ["*", ["case", ["get", "station"], 1, 0], factor],
  12.5,
  ["*", ["case", ["get", "station"], 1, 0], factor],
  13,
  factor,
]

// Which mode's layer draws a station's name, so a station served by several
// modes is named once: the first of these that it is served by and that the
// visitor has switched on. Bus, coach and ferry come last, for the stations
// that no rail or tram serves.
const LABEL_MODE_ORDER = ["metro", "tram", "rail", "intercity", "bus", "coach", "ferry"]

// A mode's own station names: the stations it labels.
const stationLabelFilter = (cat) => [
  "all",
  ["==", ["get", "station"], true],
  ["==", ["get", "label_mode"], cat],
]

const layerIds = (cat) => ({
  casing: `${cat}-line-casing`,
  line: `${cat}-line`,
  lineLabels: `${cat}-line-labels`,
  stops: `${cat}-stops`,
  labels: `${cat}-station-labels`,
})

// A clicked line (or a service's run), drawn again above every other line
// while it has focus: wider, ringed in the text colour on a halo of the
// background, so it stands out on either basemap whatever its own colour.
const FOCUS_SOURCE_ID = "focus-line"
const FOCUS_HALO_ID = "focus-line-halo"
const FOCUS_CASING_ID = "focus-line-casing"
const FOCUS_LINE_ID = "focus-line"
// How much wider than a rail line the focused one is, at every zoom.
const FOCUS_EXTRA_WIDTH = 2.5
const FOCUS_RING = 1.5
const FOCUS_HALO = 1.5
// A service's run also marks the stations it calls at, at every zoom (the
// map's own station markers wait for zoom 10.5, and a whole run is usually
// seen from further out): rings in the text colour on the line, the first
// and last stops larger.
const FOCUS_STOPS_SOURCE_ID = "focus-stops"
const FOCUS_STOPS_ID = "focus-stops"
// The focused line's station names, in place of the map's own.
const FOCUS_LABELS_SOURCE_ID = "focus-stop-labels"
const FOCUS_STOP_LABELS_ID = "focus-stop-labels"
const focusStopSize = (sizes) => [
  "interpolate",
  ["linear"],
  ["zoom"],
  ...sizes.flatMap(([zoom, size]) => [zoom, ["*", size, ["case", ["get", "terminus"], 1.4, 1]]]),
]
// The run's names, a step up from the map's station names; the ends larger.
const focusStopLabelSize = [
  "interpolate",
  ["linear"],
  ["zoom"],
  ...[
    [8, 10.5],
    [12, 12],
    [16, 14],
  ].flatMap(([zoom, size]) => [zoom, ["*", size, ["case", ["get", "terminus"], 1.1, 1]]]),
]

// The sides a name can sit on, clockwise from east: the anchor that puts it
// there and the offset, in ems, that clears the stop's ring.
const LABEL_SIDES = [
  ["left", [0.8, 0]],
  ["top-left", [0.55, 0.55]],
  ["top", [0, 0.8]],
  ["top-right", [-0.55, 0.55]],
  ["right", [-0.8, 0]],
  ["bottom-right", [-0.55, -0.55]],
  ["bottom", [0, -0.8]],
  ["bottom-left", [0.55, -0.55]],
]
// Below, above, right, left: for a stop the route's direction isn't known at.
const ANY_SIDE = [2, 6, 0, 4]
const labelAnchors = (sides) => sides.flatMap((side) => LABEL_SIDES[(side + 8) % 8])

// A line's track this close to a station gives the line's direction there.
const TANGENT_KM = 0.4

// Which side of a focused route each stop's name sits on (a LABEL_SIDES
// index, or null where the route's direction isn't known), so the names
// read as one column beside the route rather than a scatter around it.
//
// A run (`ordered`, stops in calling order) puts every name on the same side
// of its direction of travel: whichever side faces out of its curves more
// often, or else above or right of it. A clicked line's stations come in no
// order, so each name faces out from the line's middle, and where that is
// unclear (along a straight line) takes the line's own side the same way.
const routeLabelSides = (points, strands, ordered, bearing) => {
  if (points.length === 0) return []

  const [kx, ky] = kmScale(points.reduce((sum, [, lat]) => sum + lat, 0) / points.length)
  const xy = ([lon, lat]) => [lon * kx, lat * ky]
  const sub = (a, b) => [a[0] - b[0], a[1] - b[1]]
  const dot = (a, b) => a[0] * b[0] + a[1] * b[1]
  const unit = (v) => {
    const length = Math.hypot(v[0], v[1])
    return length > 0 ? [v[0] / length, v[1] / length] : null
  }

  const at = points.map(xy)
  const segments = ordered ? [] : strands.flatMap((strand) => strand.slice(1).map((end, i) => [xy(strand[i]), xy(end)]))
  const middle = at.reduce((sum, p) => [sum[0] + p[0] / at.length, sum[1] + p[1] / at.length], [0, 0])

  // The line's long axis, which orders an unordered line's directions.
  const [sxx, syy, sxy] = at.reduce(
    ([xx, yy, xy2], p) => {
      const [dx, dy] = sub(p, middle)
      return [xx + dx * dx, yy + dy * dy, xy2 + dx * dy]
    },
    [0, 0, 0]
  )
  const axisAngle = 0.5 * Math.atan2(2 * sxy, sxx - syy)
  const axis = [Math.cos(axisAngle), Math.sin(axisAngle)]

  const tangentAt = (p) => {
    let best = TANGENT_KM
    let tangent = null

    segments.forEach(([a, b]) => {
      const ab = sub(b, a)
      const lengthSq = dot(ab, ab)
      if (lengthSq === 0) return
      const t = Math.max(0, Math.min(1, dot(sub(p, a), ab) / lengthSq))
      const distance = Math.hypot(p[0] - a[0] - t * ab[0], p[1] - a[1] - t * ab[1])
      if (distance < best) [best, tangent] = [distance, ab]
    })

    return tangent
  }

  // Each stop's left-hand normal, in kilometres with north up. A run's
  // direction at a stop is the way from the stop before to the one after,
  // which rides over the kinks a track makes at a platform; a line's is
  // its track's there.
  const normals = at.map((p, i) => {
    const course = ordered ? sub(at[Math.min(i + 1, at.length - 1)], at[Math.max(i - 1, 0)]) : axis
    const tangent = unit(ordered ? course : tangentAt(p) || [0, 0])
    if (!tangent) return null
    const forward = dot(tangent, course) < 0 ? [-tangent[0], -tangent[1]] : tangent
    return [-forward[1], forward[0]]
  })

  const known = normals.filter(Boolean)
  // Above a level route, right of an upright one.
  const plainSide = Math.sign(known.reduce((sum, n) => sum + n[1] + 0.5 * n[0], 0)) || 1
  const outward = (n, p) => {
    const away = unit(sub(p, middle))
    return away ? dot(n, away) : 0
  }

  let routeSide = plainSide
  if (ordered) {
    const out = normals.reduce((sum, n, i) => sum + (n ? outward(n, at[i]) : 0), 0)
    if (Math.abs(out) >= 0.2 * known.length) routeSide = Math.sign(out)
  }

  return normals.map((n, i) => {
    if (!n) return null
    const facing = ordered ? 0 : outward(n, at[i])
    const sign = Math.abs(facing) > 0.3 ? Math.sign(facing) : routeSide
    // Screen degrees clockwise from east, with the map's rotation.
    const angle = -((Math.atan2(sign * n[1], sign * n[0]) * 180) / Math.PI + bearing)
    return (((Math.round(angle / 45) % 8) + 8) % 8)
  })
}

// How far the other lines fade toward the background while one has focus,
// and how far their names fade. Lines fade by colour, not opacity: a corridor
// where a dozen lines share track would add a dozen faint copies back up to
// nearly solid colour.
const UNFOCUSED_FADE = 0.85
const UNFOCUSED_OPACITY = 0.1
// Stations off a focused line keep a faint marker, so the city's shape
// stays, and lose their names, so the focused line's can be read.
const UNFOCUSED_STOP_OPACITY = 0.25

// Lines first (a focused line above the rest), then their names, then stops
// (a service's above the rest) and station names on top.
const desiredLayerOrder = () =>
  MODE_ORDER.flatMap((cat) => [layerIds(cat).casing, layerIds(cat).line]).concat(
    [FOCUS_HALO_ID, FOCUS_CASING_ID, FOCUS_LINE_ID],
    MODE_ORDER.map((cat) => layerIds(cat).lineLabels),
    MODE_ORDER.map((cat) => layerIds(cat).stops),
    [FOCUS_STOPS_ID],
    MODE_ORDER.map((cat) => layerIds(cat).labels),
    [FOCUS_STOP_LABELS_ID]
  )

// The basemap's neighbourhood, town and village names.
const AREA_LABEL_LAYERS = ["label_other", "label_village", "label_town"]

const TransitMap = {
  mounted() {
    // Categories whose sources and layers exist on the map.
    this.loaded = new Set()
    // Per agency, mode and part, keyed "feedId:category:part": a part is a
    // line detail (low, mid, full) or "stops".
    this.pending = new Map()
    this.feedData = new Map()
    this.feeds = this.parseData("feeds", [])
    this.hidden = new Set(this.parseData("hidden", []))
    this.reportedView = null
    this.renderedKey = null
    this.dataLoadBatch = 0
    this.dataLoading = false
    this.enabled = new Set(this.parseData("enabled", []))
    this.details = new Set(this.parseData("details", ["labels", "lines", "stops"]))
    this.places = new Set(this.parseData("places", []))
    this.placeCatalog = this.parseData("placeCatalog", [])
    this.palette = readPalette()
    // What the panel shows, for the address and the title.
    this.current = null
    // Whether the map was opened on a view of its own.
    this.loadedWithHash = location.hash.includes("map=")
    // How often the visitor has chosen a view (see forgetView).
    this.viewChoices = 0
    this.filterQuery = this.filtersIn(location.search)

    try {
      this.map = new maplibregl.Map({
        container: this.el,
        style: BASEMAP_STYLE,
        ...startView(),
        // The view lives in the URL hash, so a place on the map can be shared.
        hash: "map",
        minZoom: 4,
        // Zoom 14 is as deep as the vector tiles go, so everything past it is
        // overzoom. Allowing three extra levels costs no new data and is what
        // makes a crowded high street readable: the same block covers eight
        // times the pixels at 19, so pins that lost the fight for space at 14
        // all find room and every name ends up on screen.
        maxZoom: 19,
        maxPitch: 0,
        renderWorldCopies: false,
        fadeDuration: 0,
        transformRequest: routeThroughProxy,
        // The basemap brings its own credits; the cities the search finds have
        // theirs here.
        attributionControl: {
          compact: true,
          customAttribution: [
            '<a href="https://maplibre.org/" target="_blank">MapLibre</a>',
            'Cities: <a href="https://www.geonames.org/" target="_blank">GeoNames</a>',
          ],
        },
      })
    } catch (error) {
      this.showMapError(error)
      return
    }
    this.fitFirstSize()
    rememberView(this.map, () => this.chosenView())

    this.map.on("error", (event) => {
      console.error("MapLibre error:", event.error)
      if (!this.styleReady) this.showBasemapError()
    })
    // Layers can be added once the style has loaded. isStyleLoaded() is no
    // guide to that: it stays false while any basemap tile is still loading,
    // and a redraw skipped then would not come back until the map moved.
    this.styleReady = false
    this.map.on("style.load", () => {
      this.styleReady = true
      this.clearBasemapError()
      this.compactLoading()
      this.updateZoomReadout()
      const {layers} = this.map.getStyle()
      this.basemapLayerIds = new Set(layers.map((layer) => layer.id))
      this.basemapLabelsId = layers.find((layer) => layer.type === "symbol")?.id
      this.applyBasemap()
      // Places are added before any transit layer exists, which leaves every
      // pin below the lines and stations the map is actually about.
      this.addPlaceLayers()
      this.syncLayers()
    })
    this.map.on("load", () => {
      this.markMapReady()
      // Unless the visitor has touched the map first (see foldCredits).
      if (!this.creditsFolded) this.creditsTimer = setTimeout(() => this.foldCredits(), CREDITS_FOLD_DELAY)
    })
    this.map.on("zoom", () => this.updateZoomReadout())
    this.map.on("idle", () => this.announceIdle())
    this.map.on("moveend", () => {
      if (this.styleReady) this.syncLayers()
    })
    // A focused line's names are placed by screen direction.
    this.map.on("rotateend", () => this.focus && this.applyFocus())

    this.handleEvent("categories-changed", ({enabled}) => {
      this.enabled = new Set(enabled)
      this.dropHiddenLine()
      if (this.styleReady) this.syncLayers()
    })
    this.handleEvent("details-changed", ({enabled}) => {
      this.details = new Set(enabled)
      this.syncDetails()
    })
    this.handleEvent("places-changed", ({enabled}) => {
      this.places = new Set(enabled)
      this.syncPlaces()
    })
    // An agency was added (or a hand-curated copy retired). What is drawn
    // stays put; a new agency in range simply loads, and a retired one
    // drops out of range. A weekly refresh shows on the next page load.
    this.handleEvent("feeds-changed", ({feeds}) => {
      this.feeds = feeds
      if (this.styleReady) this.syncLayers()
    })
    this.handleEvent("agencies-hidden", ({hidden}) => {
      this.hidden = new Set(hidden)
      this.dropHiddenLine()
      // Not only drawn again: what an agency had loaded goes when it is hidden.
      if (this.styleReady) this.syncLayers()
    })
    // What the map shows, kept in the query string so a refresh or a shared
    // link keeps it. Replaced rather than pushed: a toggle is not a page to go
    // back to. Other parameters and the map's #hash stay as they are.
    this.handleEvent("url-state", ({query}) => {
      const params = new URLSearchParams(location.search)
      URL_STATE_KEYS.forEach((key) => params.delete(key))
      new URLSearchParams(query).forEach((value, key) => params.set(key, value))
      history.replaceState(history.state, "", `${location.pathname}${queryString(params)}${location.hash}`)
      this.filterQuery = this.filtersIn(location.search)
    })
    // A station picked in the search: its details, and the map on it.
    this.handleEvent("show-station", (station) => this.showStation(station))
    // A line picked in the search: the map on it, and its details once it is
    // drawn (see openPendingLine).
    this.handleEvent("show-line", (line) => this.showLine(line))
    // A city or an agency's area: what was open elsewhere is closed.
    this.handleEvent("fly-to", ({bounds}) => {
      this.closePanel()
      this.writeAddress("push")
      this.forgetView()
      this.map.fitBounds(bounds, {padding: this.mapPadding(), duration: 0})
    })

    // A view the visitor chose is not taken from them again.
    this.map.on("movestart", (event) => event.originalEvent && this.forgetView())

    this.zoomInHandler = () => {
      this.forgetView()
      this.map.jumpTo({zoom: this.map.getZoom() + 1})
    }
    this.zoomOutHandler = () => {
      this.forgetView()
      this.map.jumpTo({zoom: this.map.getZoom() - 1})
    }
    this.locateHandler = () => this.locateUser()
    this.setZoomHandler = (event) => {
      const zoom = Number(event.detail?.zoom)
      const center = event.detail?.center
      this.forgetView()
      if (Number.isFinite(zoom)) this.map.jumpTo({zoom, ...(Array.isArray(center) ? {center} : {})})
    }

    // Escape closes one thing at a time: a dialog, the results or the filters
    // (each with its own Escape), then the panel, and from a train's run first
    // back to the board.
    this.escapeHandler = (event) => {
      if (event.key !== "Escape" || event.defaultPrevented) return
      if (document.querySelector("#add-dialog, #search-results, #map-menu")) return
      if (this.departureBoard?.serviceView) this.departureBoard.closeService(this.current.train)
      else if (this.current || this.focus) this.dismiss()
    }
    window.addEventListener("keydown", this.escapeHandler)
    // A link to a part of the page, or a #hash typed in, brings no state: it
    // says nothing about what is open.
    this.popstateHandler = (event) => event.state && this.restoreAddress({popped: true})
    window.addEventListener("popstate", this.popstateHandler)

    // History entries from before a reload name a LiveView that is gone.
    // This one's name goes on the entry the page was loaded on, so what is
    // pushed from here can be gone back to without the page being rebuilt.
    const view = this.el.closest("[data-phx-main]")?.id
    if (view && history.state?.id && history.state.id !== view) {
      history.replaceState({...history.state, id: view}, "")
    }

    this.el.addEventListener("map:zoom-in", this.zoomInHandler)
    this.el.addEventListener("map:zoom-out", this.zoomOutHandler)
    this.el.addEventListener("map:locate", this.locateHandler)
    this.el.addEventListener("map:set-zoom", this.setZoomHandler)

    this.foldCreditsHandler = (event) => this.foldCredits(event.target)
    CREDITS_FOLD_EVENTS.forEach((type) => this.el.addEventListener(type, this.foldCreditsHandler, {passive: true}))

    this.stopWatchingScheme = watchColorScheme(() => this.applyPalette())

    this.map.on("click", (event) => this.handleMapClick(event))
    this.bindPointer([FOCUS_STOPS_ID, FOCUS_STOP_LABELS_ID])
    this.el.querySelector("[data-map-detail-close]")?.addEventListener("click", () => this.dismiss())

    this.el.querySelector("[data-map-notice-dismiss]")?.addEventListener("click", () => this.hideMapNotice())
    this.el.querySelector("[data-map-notice-retry]")?.addEventListener("click", () => {
      const retry = this.noticeRetry
      this.hideMapNotice()
      if (retry) retry()
    })

    this.restoreAddress()
  },

  // The server starts again from the address the page was loaded with.
  reconnected() {
    this.pushEvent("restore-filters", {query: location.search})
    this.setTitle(this.current?.title)
  },

  parseData(key, fallback) {
    try {
      return JSON.parse(this.el.dataset[key])
    } catch (_error) {
      return fallback
    }
  },

  showMapError(error) {
    console.error("Map failed to initialize:", error)
    this.el.dataset.mapReady = "error"
    this.el.innerHTML =
      `<div class="ui-page-state tm-map-error" data-status="failure" role="alert">` +
      `<h2 class="ui-page-state-title">Map failed to load</h2>` +
      `<p>${this.escapeHtml(error.message)}</p>` +
      `<p>Reload the page to try again. A browser without WebGL cannot draw the map.</p></div>`
  },

  markMapReady() {
    this.el.dataset.mapReady = "true"
    if (!this.dataLoading) this.hideLoading()
    this.updateZoomReadout()
  },

  // A basemap that will not load would leave "Loading map…" up for ever, so
  // the failure is named over the map instead, with a way to try again.
  showBasemapError() {
    this.basemapFailed = true
    this.hideLoading()
    this.showMapNotice("The map failed to load.", () => this.retryBasemap())
  },

  // The style came in after all: a notice about it would offer to replace a
  // map that works.
  clearBasemapError() {
    if (this.basemapFailed) this.hideMapNotice()
    this.basemapFailed = false
  },

  retryBasemap() {
    if (this.styleReady) return
    this.showLoading("Loading map…", "Preparing the basemap")
    this.map.setStyle(BASEMAP_STYLE, {diff: false})
  },

  // MapLibre leaves the credits open along the bottom, two lines of them on a
  // phone, until the map is dragged. They fold on their own once the map has
  // been up for a few seconds, or at the visitor's first touch of it,
  // whichever comes first, but not while the visitor is on the credits.
  foldCredits(touched = document.activeElement) {
    const credits = this.el.querySelector(".maplibregl-ctrl-attrib")
    if (credits?.contains(touched)) return

    clearTimeout(this.creditsTimer)
    this.creditsFolded = true
    CREDITS_FOLD_EVENTS.forEach((type) => this.el.removeEventListener(type, this.foldCreditsHandler))
    if (!credits?.classList.contains("maplibregl-compact-show")) return

    credits.classList.remove("maplibregl-compact-show")
    // What a screen reader says of it: MapLibre folds with the class alone.
    credits.open = false
  },

  // The basemap's style is in. Whatever is still loading steps aside to a
  // small status over the map, so tiles and lines fill in as they arrive and
  // the map can be moved meanwhile.
  compactLoading() {
    const loading = this.el.querySelector(".map-loading")
    if (!loading) return
    loading.classList.add("tm-loading--compact")
    if (!this.dataLoading) loading.hidden = true
  },

  showLoading(label, detail, progress = null) {
    const loading = this.el.querySelector(".map-loading")
    if (!loading) return

    const labelEl = loading.querySelector("[data-loading-label]")
    const detailEl = loading.querySelector("[data-loading-detail]")
    const progressEl = loading.querySelector("[data-loading-progress]")

    loading.hidden = false
    if (labelEl) labelEl.textContent = label
    if (detailEl) detailEl.textContent = detail

    // The bar jumps to its value; it never animates (DESIGN.md section 8).
    if (progressEl) {
      const value = progress === null ? 0 : Math.max(0, Math.min(100, Math.round(progress)))
      progressEl.style.setProperty("--value", `${value}%`)
      if (progress === null) progressEl.removeAttribute("aria-valuenow")
      else progressEl.setAttribute("aria-valuenow", String(value))
    }
  },

  hideLoading() {
    const loading = this.el.querySelector(".map-loading")
    if (loading) loading.hidden = true
  },

  // A problem with the map, named at its top, with a way to try again.
  showMapNotice(text, retry) {
    const notice = this.el.querySelector("[data-map-notice]")
    if (!notice) return
    notice.querySelector("[data-map-notice-text]").textContent = text
    this.noticeRetry = retry
    notice.querySelector("[data-map-notice-retry]").hidden = !retry
    notice.hidden = false
  },

  hideMapNotice() {
    const notice = this.el.querySelector("[data-map-notice]")
    if (notice) notice.hidden = true
  },

  // Loading shows only when it takes long enough to notice: a pan that
  // brings in one small agency should not flash a status.
  startDataLoading(batch, keys) {
    clearTimeout(this.loadingTimer)
    this.dataLoading = keys.length > 0
    this.dataLoadProgress = {batch, keys: new Set(keys), complete: new Set()}

    if (this.dataLoading) {
      const delay = this.styleReady ? 400 : 0
      this.loadingTimer = setTimeout(() => this.showDataProgress(batch), delay)
    }
  },

  advanceDataLoading(batch, key) {
    const progress = this.dataLoadProgress
    if (!progress || progress.batch !== batch || !progress.keys.has(key)) return

    progress.complete.add(key)
    if (!this.el.querySelector(".map-loading")?.hidden) this.showDataProgress(batch)
  },

  showDataProgress(batch) {
    const progress = this.dataLoadProgress
    if (!this.dataLoading || progress?.batch !== batch) return

    const complete = progress.complete.size
    const total = progress.keys.size
    this.showLoading(
      "Loading transit data…",
      `${complete} of ${total} ${total === 1 ? "layer" : "layers"}`,
      (complete / total) * 100
    )
  },

  // Lines are drawn as they arrive, at most a few times a second, rather
  // than once everything in view has loaded.
  scheduleRender() {
    if (this.renderTimer) return
    this.renderTimer = setTimeout(() => {
      this.renderTimer = null
      this.render()
    }, 250)
  },

  announceIdle() {
    if (!this.map?.loaded()) return
    this.markMapReady()
    this.el.dataset.mapIdle = "true"
    window.dispatchEvent(new CustomEvent("transit-map:idle", {detail: {zoom: this.map.getZoom()}}))
  },

  updateZoomReadout() {
    const zoom = this.map?.getZoom()
    if (!Number.isFinite(zoom)) return
    this.el.dataset.mapZoom = zoom.toFixed(1)
    const readout = document.querySelector("#map-zoom-readout")
    if (readout) readout.textContent = `z${zoom.toFixed(1)}`
  },

  // What the panel, an open menu, the search row and the controls leave free
  // of the map. With `opening`, the panel counts as open at its full size.
  mapPadding({opening = false} = {}) {
    const frame = this.el.getBoundingClientRect()
    const panel = this.panelElement()
    const menu = document.querySelector("#search-results, #map-menu")?.getBoundingClientRect()
    let padding

    if (this.narrow()) {
      const row = document.querySelector(".tm-side-bar")?.getBoundingClientRect()
      const above = menu || row
      const covered = opening ? frame.height * PANEL_SHARE : panel?.offsetHeight || 0
      const top = above ? above.bottom - frame.top + 16 : 56
      padding = {top, right: 24, bottom: covered ? covered + 24 : 72, left: 24}
    } else {
      const column = menu || ((opening || panel) && document.querySelector("#map-menu-root")?.getBoundingClientRect())
      // Room for half a name beside the panel, under a stop at its edge.
      const left = column ? Math.round(column.right - frame.left) + 56 : 32
      padding = {top: 56, right: 64, bottom: 32, left}
    }

    // Some of the map is always left to fit into.
    padding.top = Math.max(0, Math.min(padding.top, frame.height - padding.bottom - 80))
    padding.left = Math.max(0, Math.min(padding.left, frame.width - padding.right - 80))
    return padding
  },

  // Where the free part's middle is from the map's, in pixels.
  freeOffset(options) {
    const {top, right, bottom, left} = this.mapPadding(options)
    return [(left - right) / 2, (top - bottom) / 2]
  },

  // Jumps to a point, in the middle of what the panel leaves free.
  centerOn(center, zoom) {
    this.map.easeTo({center, zoom, offset: this.freeOffset({opening: true}), duration: 0})
  },

  // Where the panel covers a point of the map, the map moves by just enough to
  // bring it clear.
  revealPoint(lngLat) {
    const panel = this.panelElement()
    if (!panel) return

    const frame = this.el.getBoundingClientRect()
    const box = panel.getBoundingClientRect()
    const {x, y} = this.map.project(lngLat)

    if (this.narrow()) {
      const top = box.top - frame.top
      if (y > top) this.map.panBy([0, y - (top - CLEAR_PX)], {duration: 0})
    } else {
      // A short panel may grow as photos arrive, to the most it can be.
      const right = box.right - frame.left
      const top = box.top - frame.top
      const bottom = Math.min(top + PANEL_MAX_PX, frame.height - 8)
      if (x < right && y > top && y < bottom) this.map.panBy([x - (right + CLEAR_PX), 0], {duration: 0})
    }
  },

  // MapLibre follows the size of its box, but takes no notice of the first
  // report. The strip about a lost connection goes just as the map is made, so
  // without this look a slow start would leave the map short of its box.
  fitFirstSize() {
    const observer = new ResizeObserver(() => {
      observer.disconnect()
      const canvas = this.map.getCanvas()
      const {clientWidth, clientHeight} = this.el
      if (canvas.clientWidth !== clientWidth || canvas.clientHeight !== clientHeight) this.map.resize()
    })
    observer.observe(this.el)
  },

  // The view before a line or a run framed the map, to go back to once it is
  // closed.
  keepView() {
    this.keptView ||= {center: this.map.getCenter(), zoom: this.map.getZoom()}
  },

  restoreView() {
    const view = this.keptView
    this.keptView = null
    if (view) this.map.jumpTo(view)
  },

  // The visitor has chosen a view: it is not left for the one before, nor for
  // something that was still loading.
  forgetView() {
    this.keptView = null
    this.viewChoices++
  },

  // The view to come back to on the next visit: the one the visitor chose, and
  // not where a link, a line or a train's run took the map.
  chosenView() {
    if (this.viewChoices === 0) return null
    return this.keptView || {center: this.map.getCenter(), zoom: this.map.getZoom()}
  },

  destroyed() {
    // What is still loading has nothing left to open or to draw on.
    this.panelRequest = (this.panelRequest || 0) + 1
    this.serviceRequest = (this.serviceRequest || 0) + 1
    this.dataLoadBatch++
    this.styleReady = false
    clearTimeout(this.loadingTimer)
    clearTimeout(this.renderTimer)
    this.linePanel?.stop()
    window.removeEventListener("keydown", this.escapeHandler)
    window.removeEventListener("popstate", this.popstateHandler)
    this.el.removeEventListener("map:zoom-in", this.zoomInHandler)
    this.el.removeEventListener("map:zoom-out", this.zoomOutHandler)
    this.el.removeEventListener("map:locate", this.locateHandler)
    this.el.removeEventListener("map:set-zoom", this.setZoomHandler)
    clearTimeout(this.creditsTimer)
    CREDITS_FOLD_EVENTS.forEach((type) => this.el.removeEventListener(type, this.foldCreditsHandler))
    if (this.stopWatchingScheme) this.stopWatchingScheme()
    this.departureBoard?.stop()
    this.nearbyPhotos?.stop()
    if (this.map) this.map.remove()
  },

  // The basemap in the page's grays (the --map-* tokens), so the transit
  // lines carry the only hues on the map. Labels sit on a halo of the land.
  applyBasemap() {
    const p = this.palette
    const fills = {
      background: p.land,
      park: p.park,
      water: p.water,
      landcover_ice_shelf: p.land,
      landcover_glacier: p.land,
      landuse_residential: p.land,
      landcover_wood: p.park,
      building: p.building,
      aeroway_area: p.building,
      road_area_pier: p.building,
    }

    const lines = {
      waterway: p.water,
      aeroway_taxiway: p.roadCasing,
      aeroway_runway_casing: p.roadCasing,
      aeroway_runway: p.road,
      road_pier: p.roadCasing,
      highway_path: p.road,
      highway_minor: p.road,
      highway_major_casing: p.roadCasing,
      highway_major_inner: p.road,
      highway_major_subtle: p.road,
      highway_motorway_casing: p.motorwayCasing,
      highway_motorway_inner: p.motorway,
      highway_motorway_subtle: p.motorway,
      highway_motorway_bridge_casing: p.motorwayCasing,
      highway_motorway_bridge_inner: p.motorway,
      tunnel_motorway_casing: p.roadCasing,
      tunnel_motorway_inner: p.road,
      boundary_3: p.boundary,
      boundary_2: p.boundary,
      boundary_disputed: p.boundary,
    }

    this.map.getStyle().layers.forEach((layer) => {
      if (!this.basemapLayerIds.has(layer.id)) return
      const key = layer.id.replaceAll("-", "_")

      if (layer.type === "background") {
        this.setPaint(layer.id, "background-color", fills.background)
      } else if (layer.type === "fill" && fills[key]) {
        this.setPaint(layer.id, "fill-color", fills[key])
        // The style outlines buildings in near-white, which a dark map cannot take.
        if (key === "building") this.setPaint(layer.id, "fill-outline-color", p.buildingOutline)
      } else if (layer.type === "line" && lines[key]) {
        this.setPaint(layer.id, "line-color", lines[key])
      } else if (layer.type === "symbol") {
        // Neighbourhood names step back once stations appear, so the stations are read first.
        const area = AREA_LABEL_LAYERS.includes(key) ? ["step", ["zoom"], p.label, 11, p.areaLabel] : null
        this.setPaint(layer.id, "text-color", area ?? (layer.id.includes("water") ? p.waterLabel : p.label))
        this.setPaint(layer.id, "text-halo-color", withAlpha(p.land, 0.9))
        this.setPaint(layer.id, "text-halo-width", 1.2)
      }

      // The app draws its own railways, and road shields are colour the map
      // doesn't need.
      if (layer.id.startsWith("railway") || key.includes("shield")) {
        this.map.setLayoutProperty(layer.id, "visibility", "none")
      }
    })
  },

  // The light or dark mode changed: read the tokens again and repaint
  // everything the map drew from them.
  applyPalette() {
    this.palette = readPalette()
    if (!this.styleReady) return

    this.applyBasemap()
    this.loaded.forEach((cat) => this.paintCategory(cat))
    this.setPaint(FOCUS_HALO_ID, "line-color", this.palette.background)
    this.setPaint(FOCUS_CASING_ID, "line-color", this.palette.foreground)
    this.setPaint(FOCUS_STOPS_ID, "circle-color", this.palette.background)
    this.setPaint(FOCUS_STOPS_ID, "circle-stroke-color", this.palette.foreground)
    Object.entries(this.focusStopLabelPaint()).forEach(([property, value]) =>
      this.setPaint(FOCUS_STOP_LABELS_ID, property, value)
    )
    // Faded lines are mixed with the background, which just changed.
    this.applyFocus()
    this.paintPlaces()
  },

  setPaint(layerId, property, value) {
    try {
      this.map.setPaintProperty(layerId, property, value)
    } catch (_error) {
      // Style layers vary slightly between OpenFreeMap releases.
    }
  },

  addPlaceLayers() {
    this.placePins()
    // Pins go under the basemap's names, and so under the lines too.
    this.map.addLayer(placeLayer(this.palette), this.basemapLabelsId)
    this.bindPlacePointer()
    this.syncPlaces()
  },

  // One pin image per group, in the pin colour and ringed in the current
  // background colour.
  placePins() {
    const pixelRatio = window.devicePixelRatio || 1
    const ring = withAlpha(this.palette.background, 0.95)

    this.placeCatalog.forEach(({id}) => {
      const pin = renderPlacePin(this.palette.pin, id, pixelRatio, ring)
      if (this.map.hasImage(placePinId(id))) this.map.updateImage(placePinId(id), pin)
      else this.map.addImage(placePinId(id), pin, {pixelRatio})
    })
  },

  paintPlaces() {
    this.placePins()
    Object.entries(placeLabelPaint(this.palette)).forEach(([property, value]) =>
      this.setPaint(PLACES_LAYER_ID, property, value)
    )
  },

  // Categories are switched by narrowing the shared layer's filter rather than
  // by hiding layers, so the pins on screen always come from one ranked
  // contest between everything the user asked for.
  syncPlaces() {
    const groups = this.placeCatalog.map(({id}) => id).filter((id) => this.places.has(id))

    // An empty class list is not a valid `match`, so no categories means the
    // layer is simply switched off.
    if (groups.length > 0) this.map.setFilter(PLACES_LAYER_ID, placeFilter(groups))
    this.setVisibility(PLACES_LAYER_ID, groups.length > 0 ? "visible" : "none")
  },

  bindPlacePointer() {
    const setPointer = (on) => () => (this.map.getCanvas().style.cursor = on ? "pointer" : "")
    this.map.on("mouseenter", PLACES_LAYER_ID, setPointer(true))
    this.map.on("mouseleave", PLACES_LAYER_ID, setPointer(false))
  },

  // One handler for every click or tap on the map. It looks for a station (its
  // marker or its name), then a line, then a place within a thumb's reach of
  // the point (a station marker is a few pixels wide) and opens the nearest; a
  // click on nothing closes what is open. While a train's run is picked out,
  // its own stops and track come first.
  handleMapClick(event) {
    const reach = window.matchMedia("(pointer: coarse)").matches ? 16 : 6
    const {x, y} = event.point
    const box = [[x - reach, y - reach], [x + reach, y + reach]]
    const shown = (ids) => ids.filter((id) => this.map.getLayer(id))
    const nearest = (features) =>
      features
        .map((feature) => {
          const [lng, lat] = feature.geometry.type === "Point" ? feature.geometry.coordinates : [event.lngLat.lng, event.lngLat.lat]
          const at = this.map.project([lng, lat])
          return {feature, distance: Math.hypot(at.x - x, at.y - y)}
        })
        .sort((a, b) => a.distance - b.distance)[0]?.feature

    // A station's marker, else its name, right under the point; else within
    // reach. A tap on one station's name is not the marker's beside it.
    const station = (markers, names) => {
      for (const area of [[x, y], box]) {
        for (const ids of [markers, names]) {
          const hit = nearest(this.map.queryRenderedFeatures(area, {layers: shown(ids)}))
          if (hit) return hit
        }
      }
    }

    if (this.departureBoard?.serviceView && this.focus?.stops) {
      const stop = station([FOCUS_STOPS_ID], [FOCUS_STOP_LABELS_ID])
      if (stop) {
        this.selectRunStop(stop.properties)
        return
      }
      // The picked out track keeps things as they are.
      if (this.map.queryRenderedFeatures(box, {layers: shown([FOCUS_LINE_ID, FOCUS_CASING_ID])}).length > 0) return
    }

    const hit = station(
      MODE_ORDER.map((cat) => layerIds(cat).stops),
      [...MODE_ORDER.map((cat) => layerIds(cat).labels), FOCUS_STOP_LABELS_ID]
    )
    const picked = hit?.layer.id === FOCUS_STOP_LABELS_ID ? this.focusedLineStation(hit) : hit
    if (picked) {
      const [lng, lat] = picked.geometry.coordinates
      this.openStationPanel({lng, lat}, picked.properties)
      this.revealPoint({lng, lat})
      return
    }

    const line = this.map.queryRenderedFeatures(box, {layers: shown(MODE_ORDER.map((cat) => layerIds(cat).line))})[0]
    if (line) {
      const cat = MODE_ORDER.find((mode) => layerIds(mode).line === line.layer.id)
      this.openLinePanel(event.lngLat, line.properties, cat, {candidates: this.linesAt(box)})
      return
    }

    const place = nearest(this.map.queryRenderedFeatures(box, {layers: shown([PLACES_LAYER_ID])}))
    if (place) {
      const [lng, lat] = place.geometry.coordinates
      this.openPlacePanel({lng, lat}, place.properties)
      this.revealPoint({lng, lat})
      return
    }

    this.dismiss()
  },

  // The lines drawn within reach of a click, each once: where several share
  // track, any of them can be chosen.
  linesAt(box) {
    const found = new Map()

    MODE_ORDER.forEach((category) => {
      const id = layerIds(category).line
      if (!this.map.getLayer(id)) return

      this.map.queryRenderedFeatures(box, {layers: [id]}).forEach(({properties}) => {
        const key = [category, properties.agency, properties.name, properties.color].join("|")
        if (!found.has(key)) found.set(key, {category, properties})
      })
    })

    return [...found.values()]
  },

  // A stop picked on the map opens in the run, on whichever tab is showing.
  selectRunStop({station, name}) {
    const tab = this.panelElement()?.querySelector("#station-tab-departures")
    if (tab?.getAttribute("aria-selected") === "false") tab.click()
    this.departureBoard.selectStop({station, name})
  },

  // The map's station named by one of a focused line's labels.
  focusedLineStation(label) {
    if (!label || this.focus?.stops) return null
    return (this.stationFeatures || []).find((station) => station.properties.slot === label.properties.slot)
  },

  // A line's details: what it is, the other lines at the same spot, and where
  // it goes. The line is picked out on the map for as long as they are open,
  // and framed unless `fit` says to leave a view it already passes through.
  openLinePanel(lngLat, props, category, {candidates = [], history = "push", fit = "always", focus = true} = {}) {
    const title = props.name || "Transit route"
    const meta = [
      modeLabel(category, this.isNationalRail(props.feed)),
      props.agency !== title && props.agency,
      props.long_name !== title && props.long_name,
    ]
      .filter(Boolean)
      .map((part) => this.escapeHtml(part))
      .join(`<span class="ui-sep">·</span>`)

    const open = (other) =>
      other.category === category && ["agency", "name", "color"].every((key) => other.properties[key] === props[key])
    const chips =
      candidates.length > 1
        ? `<div class="tm-detail-chips" role="group" aria-label="Lines here">${candidates
            .map(
              (other, index) =>
                `<button type="button" class="ui-chip" aria-pressed="${open(other)}" data-line-chip="${index}">` +
                this.swatchHtml(other.properties.color) +
                `<span class="ui-truncate">${this.escapeHtml(other.properties.name || "Transit route")}</span></button>`
            )
            .join("")}</div>`
        : ""

    const element = this.showPanel(
      `<div class="tm-detail-header">` +
        this.titleHtml(title, this.swatchHtml(props.color)) +
        `<div class="tm-detail-meta"><span>${meta}</span></div>${chips}</div>` +
        `<div class="tm-detail-scroll"><div class="tm-detail-body" data-line-stops></div></div>`,
      {focus}
    )

    const line = {category, agency: props.agency ?? "", name: props.name ?? "", color: props.color ?? ""}
    this.current = {kind: "line", line, title}
    this.setTitle(title)
    if (history) this.writeAddress(history)
    this.focusLine({...props, category}, fit)

    element.querySelectorAll("[data-line-chip]").forEach((chip) =>
      chip.addEventListener("click", (event) => {
        event.stopPropagation()
        const {category: cat, properties} = candidates[Number(chip.dataset.lineChip)]
        this.openLinePanel(lngLat, properties, cat, {candidates})
        this.panelElement().querySelector("[data-line-chip][aria-pressed='true']")?.focus()
      })
    )

    this.linePanel = new LinePanel(element.querySelector("[data-line-stops]"), {
      feed: props.feed,
      line,
      near: lngLat,
      onStation: (station) => this.showStation(station),
    })
    this.linePanel.start()
  },

  openPlacePanel(lngLat, props) {
    const group = this.placeCatalog.find(({id}) => id === groupForClass(props.class))
    const meta = [placeSubtitle(props), group?.label].filter(Boolean).join(" · ")
    const near = this.nearestStation(lngLat)
    const distance = near && this.distanceText(near.km)
    const nearest = near
      ? `<div class="tm-nearest"><span class="ui-label">Nearest station</span>` +
        `<button type="button" class="tm-stop-row" data-nearest-station>` +
        `<span class="ui-truncate">${this.escapeHtml(near.feature.properties.name)}</span>` +
        `<span class="tm-stop-distance ui-mono">${distance}</span></button></div>`
      : ""

    const element = this.showPanel(
      `<div class="tm-detail-header">` +
        this.titleHtml(props.name) +
        `<div class="tm-detail-meta"><span>${this.escapeHtml(meta)}</span></div></div>` +
        `<div class="tm-detail-scroll">${nearest}${nearbyPhotosHtml(lngLat, this.photoSearchQuery(props.name, lngLat))}</div>`,
      {marker: lngLat}
    )
    this.current = {kind: "place", title: props.name}
    this.setTitle(props.name)
    this.writeAddress("push")

    element.querySelector("[data-nearest-station]")?.addEventListener("click", (event) => {
      event.stopPropagation()
      const [lng, lat] = near.feature.geometry.coordinates
      this.openStationPanel({lng, lat}, near.feature.properties)
      this.revealPoint({lng, lat})
    })
    this.showNearbyPhotos(lngLat, {radius: 120})
  },

  // The closest of the loaded stations to a point, in a straight line.
  nearestStation({lng, lat}) {
    const [kx, ky] = kmScale(lat)

    return (this.stationFeatures || [])
      .filter((feature) => feature.properties.station)
      .map((feature) => {
        const [x, y] = feature.geometry.coordinates
        return {feature, km: Math.hypot((x - lng) * kx, (y - lat) * ky)}
      })
      .filter(({km}) => km <= NEAREST_STATION_KM)
      .sort((a, b) => a.km - b.km)[0]
  },

  distanceText(km) {
    const metres = Math.round(km * 100) * 10
    return metres < 1000 ? `${metres} m` : `${(metres / 1000).toFixed(1)} km`
  },

  // Starts the panel's nearby photos loading; with `lazy`, they wait until
  // their tab is opened.
  showNearbyPhotos(lngLat, {radius, lazy = false}) {
    const el = this.panelElement()?.querySelector("[data-photos]")
    if (!el) return
    this.nearbyPhotos = new NearbyPhotos(el, lngLat, {radius})
    if (!lazy) this.nearbyPhotos.start()
  },

  // What to search Google Images for: the name, and the town or district
  // it is in, so "Victoria" finds the one on the map. The town comes from
  // the basemap's own place labels, so it costs no request.
  photoSearchQuery(name, lngLat) {
    const area = this.areaName(lngLat)
    return area && !String(name).includes(area) ? `${name} ${area}` : String(name || area || "")
  },

  // The nearest city, town or village among the basemap's loaded place
  // labels, else the nearest suburb or neighbourhood.
  areaName({lng, lat}) {
    let features = []
    try {
      features = this.map.querySourceFeatures("openmaptiles", {sourceLayer: "place"})
    } catch (_error) {
      return null
    }

    const [kx, ky] = kmScale(lat)
    const nearest = (classes) =>
      features
        .filter((feature) => classes.includes(feature.properties.class) && feature.properties.name)
        .map((feature) => {
          const [x, y] = feature.geometry.coordinates
          return {name: feature.properties.name, km: Math.hypot((x - lng) * kx, (y - lat) * ky)}
        })
        .sort((a, b) => a.km - b.km)[0]?.name

    return nearest(["city", "town", "village"]) || nearest(["suburb", "quarter", "neighbourhood", "hamlet"])
  },

  // Agencies whose service area overlaps the view, padded by `padding` of
  // its size on every side.
  feedsNear(padding) {
    const [west, south, east, north] = this.viewBox(padding)

    return this.feeds
      .filter(({bounds: [[w, s], [e, n]]}) => w <= east && e >= west && s <= north && n >= south)
      .map((feed) => feed.id)
      .sort((a, b) => a - b)
  },

  // The view as [west, south, east, north], padded by `padding` of its size
  // on every side.
  viewBox(padding) {
    const bounds = this.map.getBounds()
    const padX = (bounds.getEast() - bounds.getWest()) * padding
    const padY = (bounds.getNorth() - bounds.getSouth()) * padding
    return [bounds.getWest() - padX, bounds.getSouth() - padY, bounds.getEast() + padX, bounds.getNorth() + padY]
  },

  // The agencies drawn right now: near the view and not hidden by the visitor.
  activeFeeds() {
    return this.feedsNear(LOAD_PADDING).filter((id) => !this.hidden.has(id))
  },

  // Reports what is on screen to the menu, then loads whatever the drawn
  // agencies are missing for the enabled modes and redraws as it lands.
  // `skip` holds layers that already failed in an earlier round of this
  // load, so a follow-up round doesn't ask for them again straight away.
  syncLayers(skip = new Set()) {
    const inView = this.feedsNear(0)
    const [west, south, east, north] = this.viewBox(0).map((degrees) => Number(degrees.toFixed(4)))
    const bounds = [
      [west, south],
      [east, north],
    ]
    const viewKey = `${inView.join(",")}|${bounds}`
    if (viewKey !== this.reportedView) {
      this.reportedView = viewKey
      this.pushEvent("view", {feeds: inView, bounds})
    }

    const missing = this.wantedKeys().filter((key) => !this.feedData.has(key) && !skip.has(key))

    this.el.dataset.transitReady = "false"
    this.el.dataset.mapIdle = "false"
    const batch = ++this.dataLoadBatch
    this.startDataLoading(batch, missing)
    this.render()

    const loads = missing.map((key) =>
      this.loadFeed(key).then(() => {
        this.advanceDataLoading(batch, key)
        this.scheduleRender()
      })
    )

    Promise.allSettled(loads).then((results) => {
      this.render()
      if (batch !== this.dataLoadBatch) return

      const failed = new Set([...skip, ...missing.filter((_key, index) => results[index].status === "rejected")])

      // Probes that landed may call for sharper lines: load those as the
      // next round rather than calling the view loaded.
      if (this.wantedKeys().some((key) => !this.feedData.has(key) && !failed.has(key))) {
        this.syncLayers(failed)
        return
      }

      clearTimeout(this.loadingTimer)
      this.dataLoading = false
      this.el.dataset.mapIdle = "false"
      this.el.dataset.transitReady = failed.size === 0 ? "true" : "error"

      // What did load stays on the map; what didn't is named in a notice
      // over it, with a retry that asks only for the missing layers.
      if (this.styleReady) this.hideLoading()
      if (failed.size > 0) {
        this.showMapNotice(
          `${failed.size} transit ${failed.size === 1 ? "layer" : "layers"} failed to load.`,
          () => this.syncLayers()
        )
      } else {
        this.hideMapNotice()
      }
      if (this.map.loaded()) this.announceIdle()
      this.openPendingLine(true)
    })
  },

  // Opens the line picked in the search or named by the address once its
  // track has loaded, at its point nearest the middle of the view. If the view
  // has finished loading without it (its agency or mode is switched off, or it
  // is elsewhere), it is forgotten.
  openPendingLine(settled = false) {
    const pending = this.pendingLine
    if (!pending || this.map.isMoving() || this.dataLoading) return

    const {category, agency, name, color, options, fromAddress, choices} = pending
    const same = (properties, key, value) => (properties[key] ?? "") === (value ?? "")
    const all = this.activeFeeds()
      .flatMap((id) => this.lines(id, category))
      .filter(({properties}) => same(properties, "name", name) && same(properties, "agency", agency))
    const coloured = all.filter(({properties}) => same(properties, "color", color))
    const features = coloured.length > 0 ? coloured : all

    if (features.length === 0) {
      if (!settled) return
      this.pendingLine = null
      // A line named by the address may be somewhere else altogether: the
      // server knows where, and the map goes there as for a search.
      if (fromAddress) {
        const request = this.panelRequest
        this.pushEvent("line-bounds", {category, agency, name, color}, ({bounds}) => {
          // Gone back, or something else opened, while it was looked for.
          if (request !== this.panelRequest) return
          if (bounds && choices === this.viewChoices) this.showLine({category, agency, name, color, bounds})
          else this.writeAddress("replace")
        })
      } else {
        this.current = null
        this.writeAddress("replace")
      }
      return
    }

    this.pendingLine = null
    const middle = this.map.getCenter()
    const [kx, ky] = kmScale(middle.lat)
    let nearest = null
    let best = Infinity

    features.forEach(({geometry, properties}) => {
      const parts = geometry.type === "LineString" ? [geometry.coordinates] : geometry.coordinates
      parts.flat().forEach(([lng, lat]) => {
        const km = Math.hypot((lng - middle.lng) * kx, (lat - middle.lat) * ky)
        if (km < best) [best, nearest] = [km, {lngLat: {lng, lat}, properties}]
      })
    })

    // A view chosen while the line was loading is left alone.
    const fit = choices === this.viewChoices ? options.fit : "never"
    if (nearest) this.openLinePanel(nearest.lngLat, nearest.properties, category, {...options, fit})
  },

  // A station can be opened while some of its agencies are still loading.
  // Once its marker stands for more of them, so do its details, unless the
  // visitor has picked a line or opened a departure meanwhile. Only what
  // changed is drawn again, so the focus and the scroll stay where they are.
  updateOpenStation() {
    const open = this.openStation
    const found = open && pickStation(this.stationFeatures || [], open)
    if (!found?.named) return

    const props = found.feature.properties
    const ids = departureIds(props)
    if (ids.length <= open.ids.length && listOf(props.lines).length <= open.lines) return

    if (this.departureBoard) this.departureBoard.ids = ids
    if (this.focus || this.departureBoard?.serviceView) return

    const [lng, lat] = found.feature.geometry.coordinates
    const element = this.panelElement()
    this.openStation = {...open, names: listOf(props.names), ids, lines: listOf(props.lines).length}

    // Departures arriving for a station that had none bring the tabs with them.
    if (ids.length > 0 && !this.departureBoard) {
      this.openStationPanel({lng, lat}, props, {history: "replace", focus: false})
      return
    }

    const fresh = document.createElement("div")
    fresh.innerHTML = this.stationPanelHtml(props, ids.length > 0, {lng, lat})
    const focused = document.activeElement?.getAttribute?.("data-focus-route")
    const parts = [".tm-detail-title", ".tm-detail-meta", "#station-tab-lines", "[data-station-lines]"]

    parts.forEach((selector) => {
      const [before, after] = [element.querySelector(selector), fresh.querySelector(selector)]
      if (before && after) before.innerHTML = after.innerHTML
      else if (after && selector === ".tm-detail-meta") element.querySelector(".tm-detail-header").append(after)
    })
    this.bindRouteBadges()
    if (focused) {
      element.querySelectorAll("[data-focus-route]").forEach((badge) => {
        if (badge.getAttribute("data-focus-route") === focused) badge.focus({preventScroll: true})
      })
    }

    this.current.title = props.name || "Stop"
    this.current.station = {lng, lat, name: props.name || "Stop"}
    this.setTitle(this.current.title)
    this.writeAddress("replace")
  },

  // What the view needs: each drawn agency's enabled modes, as lines at the
  // zoom's detail, and their stations once they can be drawn.
  // Keys are "feedId:mode:part" for low-detail lines, and
  // "feedId:mode:part:x,y" for a cell of mid or full lines or of stations.
  // An agency is asked only for the modes it runs.
  wantedKeys() {
    const zoom = this.map.getZoom()
    const detail = detailForZoom(zoom)
    const view = this.viewBox(LOAD_PADDING)

    return this.activeFeeds().flatMap((id) => {
      const feed = this.feeds.find((candidate) => candidate.id === id)
      return this.modesOf(feed).flatMap((cat) => {
        if (detail === "low") return [`${id}:${cat}:low`]

        const lines = cellsFor(detail, view, feed.bounds).map((cell) => `${id}:${cat}:${detail}:${cell}`)
        const stops =
          zoom >= STOPS_MIN_ZOOM ? cellsFor("stops", view, feed.bounds).map((cell) => `${id}:${cat}:stops:${cell}`) : []
        return [...lines, ...stops]
      })
    })
  },

  modesOf(feed) {
    return MODE_ORDER.filter((cat) => this.enabled.has(cat) && (!feed?.counts || (feed.counts[cat] || 0) > 0))
  },

  // The loaded keys of an agency's mode drawn as its lines: the view's own
  // cells once any has landed; until then whatever lines are already here,
  // so lines don't blink out while sharper ones arrive.
  lineKeys(id, cat, wanted) {
    const prefix = `${id}:${cat}:`
    const loaded = (key) => this.feedData.has(key)
    const own = wanted.filter((key) => key.startsWith(prefix) && !key.includes(":stops:") && loaded(key))
    if (own.length > 0) return own

    return [...this.feedData.keys()].filter((key) => key.startsWith(prefix) && !key.includes(":stops"))
  },

  lines(id, cat, wanted = this.wantedKeys()) {
    return this.lineKeys(id, cat, wanted).flatMap((key) => this.feedData.get(key).features)
  },

  // Lets go of everything the view does not draw: agencies out of range or
  // hidden, modes switched off, cells out of view, stations below their
  // zoom, and coarser lines once the view's own have landed. Panning across
  // a continent would otherwise keep every network it passed in memory.
  pruneFeedData(keep) {
    for (const key of this.feedData.keys()) {
      if (!keep.has(key)) this.feedData.delete(key)
    }
  },

  // Resolves to the layer's GeoJSON.
  async loadFeed(key) {
    if (this.feedData.has(key)) return this.feedData.get(key)
    if (this.pending.has(key)) return this.pending.get(key)

    const [feedId, cat, part, cell] = key.split(":")
    const query = `feed=${feedId}&cats=${encodeURIComponent(cat)}${cell ? `&cell=${cell}` : ""}`
    const url = part === "stops" ? `/api/stops.geojson?${query}` : `/api/routes.geojson?${query}&detail=${part}`

    // A server error is often a first build of a big agency running long
    // while others build too, so one retry follows a short wait.
    const request = (async () => {
      let response = await fetch(url).catch(() => null)
      if (!response?.ok) {
        await new Promise((resolve) => setTimeout(resolve, 2000))
        response = await fetch(url)
      }
      if (!response.ok) throw new Error(`Could not load ${key}`)
      const data = await response.json()
      // Lines are marked with the agency they came from: what its rail is
      // called depends on it, and /api/line asks for it.
      const feed = Number(feedId)
      ;(data.features || []).forEach(({properties}) => {
        properties.feed = feed
        if (Array.isArray(properties.lines)) properties.lines.forEach((line) => (line.feed = feed))
      })
      this.feedData.set(key, data)
      return data
    })()

    this.pending.set(key, request)

    try {
      return await request
    } catch (error) {
      console.error(`Unable to load transit data for ${key}:`, error)
      throw error
    } finally {
      this.pending.delete(key)
    }
  },

  // Draws every enabled mode from the active agencies' data: their lines
  // side by side, and their stations merged across agencies so a shared
  // interchange is one marker. Redrawing is skipped while nothing it depends
  // on has changed, since a pan alone must not re-tessellate a country.
  render() {
    if (!this.styleReady) return

    const active = this.activeFeeds()
    const wanted = this.wantedKeys()
    const drawn = active.flatMap((id) => MODE_ORDER.filter((cat) => this.enabled.has(cat)).map((cat) => [id, cat]))
    const lineKeys = drawn.flatMap(([id, cat]) => this.lineKeys(id, cat, wanted))
    const stopKeys = wanted.filter((key) => key.includes(":stops:") && this.feedData.has(key))
    this.pruneFeedData(new Set([...lineKeys, ...stopKeys]))
    // Which modes are on decides which layer names each station, so it is part of the key.
    const renderKey = [...lineKeys, ...stopKeys, `on:${MODE_ORDER.filter((cat) => this.enabled.has(cat))}`].join(",")

    if (renderKey !== this.renderedKey) {
      this.renderedKey = renderKey
      const stopsByCategory = this.mergedStops(stopKeys)
      this.stationFeatures = [...new Set([...stopsByCategory.values()].flat())]

      let drawnLines = 0
      MODE_ORDER.filter((cat) => this.enabled.has(cat)).forEach((cat) => {
        const routes = {
          type: "FeatureCollection",
          features: active.flatMap((id) => this.lines(id, cat, wanted)),
        }
        drawnLines += routes.features.length
        const stops = {type: "FeatureCollection", features: stopsByCategory.get(cat) || []}

        if (this.map.getSource(`${cat}-routes`)) {
          this.map.getSource(`${cat}-routes`).setData(routes)
          this.map.getSource(`${cat}-stops`).setData(stops)
        } else {
          this.map.addSource(`${cat}-routes`, {type: "geojson", data: routes})
          this.map.addSource(`${cat}-stops`, {type: "geojson", data: stops})
          this.addCategoryLayers(cat)
          this.loaded.add(cat)
        }
      })
      // How many lines the map hands MapLibre, for tests to read.
      this.el.dataset.drawnLines = String(drawnLines)
    }

    MODE_ORDER.forEach((cat) => (this.enabled.has(cat) ? this.setCategoryVisibility(cat) : this.hideCategory(cat)))
    this.openPendingLine()
    this.updateOpenStation()
    this.applyFocus()
  },

  // -- focusing a line ---------------------------------------------------------

  // Clicking a line picks it out: it is drawn again on top, wider and cased
  // in white, every other line fades back, and the map frames all of it. The
  // line is found by what it is (mode, operator, name, colour) in every loaded
  // agency, so the whole line is framed, not just the tiles on screen.
  focusLine(props, fit = "always") {
    const line = {agency: props.agency ?? null, name: props.name ?? null, color: props.color ?? null}
    this.focusFirstMatch(props.category, [line], fit)
  },

  // A station lists routes, and the map draws lines that may group several
  // (New York's Q is drawn as the yellow "N Q R W"), so a route picked there
  // is matched by name and colour, else by its operator's line of that
  // colour, else by name alone. Returns whether anything matched.
  focusRoute({category, agency, name, color}, fit = "always") {
    return this.focusFirstMatch(category, [{agency, name, color}, {agency, color}, {agency, name}], fit)
  },

  focusFirstMatch(category, candidates, fit = "always") {
    const match = candidates
      .map((fields) => ({category, fields}))
      .find((focus) => this.featuresMatching(focus).length > 0)

    if (!match) return false
    const features = this.featuresMatching(match)
    this.serviceRequest = (this.serviceRequest || 0) + 1
    this.focus = {...match, feed: features[0].properties.feed}
    this.applyFocus()
    this.fitFeatures(features, fit)
    return true
  },

  // A line switched off, or whose agency is hidden, is gone from the map: its
  // details close, and a station that had picked it out lets go of it.
  dropHiddenLine() {
    const line = this.focus?.fields && this.focus
    if (!line || (this.enabled.has(line.category) && !this.hidden.has(line.feed))) return

    if (this.current?.kind === "line") {
      this.closePanel()
      this.forgetView()
      this.writeAddress("replace")
    } else if (!line.stops) {
      this.clearFocus()
      this.panelElement()
        ?.querySelectorAll("[data-focus-route]")
        .forEach((badge) => badge.setAttribute("aria-pressed", "false"))
    }
  },

  // A service's whole run, opened from a station's departures, picks out
  // the track it runs (/api/service/path) the way a clicked line does. Where
  // no track was found, its line stands in.
  async focusService({service, line = {}}, {fit = "always"} = {}) {
    const request = (this.serviceRequest = (this.serviceRequest || 0) + 1)
    const choices = this.viewChoices
    let path = {}

    try {
      const params = new URLSearchParams({feed: String(service.feed), trip: service.trip})
      const response = await fetch(`/api/service/path?${params}`, {headers: {accept: "application/json"}})
      if (response.ok) path = await response.json()
    } catch (_error) {
      // The line stands in.
    }

    // The run was closed, or another opened, while its track loaded.
    if (request !== this.serviceRequest) return
    // A view chosen meanwhile is left alone.
    if (choices !== this.viewChoices) fit = "never"

    const features = path.features || []
    const stops = path.stops || []

    if (features.length === 0 && line.category) {
      const route = {category: line.category, agency: line.agency, name: line.name, color: line.color}
      if (this.focusRoute(route, fit)) {
        // The line stands in for the track; the run's stations are still marked.
        this.focus = {...this.focus, stops}
        this.applyFocus()
        return
      }
    }

    if (features.length === 0 && stops.length === 0) return

    this.focus = {category: line.category, features, stops}
    this.applyFocus()
    this.fitFeatures([...features, ...stops], fit)
  },

  // Fits the view to lines and points alike, keeping the view it had. With
  // `fit` "if-outside", a view they already pass through is left alone, and
  // with "never" any view is.
  fitFeatures(features, fit = "always") {
    if (fit === "never" || (fit === "if-outside" && this.inView(features))) return

    const bounds = new maplibregl.LngLatBounds()
    const extend = (coordinates) =>
      typeof coordinates[0] === "number" ? bounds.extend(coordinates) : coordinates.forEach(extend)
    features.forEach((feature) => extend(feature.geometry.coordinates))

    if (!bounds.isEmpty()) {
      this.keepView()
      // The panel may still be loading what will fill it.
      this.map.fitBounds(bounds, {padding: this.mapPadding({opening: true}), maxZoom: 15, duration: 0})
    }
  },

  inView(features) {
    const view = this.map.getBounds()
    const inside = (coordinates) =>
      typeof coordinates[0] === "number" ? view.contains(coordinates) : coordinates.some(inside)
    return features.some((feature) => inside(feature.geometry.coordinates))
  },

  clearFocus() {
    // A service's track still loading is no longer wanted.
    this.serviceRequest = (this.serviceRequest || 0) + 1
    if (!this.focus) return
    this.focus = null
    this.applyFocus()
  },

  focusedFeatures() {
    if (!this.focus) return []
    return this.focus.features || this.featuresMatching(this.focus)
  },

  // Loaded lines of `category` whose properties equal every one of `fields`.
  featuresMatching({category, fields}) {
    const entries = Object.entries(fields)

    return this.activeFeeds()
      .flatMap((id) => this.lines(id, category))
      .filter(({properties}) => entries.every(([key, value]) => (properties[key] ?? null) === (value ?? null)))
  },

  // Draws the focused line (or nothing) and fades the rest to match. Run on
  // every render, so the focus follows agencies loading as the map moves.
  applyFocus() {
    if (!this.styleReady) return

    const data = {type: "FeatureCollection", features: this.focusedFeatures()}

    if (this.map.getSource(FOCUS_SOURCE_ID)) {
      this.map.getSource(FOCUS_SOURCE_ID).setData(data)
    } else {
      this.map.addSource(FOCUS_SOURCE_ID, {type: "geojson", data})
      this.addLayerInOrder({
        id: FOCUS_HALO_ID,
        type: "line",
        source: FOCUS_SOURCE_ID,
        layout: {"line-join": "round", "line-cap": "round"},
        paint: {
          "line-color": this.palette.background,
          "line-width": lineWidth(1, FOCUS_EXTRA_WIDTH + 2 * (FOCUS_RING + FOCUS_HALO)),
        },
      })
      this.addLayerInOrder({
        id: FOCUS_CASING_ID,
        type: "line",
        source: FOCUS_SOURCE_ID,
        layout: {"line-join": "round", "line-cap": "round"},
        paint: {"line-color": this.palette.foreground, "line-width": lineWidth(1, FOCUS_EXTRA_WIDTH + 2 * FOCUS_RING)},
      })
      this.addLayerInOrder({
        id: FOCUS_LINE_ID,
        type: "line",
        source: FOCUS_SOURCE_ID,
        layout: {"line-join": "round", "line-cap": "round"},
        paint: {"line-color": ["get", "color"], "line-width": lineWidth(1, FOCUS_EXTRA_WIDTH)},
      })
    }

    const stations = this.focusedStations()
    const stops = {type: "FeatureCollection", features: stations.stops}

    if (this.map.getSource(FOCUS_STOPS_SOURCE_ID)) {
      this.map.getSource(FOCUS_STOPS_SOURCE_ID).setData(stops)
    } else {
      this.map.addSource(FOCUS_STOPS_SOURCE_ID, {type: "geojson", data: stops})
      this.addLayerInOrder({
        id: FOCUS_STOPS_ID,
        type: "circle",
        source: FOCUS_STOPS_SOURCE_ID,
        paint: {
          "circle-color": this.palette.background,
          "circle-stroke-color": this.palette.foreground,
          "circle-radius": focusStopSize([
            [6, 2.5],
            [10, 3.5],
            [14, 5],
            [17, 6.5],
          ]),
          "circle-stroke-width": focusStopSize([
            [6, 1.2],
            [12, FOCUS_RING],
          ]),
        },
      })
    }

    const labels = {type: "FeatureCollection", features: this.focusLabels(stations.labels)}

    if (this.map.getSource(FOCUS_LABELS_SOURCE_ID)) {
      this.map.getSource(FOCUS_LABELS_SOURCE_ID).setData(labels)
    } else {
      this.map.addSource(FOCUS_LABELS_SOURCE_ID, {type: "geojson", data: labels})
      this.addLayerInOrder({
        id: FOCUS_STOP_LABELS_ID,
        type: "symbol",
        source: FOCUS_LABELS_SOURCE_ID,
        layout: {
          "text-field": ["get", "name"],
          // The ends of a run in bold.
          "text-font": ["case", ["get", "terminus"], ["literal", ["Noto Sans Bold"]], ["literal", ["Noto Sans Regular"]]],
          "text-size": focusStopLabelSize,
          // Its own side of the route (routeLabelSides), squarely or a
          // little to either side.
          "text-variable-anchor-offset": ["get", "anchors"],
          "text-justify": "auto",
          "text-max-width": 10,
          "text-padding": 2,
          // The ends of the run first, then the busiest interchanges.
          "symbol-sort-key": ["case", ["get", "terminus"], -1000, ["-", 0, ["coalesce", ["get", "interchange"], 1]]],
        },
        paint: this.focusStopLabelPaint(),
      })
    }

    // What has focus, for tests to read: a clicked line or a service's run.
    this.el.dataset.focus = !this.focus ? "" : this.focus.features ? "service" : "line"
    this.el.dataset.focusStops = String(stops.features.length)
    this.el.dataset.focusLabels = String(labels.features.length)

    this.applyStationFocus(stations)

    const color = this.focus ? fadedLineColor(this.palette.background, UNFOCUSED_FADE) : ["get", "color"]
    this.loaded.forEach((cat) => {
      const ids = layerIds(cat)
      if (this.map.getLayer(ids.line)) this.map.setPaintProperty(ids.line, "line-color", color)
      // A faded line needs no outline to stand out from the basemap.
      if (this.map.getLayer(ids.casing)) this.map.setPaintProperty(ids.casing, "line-opacity", this.focus ? 0 : 1)
      if (this.map.getLayer(ids.lineLabels)) {
        // A focused line keeps its name; the rest fade with their lines. A
        // service's run is drawn from its own track, which has no name on
        // the map, so every name fades.
        this.map.setPaintProperty(
          ids.lineLabels,
          "text-opacity",
          !this.focus ? 1 : this.focus.fields ? ["case", this.focusMatch(), 1, UNFOCUSED_OPACITY] : UNFOCUSED_OPACITY
        )
      }
    })
  },

  // The map's stations on the focused line, by slot. A clicked line's are
  // the stations that list it. A service's run marks its own stations, so
  // the map's markers under them (`covered`) step aside rather than show
  // twice, a little apart; the run's stops take their interchange size, so
  // the busiest keep their names first.
  focusedStations() {
    const none = {on: [], covered: [], stops: [], labels: []}
    if (!this.focus) return none

    const stations = (this.stationFeatures || []).filter((station) => station.properties.station)

    if (!this.focus.stops) {
      const entries = Object.entries(this.focus.fields)
      const onLine = stations.filter((station) =>
        (station.properties.lines || []).some(
          (line) => line.category === this.focus.category && entries.every(([key, value]) => (line[key] ?? null) === (value ?? null))
        )
      )
      return {...none, on: onLine.map((station) => station.properties.slot), labels: onLine}
    }

    const covered = []
    const stops = this.focus.stops.map((stop) => {
      const [lon, lat] = stop.geometry.coordinates
      const [kx, ky] = kmScale(lat)
      let nearest = null
      let best = STATION_MERGE_KM

      stations.forEach((station) => {
        const [slon, slat] = station.geometry.coordinates
        const distance = Math.hypot((slon - lon) * kx, (slat - lat) * ky)
        if (distance <= best) [nearest, best] = [station, distance]
      })

      if (!nearest) return stop
      covered.push(nearest.properties.slot)
      return {...stop, properties: {...stop.properties, interchange: nearest.properties.interchange}}
    })

    return {on: covered, covered, stops, labels: stops}
  },

  // The focused line's station names, each placed on its side of the route.
  focusLabels(points) {
    const strands = this.focusedFeatures().flatMap(({geometry}) =>
      geometry.type === "LineString" ? [geometry.coordinates] : geometry.type === "MultiLineString" ? geometry.coordinates : []
    )
    const sides = routeLabelSides(
      points.map((point) => point.geometry.coordinates),
      strands,
      Boolean(this.focus?.stops),
      this.map.getBearing()
    )

    return points.map((point, i) => {
      const side = sides[i]
      const terminus = Boolean(point.properties.terminus)
      // A name keeps to its side of the route, and waits for a closer view
      // where that side has no room. The ends of a run may cross over.
      const choices = side === null ? ANY_SIDE : [side, side - 1, side + 1, ...(terminus ? [side + 4] : [])]

      return {
        type: "Feature",
        geometry: point.geometry,
        properties: {
          name: point.properties.name,
          // What a tap on the name opens: a run's stop (`station`), or the
          // map's station under a clicked line (`slot`).
          station: point.properties.station ?? null,
          slot: point.properties.slot ?? null,
          terminus,
          interchange: point.properties.interchange ?? 1,
          anchors: labelAnchors(choices),
        },
      }
    })
  },

  // Fades the stations off the focused line and hides the map's names: the
  // focused line's are drawn on their own (FOCUS_STOP_LABELS_ID).
  applyStationFocus({on, covered}) {
    const inSlots = (slots) => ["in", ["get", "slot"], ["literal", slots]]
    // A clicked line no station lists (or none loaded yet) fades nothing.
    const fading = this.focus && (this.focus.stops || on.length > 0)
    const factor = !fading ? 1 : ["case", inSlots(covered), 0, inSlots(on), 1, UNFOCUSED_STOP_OPACITY]
    const labelFilter = (cat) => (!fading ? stationLabelFilter(cat) : ["all", stationLabelFilter(cat), inSlots([])])

    this.el.dataset.focusStations = String(on.length)

    this.loaded.forEach((cat) => {
      const ids = layerIds(cat)
      this.setPaint(ids.stops, "circle-opacity", stopOpacity(factor))
      this.setPaint(ids.stops, "circle-stroke-opacity", stopOpacity(factor))
      if (this.map.getLayer(ids.labels)) this.map.setFilter(ids.labels, labelFilter(cat))
    })
  },

  focusStopLabelPaint() {
    return {
      "text-color": this.palette.foreground,
      "text-halo-color": withAlpha(this.palette.background, 0.96),
      "text-halo-width": 1.7,
      "text-halo-blur": 0.35,
    }
  },

  focusMatch() {
    return [
      "all",
      ...Object.entries(this.focus.fields).map(([key, value]) => ["==", ["get", key], value ?? null]),
    ]
  },

  // Each agency's stations, once each (a station serving two modes arrives in
  // both modes' responses), merged across agencies and handed to every mode
  // they serve.
  mergedStops(keys, data = this.feedData) {
    const unique = new Map()

    keys.forEach((key) => {
      const feedId = key.split(":")[0]
      ;(data.get(key)?.features || []).forEach((feature) => {
        const id = `${feedId}|${feature.geometry.coordinates.join(",")}|${feature.properties.name}`
        if (!unique.has(id)) unique.set(id, {feature, feed: feedId})
      })
    })

    const byCategory = new Map()
    // Each station is numbered, so a focused line can pick out its own, and
    // told which mode names it.
    mergeColocatedStops([...unique.values()]).forEach((merged, slot) => {
      const categories = merged.properties.categories || []
      const labelMode = LABEL_MODE_ORDER.find((cat) => categories.includes(cat) && this.enabled.has(cat)) || null
      const station = {...merged, properties: {...merged.properties, slot, label_mode: labelMode}}
      categories.forEach((cat) => {
        if (!byCategory.has(cat)) byCategory.set(cat, [])
        byCategory.get(cat).push(station)
      })
    })

    return byCategory
  },

  hideCategory(cat) {
    if (!this.loaded.has(cat)) return
    Object.values(layerIds(cat)).forEach((id) => this.setVisibility(id, "none"))
  },

  setCategoryVisibility(cat) {
    const ids = layerIds(cat)
    const visible = this.enabled.has(cat)

    this.setVisibility(ids.casing, visible ? "visible" : "none")
    this.setVisibility(ids.line, visible ? "visible" : "none")
    this.setVisibility(ids.lineLabels, visible && this.details.has("lines") ? "visible" : "none")
    this.setVisibility(ids.stops, visible && this.details.has("stops") ? "visible" : "none")
    this.setVisibility(ids.labels, visible && this.details.has("labels") ? "visible" : "none")
  },

  syncDetails() {
    this.loaded.forEach((cat) => this.setCategoryVisibility(cat))
  },

  setVisibility(id, visibility) {
    if (this.map.getLayer(id)) this.map.setLayoutProperty(id, "visibility", visibility)
  },

  addCategoryLayers(cat) {
    const ids = layerIds(cat)
    const scale = LINE_SCALE[cat] ?? 1

    // Lines that would fade into the basemap sit on a thin outline: bright
    // ones (yellows) on the light map, dark ones on the dark map.
    this.addLayerInOrder({
      id: ids.casing,
      type: "line",
      source: `${cat}-routes`,
      filter: this.casingFilter(),
      layout: {"line-join": "round", "line-cap": "round"},
      paint: {
        "line-color": this.casingColor(),
        "line-width": lineWidth(scale, 2),
      },
    })

    // Every line on its own centreline, in one flat colour. Lines sharing
    // track draw on top of one another; nothing separates them.
    this.addLayerInOrder({
      id: ids.line,
      type: "line",
      source: `${cat}-routes`,
      layout: {"line-join": "round", "line-cap": "round"},
      paint: {
        "line-color": ["get", "color"],
        "line-width": lineWidth(scale),
      },
    })

    this.addLayerInOrder({
      id: ids.lineLabels,
      type: "symbol",
      source: `${cat}-routes`,
      minzoom: 10.5,
      layout: {
        "symbol-placement": "line",
        "symbol-spacing": 420,
        "text-field": ["get", "name"],
        "text-font": ["Noto Sans Bold"],
        "text-size": ["interpolate", ["linear"], ["zoom"], 10.5, 10.5, 16, 14],
        "text-letter-spacing": -0.01,
        "text-padding": 4,
        "text-optional": true,
      },
      paint: {
        "text-color": lineNameColor(this.palette),
        // Opaque: the name is read against this, not the line under it.
        "text-halo-color": this.palette.background,
        "text-halo-width": 2.2,
        "text-halo-blur": 0.3,
      },
    })

    this.addLayerInOrder({
      id: ids.stops,
      type: "circle",
      source: `${cat}-stops`,
      // Stations wait for a neighbourhood-level view (fading in from 10.5 to
      // 11); further out they only crowd the lines. Other stops wait for 13.
      minzoom: 10.5,
      paint: {
        "circle-color": this.palette.background,
        "circle-stroke-color": this.palette.foreground,
        // Scaled by how many services meet at the stop, so a six-line
        // interchange reads as a landmark and a single-line halt stays a dot.
        // Below zoom 13 stations sit only a few pixels apart, so the markers
        // (radius and ring alike) shrink to stay separate small rings on the
        // line rather than running together into a chain.
        "circle-radius": byZoomAndInterchange(
          [
            [10, 1.4],
            [12, 3],
            [13, 4.5],
            [15, 5.8],
            [17, 7],
            [19, 8.5],
          ],
          1.5
        ),
        "circle-stroke-width": byZoomAndInterchange(
          [
            [10, 0.65],
            [12, 1],
          ].map(([zoom, factor]) => [zoom, ["*", factor, ["case", ["get", "station"], 1.7, 1.05]]]),
          1.35
        ),
        "circle-opacity": stopOpacity(),
        "circle-stroke-opacity": stopOpacity(),
      },
    })

    this.addLayerInOrder({
      id: ids.labels,
      type: "symbol",
      source: `${cat}-stops`,
      minzoom: 11,
      filter: stationLabelFilter(cat),
      layout: {
        "text-field": ["get", "name"],
        // Bold where three or more lines meet, so the interchanges stand out.
        "text-font": [
          "case",
          [">=", ["coalesce", ["get", "interchange"], 1], 3],
          ["literal", ["Noto Sans Bold"]],
          ["literal", ["Noto Sans Regular"]],
        ],
        "text-size": byZoomAndInterchange(
          [
            [8, 9.5],
            [12, 11.5],
            [16, 13.5],
          ],
          1.12
        ),
        // The name goes on whichever side of its marker has room, pushed out
        // past the ring by the radial offset: a big interchange's name clears
        // its larger dot instead of sitting on top of it.
        "text-variable-anchor": ["top", "bottom", "left", "right"],
        "text-radial-offset": 0.78,
        "text-justify": "auto",
        "text-max-width": 12,
        "text-padding": 3,
        "text-optional": true,
        // Busiest interchange first: when names compete for room, the place
        // people actually change at is the one that keeps its label.
        "symbol-sort-key": ["-", 0, ["coalesce", ["get", "interchange"], 1]],
      },
      paint: {
        "text-color": this.palette.foreground,
        "text-halo-color": withAlpha(this.palette.background, 0.96),
        "text-halo-width": 1.7,
        "text-halo-blur": 0.35,
      },
    })

    this.bindLayerPointers(cat)
  },

  casingFilter() {
    return this.palette.dark ? DARK_LINE : ["==", ["get", "light"], true]
  },

  casingColor() {
    return withAlpha(this.palette.foreground, 0.45)
  },

  // Repaints a mode's layers from the current palette.
  paintCategory(cat) {
    const ids = layerIds(cat)

    if (this.map.getLayer(ids.casing)) this.map.setFilter(ids.casing, this.casingFilter())
    this.setPaint(ids.casing, "line-color", this.casingColor())
    this.setPaint(ids.lineLabels, "text-color", lineNameColor(this.palette))
    this.setPaint(ids.lineLabels, "text-halo-color", this.palette.background)
    this.setPaint(ids.stops, "circle-color", this.palette.background)
    this.setPaint(ids.stops, "circle-stroke-color", this.palette.foreground)
    this.setPaint(ids.labels, "text-color", this.palette.foreground)
    this.setPaint(ids.labels, "text-halo-color", withAlpha(this.palette.background, 0.96))
  },

  // Lines go under the basemap's place names, as on a printed transit map,
  // so "Manchester" stays readable where a dozen lines meet; their own
  // names, the stations and the station names stay on top of everything.
  addLayerInOrder(layer) {
    const order = desiredLayerOrder()
    const isLine = (id) => this.map.getLayer(id)?.type === "line"
    const beforeId =
      order
        .slice(order.indexOf(layer.id) + 1)
        .find((id) => this.map.getLayer(id) && (layer.type !== "line" || isLine(id))) ??
      (layer.type === "line" ? this.basemapLabelsId : undefined)
    this.map.addLayer(layer, beforeId)
  },

  bindLayerPointers(cat) {
    const ids = layerIds(cat)
    this.bindPointer([ids.stops, ids.labels, ids.line])
  },

  // The pointer says what can be clicked.
  bindPointer(layers) {
    const setPointer = (on) => () => (this.map.getCanvas().style.cursor = on ? "pointer" : "")
    layers.forEach((id) => {
      this.map.on("mouseenter", id, setPointer(true))
      this.map.on("mouseleave", id, setPointer(false))
    })
  },

  // A station's line badges focus their line on the map; the panel stays
  // open, with the picked badge marked.
  bindRouteBadges() {
    const element = this.panelElement()
    if (!element) return

    element.querySelectorAll("[data-focus-route]").forEach((badge) => {
      badge.addEventListener("click", (event) => {
        event.stopPropagation()
        const route = JSON.parse(badge.dataset.focusRoute)
        if (this.focusRoute(route)) {
          element.querySelectorAll("[data-focus-route]").forEach((other) =>
            other.setAttribute("aria-pressed", String(other === badge))
          )
        }
      })
    })
  },

  // Jumps to a station (one picked in the search, a stop on a service's run
  // or on a line's list) and opens its details.
  showStation({lng, lat, name, title}) {
    this.openFoundStation({lng, lat, name, title, fromPage: true}, {history: "push", move: true})
  },

  // Opens a station known only by where it is and what it is called, showing
  // that while it is looked for. `fromPage` says the name is the page's own,
  // not the address's, so it can be printed. With `move` the map goes to the
  // station; otherwise only a station out of sight moves it.
  async openFoundStation(wanted, {history, move, tab = null, train = null, focus = true}) {
    const {lng, lat, fromPage} = wanted
    const title = fromPage ? wanted.title || wanted.name : "Station"
    const loading = (body) =>
      `<div class="tm-detail-header">${this.titleHtml(title)}</div><div class="tm-detail-scroll">${body}</div>`

    this.showPanel(loading(`<p class="tm-detail-empty" role="status">Loading the station…</p>`), {
      marker: {lng, lat},
      fixed: true,
      focus,
    })
    const request = this.panelRequest
    this.current = {kind: "station", station: {lng, lat, name: wanted.name}, tab, train}
    this.setTitle(null)

    if (history === "push") this.writeAddress("push")
    if (move) {
      this.forgetView()
      this.centerOn([lng, lat], Math.max(this.map.getZoom(), 15))
    }
    const choices = this.viewChoices

    const {feature, failed} = await this.findStation(wanted)
    // Closed, or something else opened, while it was looked for.
    if (request !== this.panelRequest) return

    if (!feature) {
      const element = this.showPanel(
        `<div class="tm-detail-header">${this.titleHtml(title)}</div><div class="tm-detail-scroll">` +
          (failed
            ? `<div class="ui-notice" data-status="failure" role="alert"><span>Station failed to load.</span>` +
              `<button type="button" class="ui-button ui-button--quiet ui-button--small ui-notice-end" data-station-retry>Retry</button></div>`
            : `<p class="tm-detail-empty">No station found here.</p>`) +
          `</div>`,
        {marker: {lng, lat}, focus: false}
      )
      this.current = {kind: "station", station: {lng, lat, name: wanted.name}, tab, train}
      element.querySelector("[data-station-retry]")?.addEventListener("click", (event) => {
        event.stopPropagation()
        this.openFoundStation(wanted, {history: "replace", move: false, tab, train})
      })
      return
    }

    const [x, y] = feature.geometry.coordinates
    this.openStationPanel({lng: x, lat: y}, feature.properties, {history: "replace", tab, train, focus: false})
    // A view chosen meanwhile is left alone. Otherwise a page opened without a
    // view of its own goes to the station, and the rest see to it that its
    // marker shows: an interchange's can stand well away from the point that
    // was looked for.
    if (choices !== this.viewChoices) return
    if (!move && !this.loadedWithHash && !this.popped) this.centerOn([x, y], 15)
    else this.showInView({lng: x, lat: y})
  },

  // Moves the map to a point only where it can't be seen.
  showInView(lngLat) {
    if (this.map.getBounds().contains(lngLat)) this.revealPoint(lngLat)
    else this.centerOn([lngLat.lng, lngLat.lat], Math.max(this.map.getZoom(), 15))
  },

  // The station of that name at a point, from the stations of every agency
  // around it, hidden or not: its rail modes, and whatever else is switched
  // on, merged as the map merges them.
  async findStation({lng, lat, name, title}) {
    const [kx, ky] = kmScale(lat)
    const [dx, dy] = [FIND_STATION_KM / kx, FIND_STATION_KM / ky]
    const box = [lng - dx, lat - dy, lng + dx, lat + dy]
    const cells = cellsFor("stops", box, [box.slice(0, 2), box.slice(2)])

    const keys = this.feeds
      // Up to the box and not the point: an agency's area can end just short
      // of its last station.
      .filter(({bounds: [[w, s], [e, n]]}) => w <= box[2] && e >= box[0] && s <= box[3] && n >= box[1])
      .flatMap((feed) =>
        MODE_ORDER.filter((cat) => STATION_MODES.includes(cat) || this.enabled.has(cat))
          .filter((cat) => !feed.counts || (feed.counts[cat] || 0) > 0)
          .flatMap((cat) => cells.map((cell) => `${feed.id}:${cat}:stops:${cell}`))
      )

    const loads = await Promise.allSettled(keys.map((key) => this.loadFeed(key)))
    const data = new Map(keys.map((key, i) => [key, loads[i].value]))
    const stations = [...new Set([...this.mergedStops(keys, data).values()].flat())]
    const found = pickStation(stations, {lng, lat, name, title})
    return {feature: found?.feature, failed: loads.some((load) => load.status === "rejected")}
  },

  // Frames a line picked in the search, and opens its details once it is
  // drawn.
  showLine({bounds, ...line}) {
    this.closePanel()
    this.forgetView()
    this.current = {
      kind: "line",
      line: {category: line.category, agency: line.agency ?? "", name: line.name ?? "", color: line.color ?? ""},
    }
    this.writeAddress("push")
    this.pendingLine = {...line, choices: this.viewChoices, options: {history: "replace"}}
    this.keepView()
    this.map.fitBounds(bounds, {padding: this.mapPadding({opening: true}), duration: 0})
  },

  // A station's details: its departures, when it has any to show, and its
  // lines. The departure board runs until the panel closes. `train` is the
  // service of a departure whose run is open.
  openStationPanel(lngLat, props, {history = "push", tab = null, train = null, focus = true} = {}) {
    const ids = departureIds(props)
    const element = this.showPanel(this.stationPanelHtml(props, ids.length > 0, lngLat), {
      marker: lngLat,
      fixed: ids.length > 0,
      focus,
    })
    const name = props.name || "Stop"
    this.current = {
      kind: "station",
      station: {lng: lngLat.lng, lat: lngLat.lat, name},
      title: name,
      tab: null,
      train: ids.length > 0 ? train : null,
    }
    this.openStation = {
      lng: lngLat.lng,
      lat: lngLat.lat,
      name: props.name,
      names: listOf(props.names),
      ids,
      lines: listOf(props.lines).length,
    }
    this.setTitle(name)
    this.bindRouteBadges()
    this.bindStationTabs()
    // With departures, the photos have a tab of their own and wait for it.
    this.showNearbyPhotos(lngLat, {radius: 250, lazy: ids.length > 0})
    element.querySelector(`#station-tab-${tab}`)?.click()
    if (history) this.writeAddress(history)

    const panel = ids.length ? element.querySelector("[data-departures]") : null
    if (!panel) return

    this.departureBoard = new DepartureBoard(panel, ids, {
      onStation: (station) => this.showStation(station),
      // A service's run picks out its track; back on the board, it lets go.
      onService: (departure) => this.showService(departure),
    })
    this.departureBoard.start()
    if (this.current.train) {
      const focused = document.activeElement
      this.restoring = true
      this.departureBoard.openService({service: this.current.train})
      this.restoring = false
      // The run takes the focus to its way back; restored, it stays where
      // opening the panel left it.
      if (focused === document.body) document.activeElement.blur()
      else focused?.focus({preventScroll: true})
    }
  },

  // A departure's run opened (or, with null, closed): the address says so, and
  // the map frames its track or goes back to the view before it.
  showService(departure) {
    if (departure) {
      this.current.train = departure.service
      this.writeAddress("push")
      this.focusService(departure, {fit: this.restoring ? "if-outside" : "always"})
      return
    }

    this.current.train = null
    this.writeAddress("push")
    this.clearFocus()
    this.restoreView()
    // The board puts the focus on the departure; one it doesn't have yet
    // leaves it on the title.
    queueMicrotask(() => {
      if (document.activeElement === document.body) this.panelTitle()?.focus({preventScroll: true})
    })
  },

  // Departures, Lines and Photos are tabs; the arrow keys move between them
  // (DESIGN.md section 7.21). Each keeps its own place in the list.
  bindStationTabs() {
    const element = this.panelElement()
    const tabs = [...(element?.querySelectorAll("[role='tab']") || [])]
    const scroller = element?.querySelector(".tm-detail-scroll")
    const scrolled = new Map()

    const select = (tab) => {
      const before = tabs.find((other) => other.getAttribute("aria-selected") === "true")
      scrolled.set(before, scroller.scrollTop)
      tabs.forEach((other) => {
        const selected = other === tab
        other.setAttribute("aria-selected", String(selected))
        other.tabIndex = selected ? 0 : -1
        element.querySelector(`#${other.getAttribute("aria-controls")}`).hidden = !selected
      })
      scroller.scrollTop = scrolled.get(tab) || 0
      if (element.querySelector(`#${tab.getAttribute("aria-controls")} [data-photos]`)) this.nearbyPhotos?.start()
      this.current.tab = tab === tabs[0] ? null : tab.id.replace("station-tab-", "")
      this.writeAddress("replace")
    }

    tabs.forEach((tab, index) => {
      tab.addEventListener("click", (event) => {
        event.stopPropagation()
        select(tab)
      })
      tab.addEventListener("keydown", (event) => {
        const step = {ArrowRight: 1, ArrowLeft: -1}[event.key]
        if (!step) return
        event.preventDefault()
        const next = tabs[(index + step + tabs.length) % tabs.length]
        select(next)
        next.focus()
      })
    })
  },

  stationPanelHtml(props, withDepartures = false, lngLat = null) {
    const lines = listOf(props.lines)
    const fallback = this.stationFallbackCategory(props)
    const groups = this.stationModeGroups(lines, fallback)
    const lineTotal = groups.reduce((sum, group) => sum + group.lines.length, 0)
    const sep = `<span class="ui-sep">·</span>`

    const meta = groups.length
      ? `<div class="tm-detail-meta"><span>${lineTotal} ${lineTotal === 1 ? "line" : "lines"}` +
        `${sep}${groups.length} ${groups.length === 1 ? "mode" : "modes"}</span></div>`
      : ""

    const body = groups.length
      ? `<div class="tm-detail-body" data-station-lines>${groups
          .map((group) => {
            const operator = this.sharedOperator(group.lines)
            const operatorHtml = operator
              ? `<span class="tm-detail-operator ui-truncate" title="${this.escapeHtml(operator)}">` +
                `${this.escapeHtml(operator)}</span>`
              : ""
            return (
              `<section class="tm-detail-mode">` +
              `<header class="tm-detail-mode-head">` +
              `<span class="ui-label">${this.escapeHtml(group.label)}</span>` +
              operatorHtml +
              `<span class="tm-detail-count ui-mono">${group.lines.length}</span>` +
              `</header>` +
              `<div class="tm-detail-lines">${group.lines
                .map((line) => {
                  const mark =
                    this.swatchHtml(line.color) + `<span class="ui-truncate">${this.escapeHtml(line.label)}</span>`
                  // A line the map has no path for can't be picked.
                  if (!line.route) return `<span class="ui-chip">${mark}</span>`
                  return (
                    `<button type="button" class="ui-chip" aria-pressed="false"` +
                    ` data-focus-route="${this.escapeHtml(JSON.stringify(line.route))}"` +
                    ` title="Show the ${this.escapeHtml(line.label)} line on the map">${mark}</button>`
                  )
                })
                .join("")}</div>` +
              `</section>`
            )
          })
          .join("")}</div>`
      : `<p class="tm-detail-empty" data-station-lines>No lines listed for this stop.</p>`

    const header = `<div class="tm-detail-header">` + this.titleHtml(props.name || "Stop") + meta + `</div>`

    const name = props.name || "Stop"
    const photos = lngLat ? nearbyPhotosHtml(lngLat, this.photoSearchQuery(name, lngLat)) : ""

    if (!withDepartures) return `${header}<div class="tm-detail-scroll">${body}${photos}</div>`

    return (
      header +
      `<div class="ui-tabs tm-detail-tabs" role="tablist" aria-label="Station details">` +
      `<button type="button" class="ui-tab" role="tab" id="station-tab-departures" aria-selected="true"` +
      ` aria-controls="station-panel-departures">Departures</button>` +
      `<button type="button" class="ui-tab" role="tab" id="station-tab-lines" aria-selected="false" tabindex="-1"` +
      ` aria-controls="station-panel-lines">Lines <span class="ui-tab-count">${lineTotal}</span></button>` +
      (photos
        ? `<button type="button" class="ui-tab" role="tab" id="station-tab-photos" aria-selected="false" tabindex="-1"` +
          ` aria-controls="station-panel-photos">Photos</button>`
        : "") +
      `</div><div class="tm-detail-scroll">` +
      `<div class="tm-detail-body tm-departures-panel" role="tabpanel" id="station-panel-departures"` +
      ` aria-labelledby="station-tab-departures" data-departures></div>` +
      `<div role="tabpanel" id="station-panel-lines" aria-labelledby="station-tab-lines" hidden>${body}</div>` +
      (photos
        ? `<div role="tabpanel" id="station-panel-photos" aria-labelledby="station-tab-photos" hidden>${photos}</div>`
        : "") +
      `</div>`
    )
  },

  titleHtml(title, mark = "") {
    return `<h2 class="tm-detail-title" id="map-detail-title" tabindex="-1">${mark}<span>${this.escapeHtml(title)}</span></h2>`
  },

  // A colour from the data, shown as a swatch beside its name (DESIGN.md
  // section 3.6). It never colours text or chrome. The swatch is a short
  // stroke, the mark the menu's legend uses for a line or a mode.
  swatchHtml(color) {
    return `<span class="tm-swatch-line" style="--swatch: ${this.safeColor(color)}" aria-hidden="true"></span>`
  },

  // Moves the map to the visitor's location. The button says it is working while
  // the browser looks, and a failure says why rather than doing nothing.
  locateUser() {
    const button = document.getElementById("map-locate")

    if (!navigator.geolocation) {
      this.showMapNotice("This browser cannot share its location.")
      return
    }

    const settle = () => {
      if (!button) return
      button.disabled = false
      button.removeAttribute("aria-busy")
      button.setAttribute("aria-label", "Go to my location")
    }

    if (button) {
      button.disabled = true
      button.setAttribute("aria-busy", "true")
      button.setAttribute("aria-label", "Finding your location…")
    }

    navigator.geolocation.getCurrentPosition(
      ({coords}) => {
        settle()
        this.hideMapNotice()
        const lngLat = [coords.longitude, coords.latitude]

        this.forgetView()
        if (!this.userMarker) {
          const marker = document.createElement("div")
          marker.className = "user-location-dot"
          marker.setAttribute("aria-label", "Your location")
          this.userMarker = new maplibregl.Marker({element: marker}).setLngLat(lngLat).addTo(this.map)
        } else {
          this.userMarker.setLngLat(lngLat)
        }

        this.map.jumpTo({center: lngLat, zoom: Math.max(this.map.getZoom(), 13)})
      },
      (error) => {
        settle()
        const reason =
          error.code === error.PERMISSION_DENIED
            ? "Location is blocked for this site. Allow it in the browser's settings to use it."
            : error.code === error.TIMEOUT
              ? "Finding your location took too long."
              : "Your location could not be found."
        // Retrying cannot get past a block; only the browser's settings can.
        this.showMapNotice(reason, error.code === error.PERMISSION_DENIED ? null : () => this.locateUser())
      },
      {enableHighAccuracy: true, timeout: 10000, maximumAge: 60000}
    )
  },

  // Puts details in the panel: beside a wide map under the search box, along
  // the bottom of a phone's. `marker` rings a point on the map, `fixed` keeps
  // the panel one height whatever it holds, and `focus` takes the focus to its
  // title. Closing gives the focus back to where it was before.
  showPanel(html, {marker = null, fixed = false, focus = true} = {}) {
    const panel = this.el.querySelector("[data-map-detail]")
    const inside = panel.contains(document.activeElement)
    const lost = !panel.hidden && document.activeElement === document.body
    if (!inside && !lost) this.returnFocus = document.activeElement

    this.closePanel({keepOpen: true})
    panel.querySelector("[data-map-detail-body]").innerHTML = html
    panel.classList.toggle("tm-detail--fixed", fixed)
    panel.hidden = false

    if (marker) {
      const ring = document.createElement("div")
      ring.className = "tm-selected"
      this.selectedMarker = new maplibregl.Marker({element: ring}).setLngLat(marker).addTo(this.map)
    }

    // Focus that was in the panel would be lost with what it was on.
    const dropped = inside && !panel.contains(document.activeElement)
    if (focus || dropped) this.panelTitle()?.focus({preventScroll: true})
    return panel
  },

  // Lets go of what the panel shows: its timers, its ring and the line or run
  // picked out on the map.
  closePanel({keepOpen = false} = {}) {
    this.panelRequest = (this.panelRequest || 0) + 1
    this.departureBoard?.stop()
    this.departureBoard = null
    this.linePanel?.stop()
    this.linePanel = null
    this.nearbyPhotos?.stop()
    this.nearbyPhotos = null
    this.selectedMarker?.remove()
    this.selectedMarker = null
    this.pendingLine = null
    this.openStation = null
    this.current = null
    this.clearFocus()

    const panel = this.el.querySelector("[data-map-detail]")
    if (panel && !keepOpen) {
      panel.hidden = true
      panel.querySelector("[data-map-detail-body]").innerHTML = ""
      this.setTitle(null)
    }
  },

  // The visitor closes what is open: the address says so, the view a line or
  // a run had framed comes back, and so does the focus.
  dismiss() {
    const panel = this.panelElement()
    if (!panel && !this.current && !this.focus) return

    const inside = panel?.contains(document.activeElement) || document.activeElement === document.body
    this.closePanel()
    this.writeAddress("push")
    this.restoreView()
    if (inside) this.giveFocusBack()
  },

  giveFocusBack() {
    const before = this.returnFocus
    const target = before?.isConnected && before !== document.body ? before : this.map.getCanvas()
    target.focus({preventScroll: true})
  },

  panelElement() {
    return this.el.querySelector("[data-map-detail]:not([hidden])")
  },

  panelTitle() {
    return this.panelElement()?.querySelector(".tm-detail-title")
  },

  setTitle(name) {
    document.title = name ? `${name} · Transit Maps` : DEFAULT_TITLE
  },

  // -- the address ------------------------------------------------------------

  // Writes what is open into the address. A "push" adds a history entry, once
  // MapLibre has written the view to the one being left, so each keeps its
  // own. Nothing is written when the address already says so. LiveView's
  // history state goes over unchanged, so Back doesn't rebuild the page.
  writeAddress(mode) {
    const {kind, station, train, tab, line} = this.current || {}
    const open = kind === "station" ? {station, train, tab} : kind === "line" ? {line} : {}
    const search = addressSearch(location.search, open)
    if (search === queryString(new URLSearchParams(location.search))) return

    if (mode === "push" && !this.restoring) {
      this.map._hash?._updateHashUnthrottled()
      history.pushState(history.state, "", `${location.pathname}${search}${location.hash}`)
    } else {
      history.replaceState(history.state, "", `${location.pathname}${search}${location.hash}`)
    }
  },

  filtersIn(search) {
    const params = new URLSearchParams(search)
    return URL_STATE_KEYS.map((key) => `${key}=${params.get(key)}`).join("&")
  },

  // Opens or closes what the address now says, when the page loads and on
  // Back and Forward. The view comes with the address's #hash, so the map only
  // moves for something that would be out of sight.
  restoreAddress({popped = false} = {}) {
    const wanted = readAddress(location.search)
    this.popped = popped

    if (popped) {
      this.forgetView()
      // A line still waiting for its track belongs to the address just left:
      // the view about to come back may have it drawn.
      this.pendingLine = null
      // The view is set now, not at the hashchange that follows.
      this.map._hash?._onHashChange()
      const filters = this.filtersIn(location.search)
      if (filters !== this.filterQuery) {
        this.filterQuery = filters
        this.pushEvent("restore-filters", {query: location.search})
      }
    }

    this.restoring = true
    try {
      if (wanted.station) this.restoreStation(wanted, {focus: popped})
      else if (wanted.line) this.restoreLine(wanted.line, {focus: popped})
      else if (popped) this.restoreNothing()
    } finally {
      this.restoring = false
    }
  },

  restoreNothing() {
    const panel = this.panelElement()
    const inside = panel?.contains(document.activeElement) || document.activeElement === document.body
    // Also with no panel yet: a line picked in the search waits for its track.
    this.closePanel()
    if (panel && inside) this.giveFocusBack()
  },

  restoreStation({station, train, tab}, {focus}) {
    const current = this.current
    const same =
      current?.kind === "station" &&
      this.departureBoard &&
      current.station.name === station.name &&
      current.station.lat.toFixed(5) === station.lat.toFixed(5) &&
      current.station.lng.toFixed(5) === station.lng.toFixed(5)

    if (!same) {
      this.openFoundStation(station, {history: "replace", move: false, tab, train, focus})
      return
    }

    // The same station: only its run or its tab changes.
    const open = current.train && JSON.stringify(Object.values(current.train))
    if (train && open !== JSON.stringify(Object.values(train))) {
      if (this.departureBoard.serviceView) this.departureBoard.closeService(current.train)
      this.departureBoard.openService({service: train})
    } else if (!train && this.departureBoard.serviceView) {
      this.departureBoard.closeService(current.train)
    }
    this.panelElement().querySelector(`#station-tab-${tab || "departures"}`)?.click()
    this.showInView(station)
  },

  restoreLine(line, {focus}) {
    const current = this.current
    const keys = ["category", "agency", "name", "color"]
    const open = this.panelElement() && current?.kind === "line"
    if (open && keys.every((key) => current.line[key] === line[key])) return

    this.closePanel()
    // A page opened without a view of its own goes to the line.
    const fit = this.loadedWithHash || this.popped ? "if-outside" : "always"
    this.pendingLine = {...line, fromAddress: true, choices: this.viewChoices, options: {history: "replace", fit, focus}}
    // Opens it from what is loaded, or once the view is known not to have it.
    if (this.styleReady) this.syncLayers()
  },

  narrow() {
    return window.matchMedia("(max-width: 640px)").matches
  },

  escapeHtml(value) {
    return String(value ?? "").replace(/[&<>'"]/g, (char) =>
      ({"&": "&amp;", "<": "&lt;", ">": "&gt;", "'": "&#39;", '"': "&quot;"})[char]
    )
  },

  safeColor(value) {
    return /^#[0-9a-f]{6}$/i.test(value || "") ? value : "#6e6e73"
  },

  // A stop's single category when it only serves one mode, so fixture and
  // legacy lines that omit their own `category` still land in a named group.
  stationFallbackCategory(props) {
    const raw = props.categories
    const categories = typeof raw === "string" ? this.safeParse(raw, []) : raw || []
    return categories.length === 1 ? categories[0] : "other"
  },

  safeParse(value, fallback) {
    try {
      return JSON.parse(value)
    } catch (_error) {
      return fallback
    }
  },

  // Group a station's lines by transit mode (the way a passenger reads an
  // interchange), de-duplicating repeated lines and ordering modes by
  // STATION_MODE_ORDER, with each line sorted naturally within its mode.
  stationModeGroups(lines, fallbackCategory) {
    const groups = new Map()

    lines.forEach((line) => {
      const label = line.name || line.agency
      if (!label) return

      const category = line.category || fallbackCategory || "other"
      const agency = line.agency && line.agency !== label ? line.agency : null
      const group = groups.get(category) || {category, national: false, lines: [], seen: new Set()}

      if (group.seen.has(lineKey(line))) return
      group.seen.add(lineKey(line))
      group.national = group.national || this.isNationalRail(line.feed)
      const route = {category, agency: line.agency ?? null, name: line.name ?? null, color: line.color ?? null}
      group.lines.push({label, agency, color: line.color, route: line.drawn === false ? null : route})
      groups.set(category, group)
    })

    return [...groups.values()]
      .sort((a, b) => modeRank(a.category) - modeRank(b.category) || a.category.localeCompare(b.category))
      .map((group) => ({
        category: group.category,
        label: modeLabel(group.category, group.national),
        lines: group.lines.sort((a, b) =>
          a.label.localeCompare(b.label, undefined, {numeric: true, sensitivity: "base"})
        ),
      }))
  },

  // Whether a feed is the national rail feed, as data-feeds says.
  isNationalRail(feedId) {
    return this.feeds.some((feed) => feed.id === Number(feedId) && feed.national_rail)
  },

  // The operator to caption a mode group with — only when every line in the
  // group shares one, so the header stays quiet at mixed-operator stations. A
  // line named after its operator has none here: it says so itself.
  sharedOperator(lines) {
    const {agency} = lines[0]
    return lines.every((line) => line.agency === agency) ? agency : null
  },
}

export default TransitMap
