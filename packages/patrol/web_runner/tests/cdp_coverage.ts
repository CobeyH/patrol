import { CDPSession, Page } from "@playwright/test"

type Script = {
  identity?: string
  key?: string
  source?: Promise<string | undefined>
}

const sessions = new WeakMap<Page, { session: CDPSession; scripts: Map<string, Script>; requested: number }>()

export async function startCdpCoverage(
  page: Page,
  appOrigin: string | undefined,
  knownKey: (identity: string) => string | undefined,
): Promise<void> {
  const session = await page.context().newCDPSession(page)
  const scripts = new Map<string, Script>()
  const run = { session, scripts, requested: 0 }
  sessions.set(page, run)
  session.on("Debugger.scriptParsed", ({ scriptId, url, hash, sourceMapURL }) => {
    if (!url || !sourceMapURL) return
    const identity =
      appOrigin && url.startsWith(`${appOrigin}/`) ? JSON.stringify([url, hash, sourceMapURL]) : undefined
    const key = identity ? knownKey(identity) : undefined
    if (key) {
      scripts.set(scriptId, { identity, key })
      return
    }
    run.requested++
    // Retrieve the body while the script's execution context still exists.
    const source = session.send("Debugger.getScriptSource", { scriptId }).then(
      result => result.scriptSource,
      () => undefined,
    )
    scripts.set(scriptId, { identity, source })
  })
  try {
    await session.send("Profiler.enable")
    await session.send("Profiler.startPreciseCoverage", { callCount: true, detailed: true })
    await session.send("Debugger.enable")
    await session.send("Debugger.setSkipAllPauses", { skip: true })
  } catch (error) {
    await session.detach().catch(() => {})
    sessions.delete(page)
    throw error
  }
}

export async function stopCdpCoverage(page: Page) {
  const run = sessions.get(page)
  if (!run) throw new Error("No DevTools coverage session for this page")
  const { session, scripts } = run
  sessions.delete(page)
  try {
    const { result } = await session.send("Profiler.takePreciseCoverage")
    const entries = (
      await Promise.all(
        result.map(async entry => {
          const script = scripts.get(entry.scriptId)
          if (!script) return null
          return { ...entry, source: await script.source, identity: script.identity, key: script.key }
        }),
      )
    ).filter(entry => entry !== null)
    return { entries, requested: run.requested, scripts: result.length }
  } finally {
    await session.send("Profiler.stopPreciseCoverage").catch(() => {})
    await session.detach().catch(() => {})
  }
}
