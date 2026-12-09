import { createHash, randomUUID } from "node:crypto"
import { appendFileSync } from "node:fs"
import * as fs from "node:fs/promises"
import { Readable } from "node:stream"
import * as path from "path"
import { Page, TestInfo } from "@playwright/test"
import { startCdpCoverage, stopCdpCoverage } from "./cdp_coverage"
import { logger } from "./logger"

// Set by patrol_cli for `patrol test --coverage` on web. When present, raw V8
// coverage is written here as one JSON file per test. Newer CLIs opt in to
// keeping script and source-map contents separate from the execution ranges.
const coverageDir = process.env.PATROL_WEB_COVERAGE_DIR
const shareAssets = process.env.PATROL_WEB_COVERAGE_SHARED_ASSETS === "true"
const coverageEndpoint = process.env.PATROL_WEB_COVERAGE_ENDPOINT
const useCdp = process.env.PATROL_WEB_COVERAGE_CDP === "true"
const queueUploads = process.env.PATROL_WEB_COVERAGE_QUEUE === "true"
const appOrigin = process.env.BASE_URL ? new URL(process.env.BASE_URL).origin : undefined
const cachedAssets = new Set<string>()
const excludedAssets = new Set<string>()
const appScripts = new Map<string, string>()
let pendingUpload: Promise<{ error: unknown } | undefined> | undefined

export function recordCoverageTiming(phase: string, started: number, counts: Record<string, number> = {}): void {
  const timingFile = process.env.PATROL_WEB_COVERAGE_TIMINGS
  if (timingFile) {
    appendFileSync(timingFile, `${JSON.stringify({ phase, ms: performance.now() - started, ...counts })}\n`)
  }
}

export async function startCoverage(page: Page): Promise<void> {
  if (!coverageDir && !coverageEndpoint) {
    return
  }

  try {
    if (coverageEndpoint && useCdp) {
      await startCdpCoverage(page, appOrigin, identity => appScripts.get(identity))
      return
    }
    // resetOnNavigation: false keeps initial-load coverage across navigation.
    await page.coverage.startJSCoverage({ resetOnNavigation: false })
  } catch (error) {
    logger.error(`Failed to start JS coverage collection: ${error}`)
  }
}

export async function stopAndSaveCoverage(page: Page, testInfo: TestInfo): Promise<void> {
  if (coverageEndpoint) {
    // A failed handoff should be visible in the test results.
    await streamCoverage(coverageEndpoint, page, testInfo)
    return
  }
  if (!coverageDir) {
    return
  }

  try {
    const entries = await page.coverage.stopJSCoverage()
    const assetsDir = shareAssets ? path.join(coverageDir, "assets") : undefined
    await fs.mkdir(assetsDir ?? coverageDir, { recursive: true })

    const scripts: CoverageScriptEntry[] = (
      await Promise.all(
        entries.map(async ({ url, scriptId, source, functions }) => {
          if (!url || !source) {
            return null
          }

          const sourceMap = await fetchSourceMap(page, url, source)
          if (!sourceMap) {
            return null
          }
          if (!assetsDir) {
            return { url, scriptId, source, sourceMap, functions }
          }
          const [sourceHash, sourceMapHash] = await Promise.all([
            storeCoverageAsset(assetsDir, "js", source),
            storeCoverageAsset(assetsDir, "map", sourceMap),
          ])
          return { url, scriptId, sourceHash, sourceMapHash, functions }
        }),
      )
    ).filter(s => !!s)

    if (scripts.length === 0) {
      logger.warn(`No source-mapped scripts in JS coverage for test "${testInfo.title}"`)
      return
    }

    // testId is stable across retries, so a retry overwrites the failed
    // attempt instead of double-counting.
    await fs.writeFile(path.join(coverageDir, `${testInfo.testId}.json`), JSON.stringify({ entries: scripts }))
  } catch (error) {
    logger.error(`Failed to collect JS coverage: ${error}`)
  }
}

