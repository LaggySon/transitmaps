import {expect, test} from "@playwright/test"
import {departuresFixture, mockTransitApis, openStableMap, setMapZoom} from "./support/map-fixtures.js"

test.beforeEach(async ({page}) => {
  await openStableMap(page)
})

test("opens and closes the filter menu", async ({page}) => {
  const button = page.locator("#map-menu-button")
  await expect(button).toHaveAttribute("aria-expanded", "false")

  await button.click()
  await expect(page.locator("#map-menu")).toBeVisible()
  await expect(button).toHaveAttribute("aria-expanded", "true")

  await page.keyboard.press("Escape")
  await expect(page.locator("#map-menu")).toHaveCount(0)

  // Clicking the map itself also dismisses it.
  await button.click()
  await page.locator("#transit-map canvas").click({position: {x: 700, y: 500}})
  await expect(page.locator("#map-menu")).toHaveCount(0)
})

test("counts the switches it changed, and Reset puts them back", async ({page}) => {
  const button = page.locator("#map-menu-button")
  await button.click()
  await page.locator("#layer-toggle-metro").click({force: true})
  await expect(button).toContainText("Filters · 1")
  await expect(page.locator("#filters-changes")).toContainText("1 change")

  await page.locator("#filters-reset").click()
  await expect(page.locator("#layer-toggle-metro")).toHaveAttribute("aria-checked", "true")
  await expect(button).not.toContainText("Filters ·")
  await expect(page.locator("#filters-reset")).toHaveCount(0)
  // The Reset row is gone, so the focus goes to the button that opened the menu.
  await expect(button).toBeFocused()
  await expect(page.locator("#map-menu")).toBeVisible()
})

test("toggles map details and transit layers", async ({page}) => {
  await page.locator("#map-menu-button").click()
  const labels = page.locator("#map-detail-labels")
  await expect(labels).toHaveAttribute("aria-checked", "true")
  await labels.click()
  await expect(labels).toHaveAttribute("aria-checked", "false")

  const metro = page.locator("#layer-toggle-metro")
  await expect(metro).toHaveAttribute("aria-checked", "true")
  await metro.click({force: true})
  await expect(metro).toHaveAttribute("aria-checked", "false")
})

// The notice goes with what it says, and its button had the focus.
test("the focus moves on when Show transit has done its work", async ({page}) => {
  await page.goto("/?visual_test=1&modes=")
  const show = page.locator("#nothing-shown-show")
  await expect(show).toBeVisible({timeout: 60_000})
  await show.focus()
  await page.keyboard.press("Enter")
  await expect(show).toHaveCount(0)
  await expect(page.locator("#map-menu-button")).toBeFocused()
})

test("toggles place categories without disturbing the map", async ({page}) => {
  await page.locator("#map-menu-button").click()

  const shopping = page.locator("#place-toggle-shopping")
  await expect(shopping).toHaveAttribute("aria-checked", "true")
  await shopping.click({force: true})
  await expect(shopping).toHaveAttribute("aria-checked", "false")

  // With one category off the group button offers "Show all", so it restores
  // the whole set. Forced, because relabelling the button changes its width
  // and that counts as the target moving under the cursor.
  await page.locator("#group-toggle-places").click({force: true})
  await expect(shopping).toHaveAttribute("aria-checked", "true")
  await expect(page.locator("#place-toggle-essentials")).toHaveAttribute("aria-checked", "true")

  // Now that everything is on it offers "Hide all" instead.
  await page.locator("#group-toggle-places").click({force: true})
  await expect(page.locator("#place-toggle-food")).toHaveAttribute("aria-checked", "false")

  // Switching places about must still let the map settle rather than leaving
  // it spinning on an unrenderable layer.
  await expect(page.locator("#transit-map[data-map-idle='true']")).toBeVisible()
})

test("custom zoom buttons update the live map zoom", async ({page}) => {
  const map = page.locator("#transit-map")
  const initialZoom = Number(await map.getAttribute("data-map-zoom"))
  await page.locator("#map-zoom-in").click()
  await expect.poll(async () => Number(await map.getAttribute("data-map-zoom"))).toBeGreaterThan(initialZoom)
  await page.locator("#map-zoom-out").click()
  await expect.poll(async () => Number(await map.getAttribute("data-map-zoom"))).toBeLessThan(initialZoom + 1)
})

// Transit data that lands before the basemap's tiles must still be drawn,
// without waiting for the visitor to move the map.
test("draws lines that arrive before the basemap tiles", async ({page}) => {
  await page.route(/\/tiles\/(?!styles)/, async (route) => {
    await new Promise((resolve) => setTimeout(resolve, 2500))
    await route.continue()
  })
  await mockTransitApis(page)
  await page.goto("/?visual_test=1")

  await expect(page.locator("#transit-map")).toHaveAttribute("data-transit-ready", "true", {timeout: 60_000})
  await expect.poll(async () => Number(await page.locator("#transit-map").getAttribute("data-drawn-lines"))).toBeGreaterThan(0)
})

// A station's panel opens on its departures, which refresh while it stays
// open, and keeps its lines a tab away.
test("shows a station's departures and lines", async ({page}) => {
  await setMapZoom(page, 14, [-0.1276, 51.5072])
  const canvas = page.locator("#transit-map canvas")
  const box = await canvas.boundingBox()
  await page.mouse.click(box.x + box.width / 2, box.y + box.height / 2)

  const departures = page.locator("#station-panel-departures")
  await expect(page.locator("#station-tab-departures")).toHaveAttribute("aria-selected", "true")
  await expect(departures.locator(".tm-departure")).toHaveCount(3)
  await expect(departures.locator(".tm-departure").nth(1)).toContainText("Exp.")
  await expect(departures.locator(".tm-departure[data-cancelled]")).toContainText("Cancelled")

  await page.locator("#station-tab-lines").click()
  await expect(page.locator("#station-panel-lines")).toBeVisible()
  await expect(departures).toBeHidden()

  await page.keyboard.press("Escape")
  await expect(page.locator("#station-panel-departures")).toHaveCount(0)
})

