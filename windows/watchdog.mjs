/**
 * Windows watchdog for the selection-translate helper.
 *
 * The plugin stops the helper itself when it is disabled. This detached
 * process only covers a crashed or force-killed DSH host: after the loopback
 * bridge stops answering health checks for a few rounds, it ends the helper so
 * a dead tray icon is not left behind.
 *
 * Environment: DSH_HOME, DSH_WATCHDOG_INTERVAL (seconds, default 10),
 * DSH_WATCHDOG_FAILURES (default 3).
 */

import { readFileSync, rmSync } from 'node:fs'
import { homedir } from 'node:os'
import { join } from 'node:path'

const home = process.env.DSH_HOME || join(homedir(), '.dsh')
const directory = join(home, 'selection-translate')
const bridgeFile = join(directory, 'bridge.json')
const pidFile = join(directory, 'helper.pid')
const interval = Math.max(1, Number(process.env.DSH_WATCHDOG_INTERVAL) || 10) * 1000
const limit = Math.max(1, Number(process.env.DSH_WATCHDOG_FAILURES) || 3)
let failures = 0

function helperPid() {
  try {
    return Number(readFileSync(pidFile, 'utf8').trim())
  } catch {
    return NaN
  }
}

function alive(pid) {
  if (!Number.isInteger(pid) || pid <= 1) return false
  try {
    process.kill(pid, 0)
    return true
  } catch {
    return false
  }
}

function stopHelper(pid) {
  if (alive(pid)) {
    try {
      process.kill(pid)
    } catch {
      // already gone
    }
  }
  try {
    rmSync(pidFile, { force: true })
  } catch {
    // already gone
  }
}

async function healthy() {
  try {
    const info = JSON.parse(readFileSync(bridgeFile, 'utf8'))
    if (!info || !(info.port > 0)) return false
    const response = await fetch(`http://127.0.0.1:${info.port}/health`, {
      signal: AbortSignal.timeout(3000),
    })
    return response.ok
  } catch {
    return false
  }
}

for (;;) {
  await new Promise((resolve) => setTimeout(resolve, interval))
  const pid = helperPid()
  if (!alive(pid)) process.exit(0)
  if (await healthy()) {
    failures = 0
  } else if (++failures >= limit) {
    stopHelper(pid)
    process.exit(0)
  }
}
