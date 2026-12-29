#!/usr/bin/env node
// Changed surface -> required evidence. The single place that decides "what must run".
import path from 'node:path'
import {
  ROOT,
  appendEvent,
  changedFiles,
  classify,
  color,
  git,
  parseArgs,
  readConfig,
  resolveRunId,
  runDir,
  writeJson,
} from './lib/harness.mjs'

const { flags } = parseArgs(process.argv.slice(2))
const config = readConfig()
const base = typeof flags.base === 'string' ? flags.base : config.base || 'origin/main'

const baseExists = git(['rev-parse', '--verify', '--quiet', base]) !== null
const files = changedFiles(baseExists ? base : null)
const { byArea, unmatched } = classify(files, config.areas || [])

const evidence = new Set()
for (const area of config.areas || []) {
  if ((byArea.get(area.id) || []).length) for (const id of area.evidence) evidence.add(id)
}
const always = (config.steps || []).filter((s) => s.always).map((s) => s.id)
for (const id of always) evidence.add(id)

const ordered = (config.steps || []).map((s) => s.id).filter((id) => evidence.has(id))
const skippedByRule = (config.steps || []).map((s) => s.id).filter((id) => !evidence.has(id))

const report = {
  generatedAt: new Date().toISOString(),
  base: baseExists ? base : null,
  baseResolved: baseExists,
  changedFiles: files,
  areas: Object.fromEntries([...byArea].filter(([, v]) => v.length)),
  unmatched,
  requiredEvidence: ordered,
  notRequired: skippedByRule,
}

if (flags.json) {
  process.stdout.write(JSON.stringify(report, null, 2) + '\n')
} else {
  process.stdout.write(`${color.bold('changed files')} (${files.length}, base ${baseExists ? base : 'HEAD (base not found)'})\n`)
  for (const f of files) process.stdout.write(`  ${f}\n`)
  if (!files.length) process.stdout.write(color.dim('  (no changes)\n'))

  process.stdout.write(`\n${color.bold('areas')}\n`)
  if (!byArea.size || [...byArea.values()].every((v) => !v.length)) process.stdout.write(color.dim('  (none matched)\n'))
  for (const [id, list] of byArea) {
    if (!list.length) continue
    const area = config.areas.find((a) => a.id === id)
    process.stdout.write(`  ${id.padEnd(9)} ${String(list.length).padStart(3)} file(s) → ${area.evidence.join(', ')}\n`)
  }

  process.stdout.write(`\n${color.bold('evidence')}\n`)
  process.stdout.write(`  required: ${ordered.length ? ordered.join(', ') : '(none)'}\n`)
  process.stdout.write(`  not required: ${skippedByRule.length ? skippedByRule.join(', ') : '(none)'}\n`)
  if (unmatched.length) process.stdout.write(`  unmatched files: ${unmatched.length} (review whether an area is missing)\n`)
}

if (flags.record) {
  const id = resolveRunId(typeof flags.run === 'string' ? flags.run : undefined)
  writeJson(path.join(runDir(id), 'scope.json'), report)
  appendEvent(id, {
    kind: 'scope',
    status: 'ok',
    name: 'scope',
    meta: {
      base: report.base,
      files: files.length,
      areas: Object.keys(report.areas),
      requiredEvidence: ordered,
      unmatched: unmatched.length,
    },
  })
  process.stdout.write(`\n${color.dim('recorded')} ${path.relative(ROOT, path.join(runDir(id), 'scope.json'))}\n`)
}