// A metro train leads with the wait; the live times say how old they are.
test("counts a turn-up train's minutes and the age of the live times", async ({page}) => {
  await page.route("**/api/departures?*", async (route) => {
    const board = departuresFixture()
    const line = {...board.departures[0].line, category: "metro"}
    const {now} = board
    board.departures = [
      {time: now + 200, scheduled: now + 80, delay: 120, status: "late", destination: "Ealing", platform: null, line, turn_up: true},
    ]
    await route.fulfill({json: board})
  })

  await setMapZoom(page, 14, [-0.1276, 51.5072])
  const box = await page.locator("#transit-map canvas").boundingBox()
  await page.mouse.click(box.x + box.width / 2, box.y + box.height / 2)

  const row = page.locator("#station-panel-departures .tm-departure")
  await expect(row.locator(".tm-departure-time")).toHaveText("3 min")
  await expect(row.locator(".tm-departure-status")).toHaveText("2 min late")

  const age = page.locator("#station-panel-departures .tm-departures-updated")
  await expect(age).toContainText(/Live times · updated \d+s ago/)
  const before = await age.textContent()
  await expect(age).not.toHaveText(before)
})

// Where a run's clocks change, a row says so, once; and a stop tapped on the
// map opens in the run, also when its stops are still loading.
test("names a run's time zones and opens a stop picked on the map", async ({page}) => {
  let release
  const held = new Promise((resolve) => (release = resolve))
  await page.route("**/api/service?*", async (route) => {
    await held
    const now = Math.floor(Date.now() / 1000)
    const call = (name, station, timezone, [lng, lat], time) => ({
      name, station, timezone, lng, lat, platform: null, arrival: time, departure: time,
      scheduled: time, time, delay: null, status: "scheduled", pickup: true, drop_off: true,
    })
    await route.fulfill({
      json: {
        line: departuresFixture().departures[0].line,
        destination: "Stratford International",
        timezone: "Europe/London",
        live: "live",
        updated_at: now,
        cancelled: false,
        calls: [
          call("London Central", 1, "Europe/London", [-0.1276, 51.5072], now + 240),
          call("Stratford International", 2, "Europe/Brussels", [0.0032, 51.5413], now + 840),
          call("Beyond", 3, "Europe/Paris", [0.129, 51.5681], now + 1200),
        ],
      },
    })
  })

  await setMapZoom(page, 14, [-0.1276, 51.5072])
  const canvas = page.locator("#transit-map canvas")
  const box = await canvas.boundingBox()
  await page.mouse.click(box.x + box.width / 2, box.y + box.height / 2)
  await page.locator("#station-panel-departures [data-service]").first().click()

  const map = page.locator("#transit-map")
  await expect(map).toHaveAttribute("data-focus-stops", "2")

  // The run is framed once the map has settled on it.
  const point = (lngLat) =>
    page.evaluate((lngLat) => {
      const {map} = Object.values(window.liveSocket.main.viewHooks).find((h) => h.map)
      if (map.isMoving() || !map.getLayer("focus-stops")) return null
      const at = map.project(lngLat)
      return map.queryRenderedFeatures([at.x, at.y], {layers: ["focus-stops"]}).length ? {x: at.x, y: at.y} : null
    }, lngLat)
  const tap = async (lngLat) => {
    await expect.poll(() => point(lngLat)).not.toBeNull()
    await canvas.click({position: await point(lngLat)})
  }

  await tap([0.0032, 51.5413])
  await expect(page.locator(".tm-service")).toHaveCount(0)
  release()

  const last = page.locator("[data-service-call='1']")
  await expect(last).toHaveAttribute("aria-expanded", "true")
  await expect(last).toBeFocused()

  const zones = page.locator(".tm-service .tm-departures-day")
  await expect(zones).toHaveText([/^London time \(.+\)$/, /^Brussels time from here \(.+\)$/])
  await expect(page.locator(".tm-service-title")).toContainText("Live times · updated")

  const first = page.locator("[data-service-call='0']")
  await expect(first).toHaveAttribute("aria-expanded", "false")
  await tap([-0.1276, 51.5072])
  await expect(first).toHaveAttribute("aria-expanded", "true")
  await expect(first).toBeFocused()
  await expect(map).toHaveAttribute("data-focus", "service")
  await expect(page.locator(".tm-service-destination")).toBeVisible()
})

// A name can run past the next station's marker, whose target is wider than
// it looks.
test("a tap on a station's name opens that station, not the one beside it", async ({page}) => {
  const opened = await page.evaluate(() => {
    const hook = Object.values(window.liveSocket.main.viewHooks).find((h) => h.map)
    const station = (name, lng) => ({
      layer: {id: ""},
      geometry: {type: "Point", coordinates: [lng, 51.5072]},
      properties: {name},
    })
    const names = []
    hook.openStationPanel = (_lngLat, {name}) => names.push(name)
    hook.map.queryRenderedFeatures = (area, {layers}) => {
      const point = typeof area[0] === "number"
      if (point && layers.some((id) => id.endsWith("-labels"))) return [station("Named", -0.13)]
      if (!point && layers.some((id) => id.endsWith("-stops"))) return [station("Beside", -0.1276)]
      return []
    }
    hook.handleMapClick({point: hook.map.project([-0.1276, 51.5072]), lngLat: {lng: -0.1276, lat: 51.5072}})
    return names
  })
  expect(opened).toEqual(["Named"])
})

// A station can be opened while an agency that stops there is still loading:
// its lines join the details as they arrive, on whichever tab is open.
test("an open station gains the lines that load after it", async ({page}) => {
  let release
  const held = new Promise((resolve) => (release = resolve))
  const nightLine = {name: "Night Line", agency: "Second Transit", category: "metro", color: "#5856D6"}
  await page.route(/\/api\/stops\.geojson\?.*feed=2/, async (route) => {
    await held
    const properties = {name: "London Central", station: true, categories: ["metro"], lines: [nightLine]}
    const geometry = {type: "Point", coordinates: [-0.1276, 51.5072]}
    await route.fulfill({json: {type: "FeatureCollection", features: [{type: "Feature", geometry, properties}]}})
  })
  await page.evaluate(() => {
    const hook = Object.values(window.liveSocket.main.viewHooks).find((h) => h.map)
    hook.feeds = [...hook.feeds, {...hook.feeds[0], id: 2}]
  })

  await setMapZoom(page, 14, [-0.1276, 51.5072])
  await expect
    .poll(() =>
      page.evaluate(() => {
        const {map} = Object.values(window.liveSocket.main.viewHooks).find((h) => h.map)
        const layers = map.getStyle().layers.map((layer) => layer.id).filter((id) => id.endsWith("-stops"))
        return map.queryRenderedFeatures({layers}).map((stop) => stop.properties.name)
      })
    )
    .toContain("London Central")
  const box = await page.locator("#transit-map canvas").boundingBox()
  await page.mouse.click(box.x + box.width / 2, box.y + box.height / 2)

  await page.locator("#station-tab-lines").click()
  const lines = page.locator("#station-panel-lines .ui-chip")
  await expect(lines).not.toHaveCount(0)
  await expect(lines.filter({hasText: "Night Line"})).toHaveCount(0)

  release()
  await expect(lines.filter({hasText: "Night Line"})).toHaveCount(1)
  await expect(page.locator("#station-tab-lines")).toHaveAttribute("aria-selected", "true")
})

