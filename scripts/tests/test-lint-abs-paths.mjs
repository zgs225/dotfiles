#!/usr/bin/env node
// Self-test for lint-abs-paths.mjs. Builds fixtures in temp dirs at runtime so
// deliberate violations never live in the repository.
import fs from 'node:fs'
import os from 'node:os'
import path from 'node:path'
import { fileURLToPath } from 'node:url'
import { execFileSync, spawnSync } from 'node:child_process'

const LINT = fileURLToPath(new URL('./lint-abs-paths.mjs', import.meta.url))
const SL = String.fromCharCode(47)
const BS = String.fromCharCode(92)
const abs = (...parts) => SL + parts.join(SL)
const winAbs = (...parts) => 'C:' + BS + parts.join(BS)
const SHEBANG = ['#', '!', abs('opt', 'tool', 'bin', 'run')].join('')

let failed = 0
let passed = 0

function check(name, cond, detail = '') {
  if (cond) {
    passed += 1
    process.stdout.write(`ok   ${name}\n`)
  } else {
    failed += 1
    process.stdout.write(`FAIL ${name}${detail ? ` — ${detail}` : ''}\n`)
  }
}

function makeRepo() {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'abs-lint-'))
  execFileSync('git', ['-C', dir, 'init', '-q'])
  return dir
}

function writeFile(dir, rel, content) {
  const abs = path.join(dir, rel)
  fs.mkdirSync(path.dirname(abs), { recursive: true })
  fs.writeFileSync(abs, content)
}

function gitAdd(dir) {
  execFileSync('git', ['-C', dir, 'add', '-A'])
}

function run(dir, args = []) {
  const res = spawnSync(process.execPath, [LINT, '--root', dir, ...args], { encoding: 'utf8' })
  let json = null
  if (args.includes('--json') && res.stdout) {
    try {
      json = JSON.parse(res.stdout)
    } catch {
      json = null
    }
  }
  return { status: res.status, stdout: res.stdout || '', stderr: res.stderr || '', json }
}

function withRepo(fn) {
  const dir = makeRepo()
  try {
    return fn(dir)
  } finally {
    fs.rmSync(dir, { recursive: true, force: true })
  }
}

// 1. clean constructs pass
withRepo((dir) => {
  writeFile(
    dir,
    'dot_clean.sh',
    [
      SHEBANG + ' bash',
      '# allowed forms and exemptions',
      'cat ~/.config/foo',
      'echo "$HOME/x" "${HOME}/y"',
      '{{ .chezmoi.homeDir }}/.config/z',
      'curl https://example.com/a/b',
      'echo $((10 ' + SL + ' 2))',
      'printf x > ' + abs('dev', 'null'),
      '',
    ].join('\n'),
  )
  writeFile(dir, 'dot_tpl.tmpl', '{{- if .isMacOS -}}{{ .chezmoi.homeDir }}/.config/app{{- end -}}\n')
  gitAdd(dir)
  const r = run(dir, ['--json'])
  check('clean constructs pass', r.status === 0 && r.json?.violations.length === 0, r.stdout + r.stderr)
})

// 2. home-dir paths flagged
withRepo((dir) => {
  const bad = abs('home', 'someone', 'secret')
  writeFile(dir, 'dot_bad.sh', `open ${bad}\n`)
  gitAdd(dir)
  const r = run(dir, ['--json'])
  const v = r.json?.violations || []
  check('linux home path flagged', r.status === 1 && v.length === 1 && v[0].token === bad, r.stdout)
  const rText = run(dir)
  check('text output has file:line:col', /dot_bad\.sh:1:6/.test(rText.stdout), rText.stdout)
})

// 3. macOS home path flagged
withRepo((dir) => {
  const bad = abs('Users', 'someone', 'file')
  writeFile(dir, 'dot_mac.sh', `cat ${bad}\n`)
  gitAdd(dir)
  const r = run(dir, ['--json'])
  check('macOS home path flagged', r.status === 1 && r.json?.violations[0]?.token === bad, r.stdout)
})

// 4. file URL with absolute path flagged
withRepo((dir) => {
  const bad = 'file://' + abs('home', 'u', 'f')
  writeFile(dir, 'note.md', `see ${bad}\n`)
  gitAdd(dir)
  const r = run(dir, ['--json'])
  const v = r.json?.violations || []
  check('file URL absolute path flagged', r.status === 1 && v.length === 1 && v[0].token === abs('home', 'u', 'f'), r.stdout)
})

