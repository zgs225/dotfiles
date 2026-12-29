#!/usr/bin/env node
// Layered gate runner: executes the selected evidence steps, records every step, prints one summary.
import fs from 'node:fs'
import path from 'node:path'
import { spawnSync } from 'node:child_process'
import {
  ROOT,
  appendEvent,
  color,
  currentRunId,
  fmtMs,
  hasScript,
  parseArgs,
  planSteps,
  readConfig,
  redact,
  resolveRunId,
  runDir,
  tail,
} from './lib/harness.mjs'

const { flags } = parseArgs(process.argv.slice(2))
const config = readConfig()
const stages = typeof flags.stage === 'string' ? flags.stage.split(',').filter(Boolean) : null
const only = typeof flags.only === 'string' ? flags.only.split(',').filter(Boolean) : null
const failFast = Boolean(flags['fail-fast'])
const dryRun = Boolean(flags['dry-run'])

const runId = flags.record ? resolveRunId(typeof flags.run === 'string' ? flags.run : undefined) : currentRunId()

let evidenceIds = null
if (flags['from-scope']) {
  const base = typeof flags.base === 'string' ? flags.base : ''
  const args = [path.join(ROOT, 'scripts', 'scope.mjs'), '--json']
  if (base) args.push('--base', base)
  const out = spawnSync(process.execPath, args, { cwd: ROOT, encoding: 'utf8' })
  if (out.status !== 0) {
    process.stderr.write(out.stderr || 'scope failed\n')
    process.exit(2)
  }
  const scope = JSON.parse(out.stdout)
  evidenceIds = new Set(scope.requiredEvidence)
  if (!dryRun) {
    const areas = Object.keys(scope.areas || {})
    process.stdout.write(
      `${color.dim('scope')} ${scope.changedFiles.length} file(s) · areas: ${
        areas.join(', ') || '(none)'
      }${scope.unmatched?.length ? ` · unmatched: ${scope.unmatched.length}` : ''} · evidence: ${
        scope.requiredEvidence.join(', ') || '(none)'
      }\n`,
    )
  }
}

const steps = planSteps(config, { evidenceIds, stages, only })

if (!steps.length) {
  process.stdout.write('no steps selected — check --only/--stage/--from-scope or harness.config.json\n')
  process.exit(0)
}

if (dryRun) {
  process.stdout.write(`run ${runId || '(not recording)'}\n`)
  for (const step of steps) {
    const missing = step.script && !hasScript(step.script) ? color.dim(' (skip: no script)') : ''
    process.stdout.write(`  ${step.id.padEnd(10)} ${step.stage.padEnd(11)} ${step.command}${missing}\n`)
  }
  process.exit(0)
}

function record(event) {
  if (runId) return appendEvent(runId, event)
  return null
}

process.stdout.write(
  `${color.bold('verify')} ${runId ? runId : color.dim('(no active run — results not recorded)')}\n`,
)

const results = []
let logIndex = 0
let failed = 0

for (const step of steps) {
  if (step.script && !hasScript(step.script)) {
    const reason = `no "${step.script}" script in package.json`
    results.push({ id: step.id, status: 'skip', reason, ms: 0 })
    record({ kind: 'step', status: 'skip', name: step.id, meta: { command: step.command, reason } })
    process.stdout.write(`  ${color.dim('skip')} ${step.id.padEnd(10)} ${color.dim(reason)}\n`)
    continue
  }

  logIndex += 1
  const startedAt = Date.now()
  const logFile = runId
    ? path.join(runDir(runId), 'logs', `${String(logIndex).padStart(2, '0')}-${step.id}.log`)
    : null
  record({ kind: 'step', status: 'running', name: step.id, meta: { command: step.command } })
  process.stdout.write(`  ${color.cyan('▶')} ${step.id.padEnd(10)} ${color.dim(step.command)} `)

  const res = spawnSync(step.command, {
    cwd: ROOT,
    shell: true,
    encoding: 'utf8',
    timeout: step.timeoutMs || 0,
    maxBuffer: 64 * 1024 * 1024,
    env: process.env,
  })

  const ms = Date.now() - startedAt
  const timedOut = res.error && res.error.code === 'ETIMEDOUT'
  const ok = !res.error && res.status === 0
  const status = ok ? 'ok' : 'fail'
  if (!ok) failed += 1

  const output = redact(`${res.stdout || ''}${res.stderr || ''}${res.error ? `\n${String(res.error)}` : ''}`)
  if (logFile) {
    fs.mkdirSync(path.dirname(logFile), { recursive: true })
    fs.writeFileSync(
      logFile,
      `$ ${step.command}\n# cwd ${ROOT}\n# exit ${res.status}${timedOut ? ' (timeout)' : ''}\n\n${output}`,
    )
  }
  record({
    kind: 'step',
    status,
    name: step.id,
    ms,
    meta: {
      command: step.command,
      exit: res.status,
      signal: res.signal || null,
      timedOut: Boolean(timedOut),
      log: logFile ? path.relative(ROOT, logFile) : null,
    },
  })

  results.push({ id: step.id, status, ms, log: logFile })
  process.stdout.write(`${ok ? color.green('ok') : color.red('fail')} ${color.dim(fmtMs(ms))}\n`)

  if (!ok && logFile) {
    const body = tail(logFile, 25).trimEnd()
    if (body) process.stdout.write(body.split('\n').map((l) => `      ${color.dim(l)}`).join('\n') + '\n')
  }

  if (!ok && failFast) {
    process.stdout.write(color.yellow('fail-fast: stopping at first failure\n'))
    break
  }
}

const okCount = results.filter((r) => r.status === 'ok').length
const skipCount = results.filter((r) => r.status === 'skip').length
const failCount = results.filter((r) => r.status === 'fail').length
const total = results.reduce((acc, r) => acc + (r.ms || 0), 0)

process.stdout.write(
  `\n${failed ? color.red('FAIL') : color.green('PASS')} ${results.length} step(s) · ok ${okCount} · skip ${skipCount} · fail ${failCount} · ${fmtMs(total)}\n`,
)
if (runId) process.stdout.write(color.dim(`trace: node scripts/trace.mjs ${runId}\n`))

process.exit(failed ? 1 : 0)