// A departure opens to its whole run, and the map picks out the track it
// runs until the board comes back.
test("picks out a departure's run on the map", async ({page}) => {
  await setMapZoom(page, 14, [-0.1276, 51.5072])
  const canvas = page.locator("#transit-map canvas")
  const box = await canvas.boundingBox()
  await page.mouse.click(box.x + box.width / 2, box.y + box.height / 2)

  const map = page.locator("#transit-map")
  await page.locator("#station-panel-departures [data-service]").first().click()
  await expect(page.locator(".tm-service-destination")).toContainText("Stratford International")
  await expect(map).toHaveAttribute("data-focus", "service")
  // Its stations are marked along it.
  await expect(map).toHaveAttribute("data-focus-stops", "2")
  // The map's own markers under them step aside, and the rest fade.
  await expect(map).toHaveAttribute("data-focus-stations", "2")
  // And named beside it.
  await expect(map).toHaveAttribute("data-focus-labels", "2")

  await page.locator("[data-service-back]").click()
  await expect(map).toHaveAttribute("data-focus", "")
  await expect(map).toHaveAttribute("data-focus-stops", "0")
  await expect(map).toHaveAttribute("data-focus-stations", "0")
})

// A station's Photos tab shows pictures taken nearby, from Wikimedia
// Commons, once it is opened; a "too busy" answer is retried.
test("shows photos taken near a station", async ({page}) => {
  let requests = 0
  await page.route("https://commons.wikimedia.org/w/api.php?*", async (route) => {
    requests += 1
    const body =
      requests === 1
        ? {error: {code: "cirrussearch-too-busy-error", info: "Search is currently too busy."}}
        : {
            query: {
              pages: [
                {
                  pageid: 2,
                  title: "File:Far away.jpg",
                  coordinates: [{dist: 90}],
                  imageinfo: [{thumburl: "/images/logo.svg", descriptionurl: "https://commons.wikimedia.org/wiki/File:Far_away.jpg", mime: "image/jpeg"}],
                },
                {
                  pageid: 1,
                  title: "File:Station entrance.jpg",
                  coordinates: [{dist: 12}],
                  imageinfo: [{thumburl: "/images/logo.svg", descriptionurl: "https://commons.wikimedia.org/wiki/File:Station_entrance.jpg", mime: "image/jpeg"}],
                },
                {
                  pageid: 3,
                  title: "File:Line diagram.svg",
                  coordinates: [{dist: 5}],
                  imageinfo: [{thumburl: "/images/logo.svg", descriptionurl: "https://commons.wikimedia.org/wiki/File:Line_diagram.svg", mime: "image/svg+xml"}],
                },
              ],
            },
          }
    await route.fulfill({json: body, headers: {"access-control-allow-origin": "*"}})
  })

  await setMapZoom(page, 14, [-0.1276, 51.5072])
  const box = await page.locator("#transit-map canvas").boundingBox()
  await page.mouse.click(box.x + box.width / 2, box.y + box.height / 2)
  await expect(page.locator("#station-tab-photos")).toBeVisible()
  // Nothing is fetched until the tab is opened.
  expect(requests).toBe(0)

  await page.locator("#station-tab-photos").click()
  const photos = page.locator("#station-panel-photos .tm-photo")
  // Nearest first, and the diagram left out.
  await expect(photos).toHaveCount(2)
  await expect(photos.first()).toHaveAttribute("title", "Station entrance")
  expect(requests).toBe(2)

  await expect(page.locator("#photos-street-view")).toHaveAttribute("href", /map_action=pano/)
  await expect(page.locator("#photos-image-search")).toHaveAttribute("href", /tbm=isch&q=/)
})

// The map's own name layers, read from the map: "Station names" hides only
// the station names, and "Line names" only the line names.
const layerVisibility = (page, layer) =>
  page.evaluate((id) => {
    const hook = Object.values(window.liveSocket.main.viewHooks).find((h) => h.map)
    if (!hook.map.getLayer(id)) return null
    return hook.map.getLayoutProperty(id, "visibility") ?? "visible"
  }, layer)

test("station names and line names switch separately", async ({page}) => {
  await page.locator("#map-menu-button").click()
  await expect.poll(() => layerVisibility(page, "metro-station-labels")).toBe("visible")
  await expect.poll(() => layerVisibility(page, "metro-line-labels")).toBe("visible")

  await page.locator("#map-detail-labels").click()
  await expect.poll(() => layerVisibility(page, "metro-station-labels")).toBe("none")
  await expect.poll(() => layerVisibility(page, "metro-line-labels")).toBe("visible")

  await page.locator("#map-detail-labels").click()
  await page.locator("#map-detail-lines").click()
  await expect.poll(() => layerVisibility(page, "metro-station-labels")).toBe("visible")
  await expect.poll(() => layerVisibility(page, "metro-line-labels")).toBe("none")
})

// The basemap's style request fails: the map says so over itself, instead of
// "Loading map…" staying up for ever, and Retry asks for the style again.
test("a basemap that fails to load can be retried", async ({page}) => {
  let failing = true
  let release
  const held = new Promise((resolve) => (release = resolve))
  await page.route("**/tiles/styles/positron", async (route) => {
    if (failing) return route.fulfill({status: 500, body: "Unavailable"})
    await held
    await route.continue()
  })
  await page.reload()

  const notice = page.locator("[data-map-notice]")
  await expect(notice).toBeVisible({timeout: 30_000})
  await expect(notice.locator("[data-map-notice-text]")).toHaveText("The map failed to load.")
  await expect(page.locator(".map-loading")).toBeHidden()

  failing = false
  await notice.locator("[data-map-notice-retry]").click()
  await expect(notice).toBeHidden()
  await expect(page.locator(".map-loading")).toBeVisible()
  release()
  await expect(page.locator("#transit-map")).toHaveAttribute("data-map-ready", "true", {timeout: 60_000})
  await expect(page.locator("#transit-map")).toHaveAttribute("data-transit-ready", "true")
})

