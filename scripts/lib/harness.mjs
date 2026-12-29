// Shared helpers for the harness scripts: run storage, git access, glob matching, redaction.
import { execFileSync, spawnSync } from 'node:child_process'
import fs from 'node:fs'
import path from 'node:path'

export function findRoot() {
  const r = spawnSync('git', ['rev-parse', '--show-toplevel'], { encoding: 'utf8' })
  return r.status === 0 ? r.stdout.trim() : process.cwd()
}

export const ROOT = findRoot()
export const RUNS = process.env.HARNESS_RUNS_DIR || path.join(ROOT, 'runs')
export const CONFIG_PATH = path.join(ROOT, 'harness.config.json')

export function readConfig() {
  try {
    return JSON.parse(fs.readFileSync(CONFIG_PATH, 'utf8'))
  } catch (err) {
    fail(`cannot read ${path.relative(ROOT, CONFIG_PATH)}: ${err.message}`)
  }
}

export function fail(message) {
  process.stderr.write(`harness: ${message}\n`)
  process.exit(2)
}

export function git(args) {
  const r = spawnSync('git', args, { cwd: ROOT, encoding: 'utf8' })
  return r.status === 0 ? r.stdout.trim() : null
}

export function gitMeta() {
  const dirty = (git(['status', '--porcelain']) || '').length > 0
  return {
    branch: git(['rev-parse', '--abbrev-ref', 'HEAD']) || 'unknown',
    commit: git(['rev-parse', '--short', 'HEAD']) || 'unknown',
    dirty,
    subject: git(['log', '-1', '--format=%s']) || '',
  }
}

export function newRunId(now = new Date()) {
  const p = (n, w = 2) => String(n).padStart(w, '0')
  const stamp = `${now.getFullYear()}${p(now.getMonth() + 1)}${p(now.getDate())}-${p(now.getHours())}${p(now.getMinutes())}${p(now.getSeconds())}`
  return `${stamp}-${Math.random().toString(16).slice(2, 6)}`
}

export function runDir(id) {
  return path.join(RUNS, id)
}

export function createRun(task, extra = {}) {
  if (!task) fail('start needs --task "<one-line goal>"')
  fs.mkdirSync(RUNS, { recursive: true })
  const id = extra.id || newRunId()
  const dir = runDir(id)
  fs.mkdirSync(path.join(dir, 'logs'), { recursive: true })
  const meta = {
    id,
    task,
    status: 'open',
    startedAt: new Date().toISOString(),
    ...gitMeta(),
    ...extra,
  }
  writeJson(path.join(dir, 'meta.json'), meta)
  fs.writeFileSync(path.join(RUNS, 'current'), id + '\n')
  appendEvent(id, { kind: 'run', status: 'open', name: 'start', meta: { task, ...gitMeta() } })
  return meta
}

export function currentRunId() {
  try {
    const id = fs.readFileSync(path.join(RUNS, 'current'), 'utf8').trim()
    return fs.existsSync(runDir(id)) ? id : null
  } catch {
    return null
  }
}

export function resolveRunId(explicit) {
  const id = explicit || currentRunId()
  if (!id) fail('no run yet — start one with: node scripts/run.mjs start --task "..."')
  if (!fs.existsSync(runDir(id))) fail(`unknown run "${id}" (looked in ${path.relative(ROOT, RUNS)}/)`)
  return id
}

export function readMeta(id) {
  try {
    return JSON.parse(fs.readFileSync(path.join(runDir(id), 'meta.json'), 'utf8'))
  } catch {
    return { id }
  }
}

export function updateMeta(id, patch) {
  const meta = { ...readMeta(id), ...patch }
  writeJson(path.join(runDir(id), 'meta.json'), meta)
  return meta
}

export function writeJson(file, value) {
  fs.writeFileSync(file, JSON.stringify(value, null, 2) + '\n')
}

export function appendEvent(id, event) {
  const file = path.join(runDir(id), 'events.jsonl')
  if (!fs.existsSync(path.dirname(file))) fail(`run dir missing: ${path.relative(ROOT, runDir(id))}`)
  const events = readEvents(id)
  const seq = events.length ? events[events.length - 1].seq + 1 : 1
  const line = {
    ts: new Date().toISOString(),
    run: id,
    seq,
    ...event,
  }
  if (line.meta) line.meta = sanitizeValue(line.meta)
  fs.appendFileSync(file, JSON.stringify(line) + '\n')
  return line
}

export function readEvents(id) {
  const file = path.join(runDir(id), 'events.jsonl')
  if (!fs.existsSync(file)) return []
  return fs
    .readFileSync(file, 'utf8')
    .split('\n')
    .filter(Boolean)
    .map((l) => {
      try {
        return JSON.parse(l)
      } catch {
        return null
      }
    })
    .filter(Boolean)
}

