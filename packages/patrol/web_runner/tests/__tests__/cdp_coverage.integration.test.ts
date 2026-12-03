import { expect, test } from "@playwright/test"
import { startCdpCoverage, stopCdpCoverage } from "../cdp_coverage"

test("reuses script identity without fetching the source and preserves execution ranges", async ({ page }) => {
  const origin = "http://coverage.test"
  const mapped = `${origin}/mapped.js`
  await page.route(`${origin}/**`, async route => {
    const pathname = new URL(route.request().url()).pathname
    if (pathname === "/") {
      await route.fulfill({
        contentType: "text/html",
        body: '<script src="/mapped.js"></script><script src="/unmapped.js"></script>',
      })
      return
    }
    const body =
      pathname === "/mapped.js"
        ? "function square(n) { return n * n; }\nsquare(5);\n//# sourceMappingURL=mapped.js.map"
        : "globalThis.unmapped = 1;"
    await route.fulfill({ contentType: "application/javascript", body })
  })

  await page.coverage.startJSCoverage({ resetOnNavigation: false })
  await page.goto(origin)
  const original = (await page.coverage.stopJSCoverage()).find(entry => entry.url === mapped)
  expect(original).toBeDefined()

  await page.goto("about:blank")
  await startCdpCoverage(page, origin, () => undefined)
  await page.goto(origin)
  const cold = await stopCdpCoverage(page)
  const [script] = cold.entries
  expect(cold.requested).toBe(1)
  expect(cold.entries).toHaveLength(1)
  expect(script.source).toBe(original?.source)
  expect(script.functions).toEqual(original?.functions)

  await page.goto("about:blank")
  await startCdpCoverage(page, origin, identity => (identity === script.identity ? "known" : undefined))
  await page.goto(origin)
  const warm = await stopCdpCoverage(page)
  expect(warm.requested).toBe(0)
  expect(warm.entries).toHaveLength(1)
  expect(warm.entries[0].key).toBe("known")
  expect(warm.entries[0].source).toBeUndefined()
  expect(warm.entries[0].functions).toEqual(original?.functions)
})
