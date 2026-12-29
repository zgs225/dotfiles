#!/usr/bin/env node
// Task lifecycle: start a run, append notes, close it with a conclusion.
import path from 'node:path'
import {
  ROOT,
  color,
  createRun,
  currentRunId,
  fmtMs,
  appendEvent,
  listRuns,
  parseArgs,
  readEvents,
  readMeta,
  resolveRunId,
  runDir,
  updateMeta,
} from './lib/harness.mjs'

const { flags, rest } = parseArgs(process.argv.slice(2))
const cmd = rest[0]

function usage() {
  process.stdout.write(`usage:
  node scripts/run.mjs start --task "<goal>" [--id <id>]
  node scripts/run.mjs note "<text>"
  node scripts/run.mjs end [--status ok|fail] [--summary "<text>"]
  node scripts/run.mjs show [<id>]
  node scripts/run.mjs list
`)
}

function elapsed(runId) {
  const meta = readMeta(runId)
  const from = Date.parse(meta.startedAt || '')
  const to = meta.endedAt ? Date.parse(meta.endedAt) : Date.now()
  return Number.isFinite(from) ? to - from : null
}

switch (cmd) {
  case 'start': {
    const task = typeof flags.task === 'string' ? flags.task : ''
    if (!task) {
      usage()
      process.exit(2)
    }
    const meta = createRun(task, flags.id ? { id: flags.id } : {})
    process.stdout.write(
      `${color.green('run started')} ${color.bold(meta.id)}\n` +
        `  dir  ${path.relative(ROOT, runDir(meta.id))}\n` +
        `  task ${meta.task}\n` +
        `  git  ${meta.branch} @ ${meta.commit}${meta.dirty ? ' (dirty)' : ''}\n`,
    )
    break
  }

  case 'note': {
    const text = rest.slice(1).join(' ') || (typeof flags.text === 'string' ? flags.text : '')
    if (!text) {
      usage()
      process.exit(2)
    }
    const id = resolveRunId(typeof flags.run === 'string' ? flags.run : undefined)
    appendEvent(id, { kind: 'note', status: 'ok', name: 'note', meta: { text } })
    process.stdout.write(`${color.dim('note')} ${id}: ${text}\n`)
    break
  }

  case 'end': {
    const id = resolveRunId(typeof flags.run === 'string' ? flags.run : undefined)
    const status = flags.status === 'fail' ? 'fail' : 'ok'
    const summary = typeof flags.summary === 'string' ? flags.summary : ''
    appendEvent(id, {
      kind: 'run',
      status,
      name: 'end',
      meta: { status, summary, elapsedMs: elapsed(id) },
    })
    updateMeta(id, { status, endedAt: new Date().toISOString(), summary })
    process.stdout.write(
      `${status === 'ok' ? color.green('run closed') : color.red('run failed')} ${id} · ${fmtMs(elapsed(id))}\n`,
    )
    break
  }

  case 'show': {
    const id = resolveRunId(rest[1] || (typeof flags.run === 'string' ? flags.run : undefined))
    const meta = readMeta(id)
    const events = readEvents(id)
    process.stdout.write(`${color.bold(id)}  [${meta.status || 'open'}]\n`)
    process.stdout.write(`  task    ${meta.task || '-'}\n`)
    process.stdout.write(`  git     ${meta.branch} @ ${meta.commit}${meta.dirty ? ' (dirty)' : ''}\n`)
    process.stdout.write(`  elapsed ${fmtMs(elapsed(id))}\n`)
    process.stdout.write(`  events  ${events.length}\n`)
    process.stdout.write(`  dir     ${path.relative(ROOT, runDir(id))}\n`)
    break
  }

  case 'list': {
    const ids = listRuns()
    if (!ids.length) {
      process.stdout.write('no runs yet — start one with: node scripts/run.mjs start --task "..."\n')
      break
    }
    const current = currentRunId()
    process.stdout.write(`${'id'.padEnd(22)} ${'status'.padEnd(7)} ${'elapsed'.padEnd(9)} task\n`)
    for (const id of ids) {
      const meta = readMeta(id)
      const mark = id === current ? '*' : ' '
      process.stdout.write(
        `${mark}${id.padEnd(21)} ${String(meta.status || 'open').padEnd(7)} ${fmtMs(elapsed(id)).padEnd(9)} ${
          meta.task || ''
        }\n`,
      )
    }
    break
  }

  case 'dir': {
    const id = resolveRunId(rest[1] || (typeof flags.run === 'string' ? flags.run : undefined))
    process.stdout.write(runDir(id) + '\n')
    break
  }

  default:
    usage()
    if (cmd) process.exit(2)
}