const inMap = (page, read, arg) =>
  page.evaluate(
    ([source, value]) => {
      const hook = Object.values(window.liveSocket.main.viewHooks).find((h) => h.map)
      return new Function("hook", "arg", `return (${source})(hook, arg)`)(hook, value)
    },
    [read.toString(), arg]
  )

// At King's Cross one Belgian line stood beside ten named after their
// operators, and its railway stood above them all.
test("names a mode's operator only when it runs every line", async ({page}) => {
  const operators = (lines) =>
    inMap(
      page,
      (hook, given) => {
        const lines = given.map(([name, agency]) => ({name, agency, category: "rail", color: "#1d4ed8"}))
        const panel = new DOMParser().parseFromString(hook.stationPanelHtml({name: "Central", lines}), "text/html")
        return [...panel.querySelectorAll(".tm-detail-operator")].map((element) => element.textContent)
      },
      lines
    )

  expect(await operators([["S1", "City Rail"], ["S2", "City Rail"]])).toEqual(["City Rail"])
  expect(await operators([["Lumo", "Lumo"], ["TRN", "NMBS/SNCB"], ["Thameslink", "Thameslink"]])).toEqual([])
  expect(await operators([["Lumo", "Lumo"]])).toEqual([])
})

test("the board says which agency's live times are missing", async ({page}) => {
  await page.route("**/api/departures?*", (route) =>
    route.fulfill({json: {...departuresFixture(), missing: ["Transport for London"]}})
  )
  await setMapZoom(page, 14, [-0.1276, 51.5072])
  const box = await page.locator("#transit-map canvas").boundingBox()
  await page.mouse.click(box.x + box.width / 2, box.y + box.height / 2)

  const board = page.locator("#station-panel-departures")
  await expect(board.locator(".ui-notice")).toHaveText("No live times from Transport for London right now.")
  await expect(board.locator(".tm-departures-updated")).toContainText("updated")
  await expect(board.locator(".tm-departures > li").first()).toContainText("Stratford International")
})

// The strip about a lost connection takes some of the map's room, and goes as
// the map is made.
test("the map fills its box after a slow connection", async ({page}) => {
  let connect
  const connected = new Promise((resolve) => (connect = resolve))
  let tries = 0
  await page.routeWebSocket(/\/live\/websocket/, async (socket) => {
    tries += 1
    if (tries === 1) return socket.close()
    await connected
    socket.connectToServer()
  })
  // What LiveView falls back on when the socket is slow.
  await page.route(/\/live\/longpoll/, async (route) => {
    await connected
    await route.continue()
  })
  await page.reload()
  await expect(page.locator("#connection-lost")).toBeVisible()

  connect()
  await expect(page.locator("#transit-map")).toHaveAttribute("data-map-ready", "true", {timeout: 60_000})
  await expect(page.locator("#connection-lost")).toBeHidden()
  const [map, box] = await inMap(page, (hook) => [hook.map.getCanvas().clientHeight, hook.el.clientHeight])
  expect(map).toBe(box)
})

// An error while the style is on its way isn't the end of it: once the style
// is there, nothing offers to load the map again over the one that works.
test("the notice about the basemap goes once the basemap is there", async ({page}) => {
  const release = {}
  const hold = async (name, pattern, pass) => {
    const held = new Promise((resolve) => (release[name] = resolve))
    await page.route(pattern, (route) => held.then(() => pass(route)))
  }
  await hold("style", "**/tiles/styles/positron", (route) => route.continue())
  await hold("lines", "**/api/*.geojson?*", (route) => route.fallback())
  await page.reload()

  const notice = page.locator("[data-map-notice]")
  await page.waitForFunction(() => Object.values(window.liveSocket?.main?.viewHooks || {}).some((h) => h.map))
  await inMap(page, (hook) => void hook.map.fire("error", {error: new Error("a passing failure")}))
  await expect(notice).toBeVisible()

  release.style()
  await expect.poll(() => inMap(page, (hook) => hook.styleReady)).toBe(true)
  await expect(notice).toBeHidden()

  release.lines()
  await expect(page.locator("#transit-map")).toHaveAttribute("data-transit-ready", "true", {timeout: 60_000})
})

// Pressing a credit must not fold it away from under the pointer; the first
// touch of the map does, and says so to screen readers.
test("the credits fold at the first touch of the map", async ({page}) => {
  await inMap(page, (hook) => clearTimeout(hook.creditsTimer))
  const credits = page.locator(".maplibregl-ctrl-attrib")
  await inMap(page, (hook) => {
    // As they are when the page opens, however long the map took to load.
    const element = hook.el.querySelector(".maplibregl-ctrl-attrib")
    element.classList.add("maplibregl-compact-show")
    element.open = true
    hook.el.removeEventListener("pointerdown", hook.foldCreditsHandler)
    hook.el.addEventListener("pointerdown", hook.foldCreditsHandler)
  })
  const link = credits.getByRole("link").first()
  await expect(link).toBeVisible()

  await link.dispatchEvent("pointerdown", {bubbles: true})
  await expect(link).toBeVisible()

  await page.locator("#transit-map canvas").dispatchEvent("pointerdown", {bubbles: true})
  await expect(link).toBeHidden()
  await expect(credits).not.toHaveAttribute("open")

  await credits.locator("summary").click()
  await expect(link).toBeVisible()
  await expect(credits).toHaveAttribute("open")
})

// Dark mode and back repaints the basemap's names, and leaves the lines' and
// the stations' as they were.
test("line and station names look the same after a change of theme", async ({page}) => {
  const names = () =>
    inMap(page, (hook) =>
      ["metro-line-labels", "metro-station-labels"].map((id) =>
        ["text-color", "text-halo-color", "text-halo-width"].map((property) => hook.map.getPaintProperty(id, property))
      )
    )
  const before = await names()

  await page.emulateMedia({colorScheme: "dark"})
  await expect.poll(names).not.toEqual(before)
  await page.emulateMedia({colorScheme: "light"})
  await expect.poll(names).toEqual(before)
})