export function listRuns() {
  if (!fs.existsSync(RUNS)) return []
  return fs
    .readdirSync(RUNS, { withFileTypes: true })
    .filter((d) => d.isDirectory())
    .map((d) => d.name)
    .sort()
    .reverse()
}

export function globToRegExp(glob) {
  const esc = (c) => c.replace(/[.+^${}()|[\]\\]/g, '\\$&')
  let re = '^'
  for (let i = 0; i < glob.length; i++) {
    const c = glob[i]
    if (c === '*') {
      if (glob[i + 1] === '*') {
        i++
        if (glob[i + 1] === '/') i++
        re += '.*'
      } else {
        re += '[^/]*'
      }
    } else if (c === '?') {
      re += '[^/]'
    } else {
      re += esc(c)
    }
  }
  return new RegExp(re + '$')
}

export function matchesAny(file, patterns) {
  return patterns.some((p) => globToRegExp(p).test(file) || globToRegExp(p).test(`/${file}`))
}

export function classify(files, areas) {
  const byArea = new Map(areas.map((a) => [a.id, []]))
  const unmatched = []
  for (const file of files) {
    let hit = false
    for (const area of areas) {
      if (matchesAny(file, area.match)) {
        byArea.get(area.id).push(file)
        hit = true
      }
    }
    if (!hit) unmatched.push(file)
  }
  return { byArea, unmatched }
}

export function changedFiles(base) {
  const files = new Set()
  const add = (out) => {
    if (!out) return
    for (const line of out.split('\n')) if (line.trim()) files.add(line.trim())
  }
  if (base) {
    add(git(['diff', '--name-only', `${base}...HEAD`]))
    add(git(['diff', '--name-only', base]))
  } else {
    add(git(['diff', '--name-only', 'HEAD']))
  }
  add(git(['diff', '--name-only', '--cached']))
  add(git(['ls-files', '--others', '--exclude-standard']))
  return [...files].sort()
}

export function planSteps(config, { evidenceIds = null, stages = null, only = null } = {}) {
  let steps = config.steps || []
  if (only && only.length) {
    const set = new Set(only)
    steps = steps.filter((s) => set.has(s.id))
  }
  if (stages && stages.length) {
    const set = new Set(stages)
    steps = steps.filter((s) => set.has(s.stage))
  }
  if (evidenceIds) {
    steps = steps.filter((s) => evidenceIds.has(s.id))
  }
  return steps
}

export function hasScript(script) {
  try {
    const pkg = JSON.parse(fs.readFileSync(path.join(ROOT, 'package.json'), 'utf8'))
    return Boolean(pkg.scripts && pkg.scripts[script])
  } catch {
    return false
  }
}

const SECRET_PATTERNS = [
  /(authorization\s*[:=]\s*)(bearer\s+)?\S+/gi,
  /(bearer\s+)([A-Za-z0-9._~+/=-]{8,})/gi,
  /((?:api[_-]?key|token|secret|password|passwd)\s*[:=]\s*)["']?[^"'\s]{6,}["']?/gi,
  /\b(sk|pk|ghp|gho|glpat|xox[baprs])[-_][A-Za-z0-9_-]{12,}/g,
]

export function redact(text) {
  if (typeof text !== 'string') return text
  return SECRET_PATTERNS.reduce((acc, re) => acc.replace(re, (m, p1) => `${p1 || ''}***`), text)
}

function sanitizeValue(value) {
  if (typeof value === 'string') return redact(value)
  if (Array.isArray(value)) return value.map(sanitizeValue)
  if (value && typeof value === 'object') {
    return Object.fromEntries(Object.entries(value).map(([k, v]) => [k, sanitizeValue(v)]))
  }
  return value
}

export function fmtMs(ms) {
  if (ms == null) return '-'
  if (ms < 1000) return `${ms}ms`
  if (ms < 60000) return `${(ms / 1000).toFixed(1)}s`
  const m = Math.floor(ms / 60000)
  const s = Math.round((ms % 60000) / 1000)
  return `${m}m${String(s).padStart(2, '0')}s`
}

export function tail(file, lines = 30) {
  try {
    const all = fs.readFileSync(file, 'utf8').split('\n')
    return all.slice(Math.max(0, all.length - lines)).join('\n')
  } catch {
    return ''
  }
}

export const color = (() => {
  const on = process.stdout.isTTY && !process.env.NO_COLOR
  const wrap = (code) => (s) => (on ? `\x1b[${code}m${s}\x1b[0m` : String(s))
  return { dim: wrap(2), red: wrap(31), green: wrap(32), yellow: wrap(33), cyan: wrap(36), bold: wrap(1) }
})()

export function parseArgs(argv) {
  const flags = {}
  const rest = []
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i]
    if (!a.startsWith('--')) {
      rest.push(a)
      continue
    }
    const key = a.slice(2)
    const next = argv[i + 1]
    if (next === undefined || next.startsWith('--')) {
      flags[key] = true
    } else {
      flags[key] = next
      i++
    }
  }
  return { flags, rest }
}
