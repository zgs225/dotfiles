#!/usr/bin/env node
// Read one run's trace: what ran, what failed, what was skipped, how long it took.
import path from 'node:path'
import {
  ROOT,
  color,
  fmtMs,
  parseArgs,
  readEvents,
  readMeta,
  resolveRunId,
  runDir,
  tail,
} from './lib/harness.mjs'

const { flags, rest } = parseArgs(process.argv.slice(2))
const id = resolveRunId(rest[0] || (typeof flags.run === 'string' ? flags.run : undefined))
const meta = readMeta(id)
const events = readEvents(id)
const showFailedOnly = Boolean(flags.failed)
const tailLines = Number(flags.tail || 25)

const started = Date.parse(meta.startedAt || events[0]?.ts || '')
const ended = meta.endedAt ? Date.parse(meta.endedAt) : Date.parse(events[events.length - 1]?.ts || '')
const elapsed = Number.isFinite(started) && Number.isFinite(ended) ? ended - started : null

// A step's final status is its last event with that name; duration comes from that event or its `running` twin.
const order = []
const steps = new Map()
for (const ev of events) {
  if (ev.kind !== 'step') continue
  const prev = steps.get(ev.name)
  if (!prev) order.push(ev.name)
  const runningAt = ev.status === 'running' ? Date.parse(ev.ts) : prev?.runningAt
  steps.set(ev.name, {
    name: ev.name,
    status: ev.status,
    ms: ev.ms ?? (ev.status !== 'running' && runningAt ? Date.parse(ev.ts) - runningAt : prev?.ms),
    meta: ev.meta || {},
    runningAt,
  })
}
const stepList = order.map((n) => steps.get(n)).filter((s) => s.status !== 'running')
const counts = stepList.reduce((acc, s) => ((acc[s.status] = (acc[s.status] || 0) + 1), acc), {})
const notes = events.filter((e) => e.kind === 'note').map((e) => e.meta?.text || '')
const runEnd = events.filter((e) => e.kind === 'run' && e.name === 'end').pop()
const status = runEnd?.meta?.status || meta.status || 'open'
const failedSteps = stepList.filter((s) => s.status === 'fail')
const skippedSteps = stepList.filter((s) => s.status === 'skip')

if (flags.json) {
  process.stdout.write(
    JSON.stringify(
      { run: id, meta, status, elapsed, steps: stepList, counts, notes, endedAt: meta.endedAt || null },
      null,
      2,
    ) + '\n',
  )
  process.exit(0)
}

if (flags.summary) {
  const parts = [
    `run ${id}`,
    `${stepList.length} steps`,
    `ok ${counts.ok || 0}`,
    `skip ${counts.skip || 0}`,
    `fail ${counts.fail || 0}`,
    fmtMs(elapsed),
    status === 'fail' || failedSteps.length ? 'FAIL' : status === 'open' ? 'OPEN' : 'PASS',
  ]
  process.stdout.write(parts.join(' · ') + '\n')
  process.exit(flags.check && (failedSteps.length || status === 'fail') ? 1 : 0)
}

process.stdout.write(
  `${color.bold(id)}  [${status === 'fail' ? color.red(status) : status === 'ok' ? color.green(status) : status}]\n`,
)
process.stdout.write(`  task    ${meta.task || '-'}\n`)
process.stdout.write(`  git     ${meta.branch || '-'} @ ${meta.commit || '-'}${meta.dirty ? ' (dirty)' : ''}\n`)
process.stdout.write(`  elapsed ${fmtMs(elapsed)}\n`)

if (!showFailedOnly) {
  process.stdout.write(`\n${'seq'.padEnd(4)} ${'status'.padEnd(7)} ${'step'.padEnd(12)} ${'dur'.padEnd(8)} command\n`)
  for (const ev of events) {
    if (ev.kind !== 'step' || ev.status === 'running') continue
    const s = steps.get(ev.name)
    const rawStatus = String(s.status)
    const statusText = s.status === 'ok' ? color.green(rawStatus) : s.status === 'skip' ? color.dim(rawStatus) : color.red(rawStatus)
    process.stdout.write(
      `${String(ev.seq).padEnd(4)} ${statusText}${' '.repeat(Math.max(0, 7 - rawStatus.length))} ${ev.name.padEnd(12)} ${fmtMs(s.ms).padEnd(8)} ${color.dim(
        String(ev.meta?.command || ''),
      )}\n`,
    )
  }
}

if (failedSteps.length) {
  process.stdout.write(`\n${color.red('failures')}\n`)
  for (const s of failedSteps) {
    const log = s.meta.log
    process.stdout.write(`  ${s.name}  exit ${s.meta.exit ?? '?'}${s.meta.timedOut ? ' (timeout)' : ''}\n`)
    if (log) {
      const body = tail(path.join(ROOT, log), tailLines).trimEnd()
      process.stdout.write(`  ${color.dim(log)}\n`)
      if (body) process.stdout.write(body.split('\n').map((l) => `    ${l}`).join('\n') + '\n')
    }
  }
}

if (!showFailedOnly && skippedSteps.length) {
  process.stdout.write(`\n${color.yellow('skipped')}\n`)
  for (const s of skippedSteps) process.stdout.write(`  ${s.name}: ${s.meta.reason || 'no reason recorded'}\n`)
}

if (!showFailedOnly && notes.length) {
  process.stdout.write(`\n${color.dim('notes')}\n`)
  for (const n of notes) process.stdout.write(`  - ${n}\n`)
}

process.stdout.write(
  `\n${failedSteps.length || status === 'fail' ? color.red('FAIL') : status === 'open' ? color.yellow('OPEN') : color.green('PASS')} · ${fmtMs(elapsed)} · ${path.relative(ROOT, runDir(id))}\n`,
)

if (flags.check && (failedSteps.length || status === 'fail')) process.exit(1)