// A station served by two modes is named once, by the mode that labels it.
test("a station served by two modes is named once", async ({page}) => {
  await page.route("**/api/stops.geojson?*", async (route) => {
    await route.fulfill({
      contentType: "application/json",
      body: JSON.stringify({
        type: "FeatureCollection",
        features: [
          {
            type: "Feature",
            geometry: {type: "Point", coordinates: [-0.1276, 51.5072]},
            properties: {
              name: "London Central",
              station: true,
              categories: ["metro", "rail"],
              lines: [
                {name: "Metro Line", agency: "Visual Transit", color: "#007AFF", category: "metro"},
                {name: "Rail Line", agency: "Visual Transit", color: "#5856D6", category: "rail"},
              ],
            },
          },
        ],
      }),
    })
  })
  await page.reload()
  await page.locator("#transit-map[data-map-idle='true']").waitFor()
  await setMapZoom(page, 14, [-0.1276, 51.5072])

  await expect
    .poll(() =>
      page.evaluate(() => {
        const hook = Object.values(window.liveSocket.main.viewHooks).find((h) => h.map)
        const layers = hook.map.getStyle().layers.map((layer) => layer.id).filter((id) => id.endsWith("-station-labels"))
        return hook.map
          .queryRenderedFeatures({layers})
          .filter((feature) => feature.properties.name === "London Central")
          .map((feature) => feature.layer.id)
      })
    )
    .toEqual(["metro-station-labels"])
})

// The search box works from the keyboard alone: "/" reaches it, the arrows
// point at a result and Enter takes it. Escape closes the results first, and
// leaves an open station alone.
test("finds a station without a mouse", async ({page}) => {
  await setMapZoom(page, 14, [-0.1276, 51.5072])
  const input = page.locator("#search-input")

  await page.keyboard.press("/")
  await expect(input).toBeFocused()
  await expect(input).toHaveAttribute("aria-expanded", "true")

  // In one piece, so only the whole word is searched for.
  await page.keyboard.insertText("euston")
  await expect(page.locator("#search-status")).toContainText("result")
  const first = page.locator("#search-options [role=option]").first()
  await expect(first).toHaveAttribute("id", /^result-station-/)
  await page.keyboard.press("ArrowDown")
  await expect(first).toHaveAttribute("aria-selected", "true")
  await expect(input).toHaveAttribute("aria-activedescendant", await first.getAttribute("id"))

  await page.keyboard.press("Enter")
  await expect(page.locator("#search-results")).toHaveCount(0)
  await expect(input).not.toBeFocused()
  const panel = page.locator("[data-map-detail]")
  await expect(panel).toBeVisible({timeout: 30_000})
  await expect(panel.locator(".tm-detail-title")).toBeFocused()

  await page.keyboard.press("/")
  await expect(page.locator("#search-results")).toBeVisible()
  await page.keyboard.press("Escape")
  await expect(page.locator("#search-results")).toHaveCount(0)
  await expect(input).toBeFocused()
  await expect(input).toHaveValue("euston")
  await expect(panel).toBeVisible()

  // Enter straight after typing, before the list has arrived, takes the first
  // result, and the results stay closed.
  await input.fill("paddington")
  await page.keyboard.press("Enter")
  await expect(panel).toContainText("Paddington", {timeout: 30_000})
  await expect(input).not.toBeFocused()
  await expect(page.locator("#search-results")).toHaveCount(0)
})

// Nothing is downloaded by picking an agency: a dialog asks first, and
// closing it gives focus back.
test("returns focus when the add dialog is cancelled", async ({page}) => {
  const input = page.locator("#search-input")
  await page.locator("#map-menu-button").click()
  await page.locator("#packages-toggle").click()
  const add = page.locator("#add-package-southern-california")
  await add.click()

  const dialog = page.locator("#add-dialog")
  await expect(dialog).toBeVisible()
  await expect(page.locator("#add-cancel")).toBeFocused()
  await page.keyboard.press("Escape")
  await expect(dialog).toHaveCount(0)
  await expect(add).toBeFocused()
  await expect(page.locator("#map-menu")).toBeVisible()

  // From the search, focus goes back to the box.
  await input.fill("southern california")
  await page.locator("#result-package-southern-california").click()
  await expect(dialog).toBeVisible()
  await page.locator("#add-cancel").click()
  await expect(dialog).toHaveCount(0)
  await expect(input).toBeFocused()
})

const panel = (page) => page.locator("[data-map-detail]")

// Clicks the middle of the map, on the station the fixtures put there.
const openCentralStation = async (page, zoom = 14) => {
  await setMapZoom(page, zoom, [-0.1276, 51.5072])
  const canvas = page.locator("#transit-map canvas")
  const box = await canvas.boundingBox()
  await page.mouse.click(box.x + box.width / 2, box.y + box.height / 2)
  await expect(panel(page).locator(".tm-departure")).toHaveCount(3)
}

const view = (page) =>
  inMap(page, (hook) => ({lng: hook.map.getCenter().lng, lat: hook.map.getCenter().lat, zoom: hook.map.getZoom()}))

const expectView = async (page, wanted) => {
  await expect.poll(async () => Math.abs((await view(page)).zoom - wanted.zoom)).toBeLessThan(0.02)
  const now = await view(page)
  expect(Math.abs(now.lng - wanted.lng)).toBeLessThan(0.001)
  expect(Math.abs(now.lat - wanted.lat)).toBeLessThan(0.001)
}

for (const [width, height] of [[1280, 800], [390, 844]]) {
  test(`the panel keeps its box and its header at ${width}x${height}`, async ({page}) => {
    await page.setViewportSize({width, height})
    let release
    const held = new Promise((resolve) => (release = resolve))
    await page.route("**/api/departures?*", async (route) => {
      await held
      const board = departuresFixture()
      board.departures = Array.from({length: 30}, (_, i) => ({...board.departures[1], destination: `Town ${i}`}))
      await route.fulfill({json: board})
    })
    await setMapZoom(page, 14, [-0.1276, 51.5072])
    const box = await page.locator("#transit-map canvas").boundingBox()
    await page.mouse.click(box.x + box.width / 2, box.y + box.height / 2)

    await expect(panel(page)).toContainText("Loading departures…")
    const loading = await panel(page).boundingBox()
    release()
    await expect(panel(page).locator(".tm-departure")).toHaveCount(30)
    expect(await panel(page).boundingBox()).toEqual(loading)
    for (const tab of ["lines", "photos", "departures"]) {
      await page.locator(`#station-tab-${tab}`).click()
      expect(await panel(page).boundingBox()).toEqual(loading)
    }

    const title = panel(page).locator(".tm-detail-title")
    const before = await title.boundingBox()
    await panel(page).locator(".tm-detail-scroll").evaluate((el) => (el.scrollTop = el.scrollHeight))
    await expect(panel(page).locator(".tm-departures-more")).toBeInViewport()
    expect(await title.boundingBox()).toEqual(before)
    await expect(title).toBeInViewport()
    await expect(page.locator("[data-map-detail-close]")).toBeInViewport()
  })
}

