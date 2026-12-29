#!/usr/bin/env node
// Lint: forbid literal absolute filesystem paths in tracked text files.
// Portable: Node >= 20, stdlib only, same behavior on Linux and macOS.
// Allowed forms: ~/..., $HOME/..., ${HOME}/..., {{ .chezmoi.homeDir }}, PATH lookups.
// Structural exemptions: shebang line, dev device nodes, URL schemes, canonical OS-owned
// roots (usr, bin, etc, var, tmp, proc, sys, ...). Home dirs, Windows drive paths and
// non-canonical roots (opt, ...) are violations unless annotated.
// Everything else needs an inline "abs-path-allow: <reason>" comment or an allowlist entry.
import { execFileSync } from 'node:child_process'
import fs from 'node:fs'
import path from 'node:path'

const SLASH = '/'
const BS = String.fromCharCode(92)
const MARKER = 'abs-path-allow:'
const PLATFORMS = new Set(['any', 'linux', 'darwin', 'windows', 'remote'])
const ENTRY_KEYS = new Set(['file', 'match', 'platform', 'reason'])
const ROOTS = new Set([
  'home',
  'Users',
  'usr',
  'bin',
  'sbin',
  'etc',
  'opt',
  'var',
  'tmp',
  'private',
  'Applications',
  'Library',
  'System',
  'Volumes',
  'dev',
  'proc',
  'sys',
  'mnt',
  'media',
  'root',
  'run',
  'srv',
  'nix',
  'boot',
  'lib',
  'lib64',
])
const DEV_OK = new Set(['null', 'zero', 'full', 'random', 'urandom', 'stdin', 'stdout', 'stderr', 'tty', 'pts'])
// Canonical OS-owned locations: same meaning on every machine, not user/device specific.
const STD_ROOTS = new Set([
  'usr',
  'bin',
  'sbin',
  'etc',
  'var',
  'tmp',
  'lib',
  'lib64',
  'boot',
  'mnt',
  'media',
  'srv',
  'run',
  'proc',
  'sys',
  'dev',
  'nix',
  'Applications',
  'Library',
  'System',
  'Volumes',
  'private',
])
const BINARY_EXT = new Set([
  '.age',
  '.png',
  '.jpg',
  '.jpeg',
  '.webp',
  '.gif',
  '.ico',
  '.bmp',
  '.pdf',
  '.zip',
  '.gz',
  '.xz',
  '.zst',
  '.lz4',
  '.woff',
  '.woff2',
  '.ttf',
  '.otf',
  '.so',
  '.dylib',
  '.o',
  '.a',
  '.db',
])
const TEMPLATE_RE = new RegExp('\\{\\{[\\s\\S]*?\\}\\}', 'g')
const URL_RE = new RegExp('[A-Za-z][A-Za-z0-9+.-]*:' + SLASH + SLASH + '[^\\s"\'`<>()]+', 'g')
const CONTROL_RE = /^(if|else|end|range|with|define|template|block)\b/
const PATH_VAR_RE = new RegExp(
  'chezmoi\\.(homeDir|home|configDir|sourceDir)|env\\s+["\']HOME["\']|\\$HOME',
)
const CAND_RE = new RegExp(
  '(?<![A-Za-z0-9_.~:$}%)\\]\\]/\\\\])' +
    SLASH +
    '[A-Za-z0-9._+@-]+(?:' +
    SLASH +
    '[A-Za-z0-9._+@-]+)*',
  'g',
)
const WIN_RE = new RegExp('(^|[^A-Za-z0-9_(' + BS + BS + '-])[A-Za-z]:[\\\\/][^\\s"\'`]+', 'g')

function die(message) {
  process.stderr.write(`lint-abs-paths: ${message}\n`)
  process.exit(2)
}

function parseArgv(argv) {
  const opts = { root: null, allowlist: null, files: null, json: false, report: false, help: false }
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i]
    if (a === '--json') opts.json = true
    else if (a === '--report') opts.report = true
    else if (a === '--help' || a === '-h') opts.help = true
    else if (a === '--root') {
      if (!argv[i + 1]) die('--root needs a value')
      opts.root = argv[++i]
    } else if (a === '--allowlist') {
      if (!argv[i + 1]) die('--allowlist needs a value')
      opts.allowlist = argv[++i]
    } else if (a === '--files') {
      const list = []
      while (argv[i + 1] !== undefined && !argv[i + 1].startsWith('--')) list.push(argv[++i])
      if (!list.length) die('--files needs at least one path')
      opts.files = list
    } else die(`unknown argument: ${a}`)
  }
  return opts
}

function usage() {
  process.stdout.write(`usage: node scripts/tests/lint-abs-paths.mjs [options]

options:
  --root <dir>       repo root (default: git toplevel of cwd)
  --files a b        only check these repo-relative files (pre-commit mode)
  --allowlist <file> allowlist JSON (default: scripts/tests/abs-path-allowlist.json under root)
  --report           print grouped stats instead of failing
  --json             machine-readable output
  -h, --help         this help
`)
}