async function streamCoverage(endpoint: string, page: Page, testInfo: TestInfo): Promise<void> {
  const snapshotStarted = performance.now()
  const snapshot = useCdp ? await stopCdpCoverage(page) : undefined
  const entries: (Awaited<ReturnType<Page["coverage"]["stopJSCoverage"]>>[number] & {
    identity?: string
    key?: string
  })[] = snapshot?.entries ?? (await page.coverage.stopJSCoverage())
  recordCoverageTiming("snapshot", snapshotStarted, {
    scripts: snapshot?.scripts ?? entries.length,
    sourceRequests: snapshot?.requested ?? entries.length,
  })
  if (pendingUpload) {
    const waitStarted = performance.now()
    await flushCoverageUpload()
    recordCoverageTiming("queue wait", waitStarted)
  }
  const handoffStarted = performance.now()
  const encounteredAppScripts = new Map<string, string>()

  async function* records(): AsyncGenerator<Buffer> {
    // Limit concurrent source-map fetches and send each group before starting
    // the next, instead of building one giant test payload.
    const batchSize = 32
    for (let start = 0; start < entries.length; start += batchSize) {
      const batch = await Promise.all(
        entries.slice(start, start + batchSize).map(async entry => {
          const { url, scriptId, source, functions } = entry
          if (entry.key && excludedAssets.has(entry.key)) return null
          if (entry.key && cachedAssets.has(entry.key)) return { key: entry.key, url, scriptId, functions }
          if (!url || !source) {
            return null
          }
          const identity = entry.identity ?? createHash("sha256").update(url).update("\0").update(source).digest("hex")
          // Maps from Flutter's debug build are stable for this run. For other
          // origins, keep checking the actual map content.
          const servedByApp = appOrigin && url.startsWith(`${appOrigin}/`)
          const knownKey = servedByApp ? appScripts.get(identity) : undefined
          if (knownKey && excludedAssets.has(knownKey)) {
            return null
          }
          if (knownKey && cachedAssets.has(knownKey)) {
            return { key: knownKey, url, scriptId, functions }
          }
          const sourceMap = await fetchSourceMap(page, url, source)
          if (!sourceMap) {
            return null
          }
          const key = createHash("sha256").update(identity).update(sourceMap).digest("hex")
          if (servedByApp) {
            encounteredAppScripts.set(identity, key)
          }
          if (excludedAssets.has(key)) {
            return null
          }
          if (cachedAssets.has(key)) {
            return { key, url, scriptId, functions }
          }
          return { key, url, scriptId, functions, source, sourceMap }
        }),
      )
      for (const entry of batch) {
        if (entry) {
          yield Buffer.from(`${JSON.stringify(entry)}\n`)
        }
      }
    }
  }

  async function post(body: AsyncIterable<Buffer> | Buffer[]) {
    const options: RequestInit & { duplex: "half" } = {
      method: "POST",
      headers: {
        "x-patrol-test-id": testInfo.testId,
        "x-patrol-final-attempt": String(
          testInfo.status === testInfo.expectedStatus || testInfo.retry >= testInfo.project.retries,
        ),
      },
      body: Readable.toWeb(Readable.from(body)) as ReadableStream<Uint8Array>,
      duplex: "half",
    }
    const response = await fetch(endpoint, options)
    if (!response.ok) {
      throw new Error(`Web coverage stream failed with HTTP ${response.status}`)
    }
    const received = (await response.json()) as { cached: string[]; excluded: string[] }
    received.cached.forEach(key => cachedAssets.add(key))
    received.excluded.forEach(key => excludedAssets.add(key))
    for (const [identity, key] of encounteredAppScripts) {
      if (cachedAssets.has(key) || excludedAssets.has(key)) {
        appScripts.set(identity, key)
      }
    }
    recordCoverageTiming("handoff", handoffStarted)
  }

  // The cold upload populates the shared asset cache synchronously. Later
  // uploads may continue during the next test, with one payload in flight.
  if (!queueUploads || appScripts.size === 0) {
    await post(records())
    return
  }
  const payload: Buffer[] = []
  const recordStream = records()
  let bytes = 0
  for (;;) {
    const next = await recordStream.next()
    if (next.done) break
    bytes += next.value.length
    if (bytes > 32 * 1024 * 1024) {
      const overflow = next.value
      await post(
        (async function* () {
          yield* payload
          yield overflow
          yield* recordStream
        })(),
      )
      return
    }
    payload.push(next.value)
  }
  recordCoverageTiming("queue prepare", handoffStarted, { bytes })
  pendingUpload = post(payload).then(
    () => undefined,
    (error: unknown) => ({ error }),
  )
}

export async function flushCoverageUpload(): Promise<void> {
  const result = await pendingUpload
  pendingUpload = undefined
  if (result) throw result.error
}

type CoverageScriptEntry = {
  url: string
  scriptId: string
  functions: unknown
} & ({ source: string; sourceMap: string } | { sourceHash: string; sourceMapHash: string })

export async function storeCoverageAsset(directory: string, extension: "js" | "map", content: string): Promise<string> {
  const hash = createHash("sha256").update(content).digest("hex")
  const target = path.join(directory, `${hash}.${extension}`)
  try {
    await fs.access(target)
    return hash
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code !== "ENOENT") {
      throw error
    }
  }

  // Workers can discover the same asset concurrently. Publish the complete
  // file atomically so an interrupted worker cannot leave a truncated asset.
  const temporary = `${target}.${randomUUID()}.tmp`
  try {
    await fs.writeFile(temporary, content)
    await fs.rename(temporary, target)
  } catch (error) {
    await fs.rm(temporary, { force: true })
    throw error
  }
  return hash
}

async function fetchSourceMap(page: Page, scriptUrl: string, source: string): Promise<string | null> {
  // The last sourceMappingURL comment wins, matching browser behavior. Anchored
  // to the line so a `sourceMappingURL=` inside a string literal can't false-match.
  const matches = [...source.matchAll(/^[ \t]*\/\/[#@][ \t]*sourceMappingURL=(\S+)[ \t]*$/gm)]
  const mapUrl = matches.at(-1)?.[1]
  if (!mapUrl) {
    return null
  }

  try {
    if (mapUrl.startsWith("data:")) {
      const response = await fetch(mapUrl)
      return response.ok ? await response.text() : null
    }

    const response = await page.request.get(new URL(mapUrl, scriptUrl).toString())
    return response.ok() ? await response.text() : null
  } catch {
    return null
  }
}