test("rings a searched station in the part of a phone's map left free", async ({page}) => {
  await page.setViewportSize({width: 390, height: 844})
  await inMap(page, (hook) => void hook.showStation({lng: -0.1276, lat: 51.5072, name: "London Central"}))
  await expect(panel(page).locator(".tm-departure")).toHaveCount(3)

  const ring = await page.locator(".tm-selected").boundingBox()
  const sheet = await panel(page).boundingBox()
  const search = await page.locator(".tm-side-bar").boundingBox()
  expect(ring.y + ring.height / 2).toBeGreaterThan(search.y + search.height)
  expect(ring.y + ring.height / 2).toBeLessThan(sheet.y)
  expect(Math.abs(ring.x + ring.width / 2 - 195)).toBeLessThan(2)
})

test("moves a station opened under the panel clear of it", async ({page}) => {
  await openCentralStation(page)
  await page.keyboard.press("Escape")
  await setMapZoom(page, 14, [-0.1076, 51.5072])
  const at = await inMap(page, (hook) => hook.map.project([-0.1276, 51.5072]))
  const box = await page.locator("#transit-map canvas").boundingBox()
  await page.mouse.click(box.x + at.x, box.y + at.y)
  await expect(panel(page)).toBeVisible()

  const ring = await page.locator(".tm-selected").boundingBox()
  const sheet = await panel(page).boundingBox()
  expect(Math.abs(ring.x + ring.width / 2 - (sheet.x + sheet.width + 40))).toBeLessThan(3)
})

test("Back and Forward step through a station and a train", async ({page}) => {
  await openCentralStation(page)
  await expect(page).toHaveURL(/station=51\.50720,-0\.12760,London\+Central/)
  await expect(page).toHaveTitle("London Central · Transit Maps")
  const station = await view(page)

  await panel(page).locator("[data-service]").first().click()
  await expect(page.locator(".tm-service-destination")).toBeVisible()
  await expect(page).toHaveURL(/train=1~T1~2026-03-02~1~\d+/)

  await page.goBack()
  await expect(panel(page).locator(".tm-departure")).toHaveCount(3)
  await expect(page.locator(".tm-service-destination")).toHaveCount(0)
  await expect(page.locator("#transit-map")).toHaveAttribute("data-focus", "")
  await expectView(page, station)

  await page.goBack()
  await expect(panel(page)).toBeHidden()
  await expect(page).not.toHaveURL(/station=/)
  await expect(page).toHaveTitle("Transit Maps · Explore public transport")

  await page.goForward()
  await expect(panel(page).locator(".tm-departure")).toHaveCount(3)
  await expect(page).toHaveURL(/station=/)
  await expect(page).not.toHaveURL(/train=/)
  // The page was not rebuilt on the way.
  await expect(page.locator("#transit-map")).toHaveAttribute("data-map-ready", "true")
})

test("a reload shows an open train again", async ({page}) => {
  await openCentralStation(page)
  await panel(page).locator("[data-service]").first().click()
  await expect(page.locator(".tm-service-destination")).toBeVisible()

  await page.reload()
  await expect(page.locator(".tm-service-destination")).toContainText("Stratford International")
  await expect(page.locator("#transit-map")).toHaveAttribute("data-focus", "service")
  await expect(page).toHaveURL(/train=/)

  await page.locator("[data-service-back]").click()
  await expect(panel(page).locator(".tm-departure")).toHaveCount(3)
  await expect(page).not.toHaveURL(/train=/)
})

// A city is somewhere else: the station left behind closes, and Back opens it
// again where it was.
test("a city picked in the search closes the station that was open", async ({page}) => {
  await openCentralStation(page)
  const before = await view(page)
  await page.locator("#search-input").fill("reykjavik")
  await page.locator("#search-options [id^=result-city]").first().click()
  await expect(panel(page)).toBeHidden()
  await expect(page).not.toHaveURL(/station=/)
  expect((await view(page)).lat).toBeGreaterThan(60)

  await page.goBack()
  await expect(panel(page).locator(".tm-departure")).toHaveCount(3)
  await expectView(page, before)
})

// An agency's area is where most of its stations and its lines are, and those
// are drawn a little simplified: the last station can lie just outside.
test("opens a station just past the edge of its agency's area", async ({page}) => {
  await inMap(page, (hook) => {
    hook.feeds = hook.feeds.map((feed) => ({...feed, bounds: [[-8.8, 49.7], [-0.1286, 59.2]]}))
    hook.showStation({lng: -0.1276, lat: 51.5072, name: "London Central"})
  })
  await expect(panel(page).locator(".tm-departure")).toHaveCount(3)
})

const RAIL_LINE = {category: "rail", agency: "Visual Transit", name: "Rail Line", color: "#5856D6"}

// A line picked in the search opens once its track is drawn. Going back
// before that lets go of it, and going forward opens it after all.
test("Back lets go of a searched line that isn't drawn yet", async ({page}) => {
  let release
  const held = new Promise((resolve) => (release = resolve))
  await page.route("**/api/routes.geojson?*", async (route) => {
    await held
    await route.fallback()
  })
  await inMap(page, (hook, line) => void hook.showLine({...line, bounds: [[-3.4, 53.2], [-3.1, 53.4]]}), RAIL_LINE)
  await expect(page).toHaveURL(/line=rail/)

  await page.goBack()
  await expect(page).not.toHaveURL(/line=/)
  await page.goForward()
  await expect(page).toHaveURL(/line=rail/)
  await expect(panel(page)).toBeHidden()
  release()
  await expect(panel(page).locator(".tm-detail-title")).toContainText("Rail Line")
})