// 5. non-canonical root and Windows drive path flagged; prompt escape is not
withRepo((dir) => {
  writeFile(dir, 'tool.py', `p = "${abs('opt', 'myapp', 'bin')}"\n`)
  writeFile(dir, 'win.lua', `local p = '${winAbs('Users', 'kevin', 'bash.exe')}'\n`)
  writeFile(dir, 'esc.zsh', '  # comment j:' + BS + 'n: is a zsh escape\n')
  gitAdd(dir)
  const r = run(dir, ['--json'])
  const tokens = (r.json?.violations || []).map((v) => v.token)
  check('non-canonical opt path flagged', tokens.includes(abs('opt', 'myapp', 'bin')), r.stdout)
  check('windows drive path flagged', tokens.some((t) => t.startsWith('C:' + BS)), r.stdout)
  check('prompt escape not flagged', !tokens.some((t) => t.startsWith('j:')), r.stdout)
})

// 6. allowlist entries match / stale detection / subset mode
withRepo((dir) => {
  const opt = abs('opt', 'myapp', 'bin', 'x')
  writeFile(dir, 'dot_app.sh', `exec ${opt} "$@"\n`)
  writeFile(
    dir,
    'scripts/tests/abs-path-allowlist.json',
    JSON.stringify(
      {
        entries: [
          { file: 'dot_app.sh', match: abs('opt', 'myapp'), platform: 'linux', reason: 'app install dir' },
        ],
      },
      null,
      2,
    ) + '\n',
  )
  gitAdd(dir)
  const ok = run(dir, ['--json'])
  check(
    'allowlist entry permits path',
    ok.status === 0 && ok.json?.allowlistMatched === 1 && ok.json?.violations.length === 0,
    ok.stdout,
  )

  writeFile(dir, 'dot_clean.sh', 'echo ok\n')
  gitAdd(dir)
  const subset = run(dir, ['--files', 'dot_clean.sh'])
  check('subset mode ignores unused allowlist entries', subset.status === 0, subset.stdout)
  fs.rmSync(path.join(dir, 'dot_app.sh'))
  gitAdd(dir)
  const stale = run(dir, ['--json'])
  check(
    'stale allowlist entry fails full run',
    stale.status === 1 && stale.json?.staleAllowlist.length === 1 && stale.json?.violations.length === 0,
    stale.stdout,
  )
})

// 7. inline marker requires a reason
withRepo((dir) => {
  const opt = abs('opt', 'tool', 'bin')
  writeFile(dir, 'dot_ok.sh', `run ${opt}  # abs-path-allow: tool lives here\n`)
  writeFile(dir, 'dot_bad.sh', `run ${opt}  # abs-path-allow:\n`)
  gitAdd(dir)
  const r = run(dir, ['--json'])
  const v = r.json?.violations || []
  check(
    'inline marker with reason allows, missing reason flags',
    r.status === 1 && v.length === 1 && v[0].file === 'dot_bad.sh' && v[0].kind === 'marker',
    r.stdout,
  )
})

// 8. template control blocks and actions are still scanned
withRepo((dir) => {
  const opt = abs('opt', 'app', 'bin')
  writeFile(dir, 'dot_tpl.tmpl', '{{ if .isMacOS }}' + opt + '{{ end }}\n{{ $_ := set $x "' + abs('opt', 'y', 'z') + '" }}\n')
  gitAdd(dir)
  const r = run(dir, ['--json'])
  const tokens = (r.json?.violations || []).map((v) => v.token)
  check('template literal paths flagged', tokens.includes(opt) && tokens.includes(abs('opt', 'y', 'z')), r.stdout)
})

// 9. broken allowlist schema fails loud (exit 2)
withRepo((dir) => {
  writeFile(dir, 'dot_clean.sh', 'echo ok\n')
  writeFile(dir, 'scripts/tests/abs-path-allowlist.json', JSON.stringify({ entries: [{ file: 'dot_clean.sh' }] }))
  gitAdd(dir)
  const r = run(dir)
  check('invalid allowlist exits 2', r.status === 2, `${r.status} ${r.stderr}`)
})

// 10. binary files are skipped
withRepo((dir) => {
  const bad = Buffer.from(abs('home', 'x', 'y'))
  writeFile(dir, 'blob.dat', Buffer.concat([Buffer.from([0, 1, 2]), bad]))
  gitAdd(dir)
  const r = run(dir, ['--json'])
  check('binary file skipped', r.status === 0 && r.json?.skippedBinary === 1, r.stdout)
})

// 11. --files limits scanning
withRepo((dir) => {
  writeFile(dir, 'good.txt', 'ok\n')
  writeFile(dir, 'bad.txt', abs('home', 'u', 'x') + '\n')
  gitAdd(dir)
  const good = run(dir, ['--files', 'good.txt'])
  const bad = run(dir, ['--files', 'bad.txt'])
  check('--files subset limits scanning', good.status === 0 && bad.status === 1, `${good.status}/${bad.status}`)
})

// 12. unknown argument fails loud
withRepo((dir) => {
  const r = run(dir, ['--nope'])
  check('unknown argument exits 2', r.status === 2, `${r.status} ${r.stderr}`)
})

process.stdout.write(`\ntest-lint-abs-paths: ${passed} passed, ${failed} failed\n`)
process.exit(failed ? 1 : 0)
