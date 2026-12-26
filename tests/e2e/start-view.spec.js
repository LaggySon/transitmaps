import {expect, test} from "@playwright/test"
import {mockTransitApis, openStableMap, setMapZoom} from "./support/map-fixtures.js"

// The map zooms in on its centre, and MapLibre then writes that centre into
// the address as "#map=zoom/lat/lng", so the address says where the map opened.
const centreAfterZoomingIn = async (page) => {
  await page.locator("#transit-map[data-map-ready='true']").waitFor()
  await page.locator("#map-zoom-in").click()
  await page.waitForFunction(() => location.hash.startsWith("#map="))
  const [, lat, lng] = new URL(page.url()).hash.slice("#map=".length).split("/").map(Number)
  return {lat, lng}
}

const openFirstVisit = async (page) => {
  await mockTransitApis(page)
  await page.goto("/")
}

test.describe("a first visit from New York", () => {
  test.use({timezoneId: "America/New_York"})

  test("opens on the north-east of the United States", async ({page}) => {
    await openFirstVisit(page)
    const {lat, lng} = await centreAfterZoomingIn(page)

    expect(lat).toBeGreaterThan(38.7)
    expect(lat).toBeLessThan(42.7)
    expect(lng).toBeGreaterThan(-77.5)
    expect(lng).toBeLessThan(-70.5)
  })
})

test.describe("a first visit from Paris", () => {
  test.use({timezoneId: "Europe/Paris"})

  test("opens on France", async ({page}) => {
    await openFirstVisit(page)
    const {lat, lng} = await centreAfterZoomingIn(page)

    expect(lat).toBeGreaterThan(42.7)
    expect(lat).toBeLessThan(50.9)
    expect(lng).toBeGreaterThan(-2.2)
    expect(lng).toBeLessThan(7.6)
  })
})

test.describe("a first visit from a zone without a box", () => {
  test.use({timezoneId: "Europe/London"})

  test("opens on the default view of Britain", async ({page}) => {
    await openFirstVisit(page)
    const {lat, lng} = await centreAfterZoomingIn(page)

    expect(lat).toBeCloseTo(53.8, 1)
    expect(lng).toBeCloseTo(-2.0, 1)
  })
})

test.describe("coming back", () => {
  test.use({timezoneId: "America/New_York"})

  test("opens where the visitor left the map, not at their country", async ({page}) => {
    await openFirstVisit(page)
    await setMapZoom(page, 9, [2.35, 48.85])
    // The view is kept on the move's end, at most once a second.
    await page.waitForFunction(() => localStorage.getItem("transitmaps:view") !== null)

    await page.goto("/")
    const {lat, lng} = await centreAfterZoomingIn(page)

    expect(lat).toBeCloseTo(48.85, 1)
    expect(lng).toBeCloseTo(2.35, 1)
  })

  // A link takes the map elsewhere, and so does a train's run: neither is a
  // place the visitor went to.
  test("opens there also after a look at a station from a link", async ({page}) => {
    await openFirstVisit(page)
    await setMapZoom(page, 9, [2.35, 48.85])
    await page.waitForFunction(() => localStorage.getItem("transitmaps:view") !== null)
    const kept = await page.evaluate(() => localStorage.getItem("transitmaps:view"))

    await page.goto("/?station=51.50720,-0.12760,London+Central")
    const panel = page.locator("[data-map-detail]")
    await panel.locator("[data-service]").first().click()
    await expect(page.locator("#transit-map")).toHaveAttribute("data-focus", "service")
    // Longer than views wait to be kept.
    await page.waitForTimeout(1200)
    expect(await page.evaluate(() => localStorage.getItem("transitmaps:view"))).toBe(kept)

    await page.locator("#map-zoom-out").click()
    await page.waitForFunction((kept) => localStorage.getItem("transitmaps:view") !== kept, kept)
  })
})

test("an address that names a view wins over the last view", async ({page}) => {
  await mockTransitApis(page)
  await page.goto("/#map=14/51.5/-0.12")
  await page.locator("#transit-map[data-map-ready='true']").waitFor()

  await expect(page).toHaveURL(/#map=14(\.0+)?\/51\.5(0+)?\/-0\.12(0+)?$/)
})

test("skip to the map keeps the address and focuses the map", async ({page}) => {
  await mockTransitApis(page)
  await page.goto("/#map=14/51.5/-0.12")
  await page.locator("#transit-map[data-map-idle='true']").waitFor()
  const before = page.url()

  await page.keyboard.press("Tab")
  await expect(page.locator("a.ui-skip-link")).toBeFocused()
  await page.keyboard.press("Enter")

  await expect(page.locator(".maplibregl-canvas")).toBeFocused()
  expect(page.url()).toBe(before)
})

test("the visual suite always opens on the default view", async ({page}) => {
  await openStableMap(page)
  const {lat, lng} = await centreAfterZoomingIn(page)

  expect(lat).toBeCloseTo(53.8, 1)
  expect(lng).toBeCloseTo(-2.0, 1)
})