// A line named by the address and out of sight is asked of the server; the
// answer to an address already left changes nothing.
test("a line found after going back stays closed", async ({page}) => {
  await inMap(page, (hook) => {
    const push = hook.pushEvent
    hook.pushEvent = function (event, payload, reply) {
      if (event === "line-bounds") window.foundLine = () => reply({bounds: [[-0.5, 51.4], [0.1, 51.6]]})
      else push.call(this, event, payload, reply)
    }
    const elsewhere = "&line=rail~Visual+Transit~Another+Line~%23123456"
    history.pushState(history.state, "", location.search + elsewhere + location.hash)
    history.pushState(history.state, "", location.search.replace(elsewhere, "") + location.hash)
  })
  const start = page.url()

  await page.goBack()
  await page.waitForFunction(() => window.foundLine)
  await page.goForward()
  await expect(page).toHaveURL(start)
  await page.evaluate(() => window.foundLine())
  await expect(page).toHaveURL(start)
  await expect(panel(page)).toBeHidden()
})

// What a line's panel is about has to be on the map: switched off, it closes,
// and the address no longer names it.
test("a line closes when its mode is switched off", async ({page}) => {
  await inMap(page, (hook, line) => void hook.showLine({...line, bounds: [[-0.5, 51.4], [0.1, 51.6]]}), RAIL_LINE)
  await expect(panel(page).locator(".tm-detail-title")).toContainText("Rail Line")
  const framed = await view(page)
  await page.locator("#map-menu-button").click()
  await page.locator("#layer-toggle-metro").click({force: true})
  await expect(page).toHaveURL(/line=rail/)
  await page.locator("#layer-toggle-rail").click({force: true})
  await expect(page).not.toHaveURL(/line=/)
  await page.keyboard.press("Escape")
  await expect(page.locator("#map-menu")).toHaveCount(0)
  await expect(panel(page)).toBeHidden()
  await expectView(page, framed)

  // A station that had picked it out stays open, and lets go of it.
  await inMap(page, (hook) => void hook.showStation({lng: -0.1276, lat: 51.5072, name: "London Central"}))
  await expect(panel(page).locator(".tm-departure")).toHaveCount(3)
  await page.locator("#station-tab-lines").click()
  await panel(page).locator("[data-focus-route]", {hasText: "Ferry Line"}).click()
  await expect(page.locator("#transit-map")).toHaveAttribute("data-focus", "line")
  await page.locator("#map-menu-button").click()
  await page.locator("#layer-toggle-ferry").click({force: true})
  await expect(page.locator("#transit-map")).toHaveAttribute("data-focus", "")
  await page.keyboard.press("Escape")
  await expect(panel(page)).toBeVisible()
  await expect(panel(page).locator("[data-focus-route][aria-pressed='true']")).toHaveCount(0)
})

// What a hidden agency had loaded is let go of. Shown again, it loads again
// where the map is, without waiting for it to move.
test("an agency shown again is back on the map", async ({page}) => {
  const drawn = async () => Number(await page.locator("#transit-map").getAttribute("data-drawn-lines"))
  const before = await drawn()
  await page.locator("#map-menu-button").click()
  const toggle = page.locator("[id^=agency-toggle-]").first()
  await toggle.click({force: true})
  await expect.poll(drawn).toBeLessThan(before)
  await expect(page.locator("#transit-map")).toHaveAttribute("data-map-idle", "true")
  await toggle.click({force: true})
  await expect.poll(drawn).toBe(before)
})

// A run frames its track, but not over a view the visitor chose while it was
// still loading.
test("a track that comes late leaves the view alone", async ({page}) => {
  let release
  const held = new Promise((resolve) => (release = resolve))
  await page.route("**/api/service/path?*", async (route) => {
    await held
    await route.fallback()
  })
  await openCentralStation(page)
  await panel(page).locator("[data-service]").first().click()
  await expect(page.locator(".tm-service-destination")).toBeVisible()
  await page.locator("#map-zoom-in").click()
  const chosen = await view(page)
  release()
  await expect(page.locator("#transit-map")).toHaveAttribute("data-focus", "service")
  await expectView(page, chosen)
})

// Close up, an interchange's marker can be a street away from the stop the
// search knows.
test("a searched station's ring is in view close up", async ({page}) => {
  await setMapZoom(page, 19, [-0.1276, 51.5072])
  await inMap(page, (hook) => void hook.showStation({lng: -0.1236, lat: 51.5072, name: "London Central"}))
  await expect(panel(page).locator(".tm-departure")).toHaveCount(3)
  const ring = await page.locator(".tm-selected").boundingBox()
  const sheet = await panel(page).boundingBox()
  expect(ring.x).toBeGreaterThan(sheet.x + sheet.width)
  expect(ring.x + ring.width).toBeLessThan(1280)
  expect((await view(page)).zoom).toBeCloseTo(19, 1)
})

// Dozens of lines under one finger, from an agency that doesn't say its name:
// they scroll by themselves, and the chosen one's stops keep their room.
test("lists a line's stops beside dozens of others", async ({page}) => {
  await page.setViewportSize({width: 390, height: 844})
  await page.route("**/api/routes.geojson?*", async (route) => {
    const category = new URL(route.request().url()).searchParams.get("cats")
    const features = Array.from({length: category === "metro" ? 40 : 0}, (_, i) => ({
      type: "Feature",
      geometry: {type: "LineString", coordinates: [[-0.3019, 51.5154], [-0.1276, 51.5072], [0.0032, 51.5413]]},
      properties: {name: `Branch ${i + 1}`, agency: null, color: "#00782A", category, long_name: null},
    }))
    await route.fulfill({json: {type: "FeatureCollection", features}})
  })
  await page.route("**/api/stops.geojson?*", (route) => route.fulfill({json: {type: "FeatureCollection", features: []}}))
  await page.reload()
  await page.locator("#transit-map[data-map-idle='true']").waitFor()
  await setMapZoom(page, 12, [-0.1276, 51.5072])
  const box = await page.locator("#transit-map canvas").boundingBox()
  await page.mouse.click(box.x + box.width / 2, box.y + box.height / 2)

  const chips = panel(page).locator(".tm-detail-chips")
  await expect(chips.locator(".ui-chip")).toHaveCount(40)
  await expect(panel(page).locator(".tm-line-ends")).toBeInViewport()
  await expect(panel(page).locator(".tm-stop-row").last()).toBeInViewport({ratio: 1})
  expect(await chips.evaluate((el) => el.scrollHeight > el.clientHeight)).toBe(true)
  await chips.locator(".ui-chip").last().click()
  await expect(panel(page).locator(".tm-detail-title")).toHaveText("Branch 1")
  await expect(chips.locator(".ui-chip[aria-pressed='true']")).toBeInViewport()
})