function resolveRoot(explicit) {
  if (explicit) return path.resolve(explicit)
  try {
    return execFileSync('git', ['rev-parse', '--show-toplevel'], { encoding: 'utf8' }).trim()
  } catch {
    die('not inside a git repository (use --root)')
  }
}

function loadAllowlist(root, explicit) {
  const file = explicit
    ? path.resolve(explicit)
    : path.join(root, 'scripts', 'tests', 'abs-path-allowlist.json')
  if (!fs.existsSync(file)) {
    if (explicit) die(`allowlist not found: ${explicit}`)
    return { file: null, entries: [] }
  }
  let parsed
  try {
    parsed = JSON.parse(fs.readFileSync(file, 'utf8'))
  } catch (err) {
    die(`cannot parse allowlist ${file}: ${err.message}`)
  }
  if (!parsed || !Array.isArray(parsed.entries)) die(`allowlist must have an "entries" array: ${file}`)
  const entries = parsed.entries.map((e, i) => {
    if (!e || typeof e !== 'object' || Array.isArray(e)) die(`allowlist entry #${i} must be an object`)
    for (const k of Object.keys(e)) {
      if (!ENTRY_KEYS.has(k)) die(`allowlist entry #${i} has unknown key "${k}"`)
    }
    if (typeof e.file !== 'string' || !e.file.trim()) die(`allowlist entry #${i} needs a non-empty "file"`)
    if (e.file.includes('*')) die(`allowlist entry #${i}: wildcards are not allowed in "file"`)
    if (e.file.startsWith(SLASH)) die(`allowlist entry #${i}: "file" must be repo-relative`)
    if (typeof e.match !== 'string' || !e.match.trim()) die(`allowlist entry #${i} needs a non-empty "match"`)
    if (!PLATFORMS.has(e.platform)) die(`allowlist entry #${i}: invalid platform "${e.platform}"`)
    if (typeof e.reason !== 'string' || !e.reason.trim())
      die(`allowlist entry #${i} needs a non-empty "reason"`)
    return { file: e.file.replace(/^\.\//, ''), match: e.match, platform: e.platform, reason: e.reason, used: 0 }
  })
  return { file: path.relative(root, file).split(path.sep).join(SLASH), entries }
}

function listFiles(root, explicitFiles) {
  if (explicitFiles) return explicitFiles.map((f) => f.replace(/^\.\//, '').split(path.sep).join(SLASH))
  let out
  try {
    out = execFileSync('git', ['-C', root, 'ls-files', '-z'], { encoding: 'utf8', maxBuffer: 64 * 1024 * 1024 })
  } catch (err) {
    die(`git ls-files failed: ${err.message}`)
  }
  return out.split('\0').filter(Boolean)
}

function maskTemplates(text) {
  return text.replace(TEMPLATE_RE, (block) => {
    const inner = block.slice(2, -2).trim()
    if (CONTROL_RE.test(inner)) return block.replace(/[^\n]/g, ' ')
    if (PATH_VAR_RE.test(inner)) return block.replace(/[^\n]/g, 'X')
    return inner
  })
}

function isExemptDev(token) {
  const devPrefix = SLASH + 'dev' + SLASH
  if (!token.startsWith(devPrefix)) return false
  const leaf = token.slice(devPrefix.length).split(SLASH)[0]
  return DEV_OK.has(leaf)
}

function isPathLike(token) {
  const segs = token.slice(1).split(SLASH)
  if (!ROOTS.has(segs[0])) return false
  return !STD_ROOTS.has(segs[0])
}

function hintFor(token) {
  const homePrefix = SLASH + 'home' + SLASH
  const macPrefix = SLASH + 'Users' + SLASH
  if (token.startsWith(homePrefix) || token.startsWith(macPrefix)) {
    return 'use ~, $HOME or a chezmoi template variable instead'
  }
  return 'use a HOME-relative path, PATH lookup or template variable, or add an allowlist entry with reason+platform'
}

function lineAt(raw, index) {
  let line = 1
  for (let i = 0; i < index && i < raw.length; i++) if (raw.charCodeAt(i) === 10) line++
  return line
}

const opts = parseArgv(process.argv.slice(2))
if (opts.help) {
  usage()
  process.exit(0)
}
const root = resolveRoot(opts.root)
const allow = loadAllowlist(root, opts.allowlist)
const allowRel = allow.file
const files = listFiles(root, opts.files)
const subsetMode = Boolean(opts.files)
const violations = []
const prefixCounts = new Map()
let scanned = 0
let skippedBinary = 0

for (const rel of files) {
  if (rel === allowRel) continue
  const abs = path.join(root, rel)
  let stat
  try {
    stat = fs.statSync(abs)
  } catch {
    continue
  }
  if (!stat.isFile()) continue
  if (BINARY_EXT.has(path.extname(rel).toLowerCase())) {
    skippedBinary += 1
    continue
  }
  const buf = fs.readFileSync(abs)
  if (buf.subarray(0, 8000).includes(0)) {
    skippedBinary += 1
    continue
  }
  const raw = buf.toString('utf8')
  scanned += 1

  const maskedWhole = maskTemplates(raw)
  const rawLines = raw.split('\n')
  const lines = maskedWhole.split('\n')

  for (let li = 0; li < lines.length; li++) {
    const originalLine = rawLines[li] ?? ''
    if (li === 0 && originalLine.startsWith('#!')) continue

    const markerIdx = lines[li].indexOf(MARKER)
    if (markerIdx !== -1) {
      const reason = lines[li].slice(markerIdx + MARKER.length).trim()
      if (!reason) {
        violations.push({
          file: rel,
          line: li + 1,
          col: markerIdx + 1,
          token: MARKER,
          kind: 'marker',
          hint: 'write a reason after the colon: abs-path-allow: <reason>',
        })
      }
      continue
    }

    let line = lines[li].split('file://' + SLASH).join('file: /')
    line = line.replace(URL_RE, (m) => ' '.repeat(m.length))

    const found = []
    for (const m of line.matchAll(CAND_RE)) {
      const token = m[0]
      if (isExemptDev(token) || !isPathLike(token)) continue
      found.push({ token, col: m.index + 1 })
    }
    for (const m of line.matchAll(WIN_RE)) {
      const token = m[0].slice(m[1].length).trim()
      if (token.indexOf(':', 2) !== -1) continue
      found.push({ token, col: m.index + m[1].length + 1 })
    }

    for (const { token, col } of found) {
      const entry = allow.entries.find(
        (e) => e.file === rel && token.includes(e.match),
      )
      if (entry) {
        entry.used += 1
        continue
      }
      const seg = token.slice(1).split(SLASH)[0]
      prefixCounts.set(seg, (prefixCounts.get(seg) || 0) + 1)
      violations.push({
        file: rel,
        line: li + 1,
        col,
        token,
        kind: 'path',
        hint: hintFor(token),
      })
    }
  }
}

const stale = subsetMode ? [] : allow.entries.filter((e) => e.used === 0)
const ok = violations.length === 0 && stale.length === 0

if (opts.json) {
  process.stdout.write(
    JSON.stringify(
      {
        ok,
        root,
        filesScanned: scanned,
        skippedBinary,
        violations,
        staleAllowlist: stale.map((e) => ({ file: e.file, match: e.match, platform: e.platform, reason: e.reason })),
        allowlist: allowRel,
        allowlistEntries: allow.entries.length,
        allowlistMatched: allow.entries.filter((e) => e.used > 0).length,
      },
      null,
      2,
    ) + '\n',
  )
} else if (opts.report) {
  const byFile = new Map()
  for (const v of violations) byFile.set(v.file, (byFile.get(v.file) || 0) + 1)
  process.stdout.write(`lint-abs-paths report (${root})\n`)
  process.stdout.write(`files scanned: ${scanned}, binary skipped: ${skippedBinary}\n`)
  process.stdout.write(`violations: ${violations.length} in ${byFile.size} file(s)\n`)
  process.stdout.write('top first-segments:\n')
  for (const [seg, n] of [...prefixCounts].sort((a, b) => b[1] - a[1]).slice(0, 20)) {
    process.stdout.write(`  ${String(n).padStart(4)}  ${SLASH}${seg}\n`)
  }
  process.stdout.write('files:\n')
  for (const [file, n] of [...byFile].sort((a, b) => b[1] - a[1] || a[0].localeCompare(b[0]))) {
    process.stdout.write(`  ${String(n).padStart(4)}  ${file}\n`)
  }
  if (stale.length) process.stdout.write(`stale allowlist entries: ${stale.length}\n`)
} else {
  for (const v of violations) {
    const loc = `${v.file}:${v.line}:${v.col}`
    if (v.kind === 'marker') process.stdout.write(`error ${loc}  ${v.token}  — ${v.hint}\n`)
    else process.stdout.write(`error ${loc}  ${v.token}  — ${v.hint}\n`)
  }
  for (const e of stale) {
    process.stdout.write(`error ${e.file}  stale allowlist entry for "${e.match}" (no longer matches; remove it)\n`)
  }
  process.stdout.write(
    `lint-abs-paths: ${scanned} file(s) scanned, ${violations.length} violation(s), ` +
      `${stale.length} stale allowlist entr(ies), ` +
      `${allow.entries.filter((e) => e.used > 0).length}/${allow.entries.length} allowlist entr(ies) used\n`,
  )
}

if (!opts.report) process.exit(ok ? 0 : 1)
process.exit(0)