// The page is left while a station is still looked for: nothing opens on what
// is no longer there.
test("a map that is gone opens nothing", async ({page}) => {
  const opened = await inMap(page, async (hook) => {
    const wanted = {lng: -0.1276, lat: 51.5072, name: "London Central"}
    hook.showStation(wanted)
    const looked = hook.findStation(wanted)
    hook.destroyed()
    await looked
    await new Promise((resolve) => setTimeout(resolve, 100))
    return Boolean(hook.departureBoard)
  })
  expect(opened).toBe(false)
})

test("closing a train returns to the view before it", async ({page}) => {
  await openCentralStation(page)
  const before = await view(page)
  await panel(page).locator("[data-service]").first().click()
  await expect(page.locator("#transit-map")).toHaveAttribute("data-focus", "service")
  await expect.poll(async () => (await view(page)).zoom).not.toBe(before.zoom)

  await page.locator("[data-service-back]").click()
  await expectView(page, before)

  // A view the visitor chose meanwhile stays.
  await panel(page).locator("[data-service]").first().click()
  await expect(page.locator("#transit-map")).toHaveAttribute("data-focus", "service")
  await page.locator("#map-zoom-in").click()
  const chosen = await view(page)
  await page.locator("[data-service-back]").click()
  await expectView(page, chosen)
})

test("focus goes to the panel's title and back, one Esc a layer", async ({page}) => {
  const canvas = page.locator("#transit-map canvas")
  await openCentralStation(page)
  await expect(panel(page).locator(".tm-detail-title")).toBeFocused()

  await panel(page).locator("[data-service]").first().click()
  await expect(page.locator("[data-service-back]")).toBeFocused()
  await page.locator("#map-menu-button").focus()
  await page.keyboard.press("Enter")
  await expect(page.locator("#map-menu")).toBeVisible()

  await page.keyboard.press("Escape")
  await expect(page.locator("#map-menu")).toHaveCount(0)
  await expect(page.locator("#map-menu-button")).toBeFocused()
  await expect(page.locator(".tm-service-destination")).toBeVisible()

  await page.keyboard.press("Escape")
  await expect(page.locator(".tm-service-destination")).toHaveCount(0)
  await expect(panel(page)).toBeVisible()

  await page.keyboard.press("Escape")
  await expect(panel(page)).toBeHidden()

  await openCentralStation(page)
  await page.locator("[data-map-detail-close]").click()
  await expect(canvas).toBeFocused()
})

// Two agencies' lines on the same track: each is a chip, and the panel says
// where the chosen one goes.
test("chooses among the lines at one spot, and among a line's routes", async ({page}) => {
  await page.route("**/api/routes.geojson?*", async (route) => {
    const category = new URL(route.request().url()).searchParams.get("cats")
    const line = (name, color) => ({
      type: "Feature",
      geometry: {type: "LineString", coordinates: [[-0.3019, 51.5154], [-0.1276, 51.5072], [0.0032, 51.5413]]},
      properties: {name, agency: "Visual Transit", color, category, long_name: null},
    })
    const features = category === "metro" ? [line("Circle", "#FFD300"), line("District", "#00782A")] : []
    await route.fulfill({json: {type: "FeatureCollection", features}})
  })
  await page.route("**/api/stops.geojson?*", (route) => route.fulfill({json: {type: "FeatureCollection", features: []}}))
  await page.reload()
  await page.locator("#transit-map[data-map-idle='true']").waitFor()
  await setMapZoom(page, 14, [-0.1276, 51.5072])
  const before = await view(page)
  const box = await page.locator("#transit-map canvas").boundingBox()
  await page.mouse.click(box.x + box.width / 2, box.y + box.height / 2)

  const chips = panel(page).locator(".tm-detail-chips .ui-chip")
  await expect(chips).toHaveCount(2)
  await chips.filter({hasText: "District"}).click()
  await expect(panel(page).locator(".tm-detail-title")).toHaveText("District")
  await expect(panel(page).locator(".ui-chip[aria-pressed='true']")).toContainText("District")
  await expect(panel(page).locator(".ui-chip[aria-pressed='true']")).toBeFocused()
  // Under the pointer the pressed chip keeps a label that can be read.
  await panel(page).locator(".ui-chip[aria-pressed='true']").hover()
  const readable = await panel(page)
    .locator(".ui-chip[aria-pressed='true']")
    .evaluate((chip) => getComputedStyle(chip).color !== getComputedStyle(chip).backgroundColor)
  expect(readable).toBe(true)
  await expect(page).toHaveURL(/line=metro~Visual\+Transit~District~%2300782A/)

  await expect(panel(page).locator(".tm-line-ends")).toContainText("Heathrow – Stratford International")
  await expect(panel(page).locator(".tm-line-count")).toHaveText("3 stops")
  await panel(page).locator("[data-line-route]").selectOption({label: "Heathrow – Alexandra Palace via Camden"})
  await expect(panel(page).locator(".tm-line-ends")).toContainText("Heathrow – Alexandra Palace")
  await expect(panel(page).locator(".tm-stop-row")).toHaveText(["Heathrow", "Alexandra Palace"])

  await page.keyboard.press("Escape")
  await expectView(page, before)
  await page.goBack()
  await expect(panel(page).locator(".tm-detail-title")).toHaveText("District")

  await panel(page).locator(".tm-stop-row", {hasText: "Heathrow"}).click()
  await expect(panel(page).locator(".tm-detail-title")).toHaveText("Heathrow")
  await expect(panel(page)).toContainText("No station found here.")
})

test("a place names its nearest station", async ({page}) => {
  await openCentralStation(page, 14)
  await page.keyboard.press("Escape")
  await inMap(page, (hook) => void hook.openPlacePanel({lng: -0.1276, lat: 51.5094}, {name: "A Gallery", class: "art_gallery"}))
  const row = panel(page).locator("[data-nearest-station]")
  await expect(row).toContainText("London Central")
  await expect(row).toContainText("240 m")
  await expect(page).not.toHaveURL(/station=/)

  await row.click()
  await expect(panel(page).locator(".tm-detail-title")).toHaveText("London Central")

  await inMap(page, (hook) => void hook.openPlacePanel({lng: -0.1276, lat: 51.53}, {name: "Far off", class: "art_gallery"}))
  await expect(panel(page).locator("[data-nearest-station]")).toHaveCount(0)
})
