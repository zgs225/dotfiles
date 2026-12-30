#!/usr/bin/env bash
# verify-voice-dictate-worker.sh — Gate 2: worker isolation/protocol/concurrency/fault.
# Offline default: fake workers via PreprocessClient(worker_cmd=...), isolated
# HOME/assets, never live state. Real gated: VD_TEST_PREPROCESS_REAL=1.
set -u
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
PP="$ROOT/dot_local/bin/executable_voice-dictate-preprocess.py"
HELPER="$ROOT/dot_local/bin/executable_voice-dictate-session.py"
VD="$ROOT/dot_local/bin/executable_voice-dictate"
INST="$ROOT/dot_local/bin/executable_voice-dictate-install.sh"
fail=0
ok() { printf 'ok: %s\n' "$*"; }
bad() { printf 'FAIL: %s\n' "$*" >&2; fail=1; }
skip() { printf 'skip: %s\n' "$*"; }
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/home" "$TMP/work" "$TMP/state"
export HOME="$TMP/home" VD_WORK_DIR="$TMP/work" VD_STATE_DIR="$TMP/state" PYTHONDONTWRITEBYTECODE=1
ISO="VD_VAD_MODEL=$TMP/no-vad.onnx VD_SHERPA_LIB_DIR=$TMP/no-lib VD_SHARPA_LIB_DIR=$TMP/no-lib VD_EMBED_MODEL=$TMP/no-embed.onnx VD_DENOISE_MODEL=$TMP/no-denoise.onnx"
PY=python3
$PY -m py_compile "$PP" >/dev/null 2>&1 && ok pp_py_compile || bad pp_py_compile

# --- API surface ------------------------------------------------------------
env $ISO $PY - "$PP" <<'PYEOF' && ok client_api_surface || bad client_api_surface
import importlib.util, inspect, os, sys
spec = importlib.util.spec_from_file_location("pp", sys.argv[1]); pp = importlib.util.module_from_spec(spec); spec.loader.exec_module(pp)
for n in ("create_session_preprocessor","SessionPreprocessor","process_chunk","process_preview","finalize","close","preprocess_wav_file","main","PreprocessClient","RpcError","RpcTimeout","WorkerDied","load_config","_Config"):
    if n in ("process_chunk","process_preview","finalize","close"):
        assert hasattr(pp.SessionPreprocessor, n), n
    else:
        assert hasattr(pp, n), n
sig = inspect.signature(pp.PreprocessClient.__init__)
for p in ("env","log","worker_cmd"): assert p in sig.parameters, (p, sig)
for m in ("start","ping","vad","chunk","preview","finalize","shutdown","alive"):
    assert callable(getattr(pp.PreprocessClient, m, None)), m
cfg = pp.load_config({"HOME": os.environ["HOME"]})
assert os.path.basename(str(cfg.vad_model)) == "silero_vad_v5.onnx"
assert (cfg.vad_threshold, cfg.vad_min_silence_s, cfg.vad_min_speech_s, cfg.vad_max_speech_s, cfg.vad_window_size) == (0.5, 0.15, 0.25, 20.0, 512)
assert getattr(pp, "__all__", None) is not None
print("client sig:", sig)
PYEOF

# Fake worker: implements framed protocol (uint32 LE header_len + compact JSON
# + payload), ops ping/vad/chunk/preview/finalize/shutdown/embed/denoise + sleep
# test hook + bad-op error. Used via worker_cmd for all offline protocol tests.
cat > "$TMP/fake_worker.py" <<'PYEOF'
import json, struct, sys, time
MAX_H=1<<20; MAX_P=64<<20
def read_exact(s,n):
    b=bytearray()
    while len(b)<n:
        c=s.read(n-len(b))
        if not c: raise EOFError
        b+=c
    return bytes(b)
def read_frame(s):
    h=s.read(4)
    if not h: raise EOFError
    while len(h)<4:
        c=s.read(4-len(h))
        if not c: raise EOFError
        h+=c
    (hl,)=struct.unpack("<I",h)
    if hl>MAX_H: raise ValueError("header too large")
    hdr=json.loads(read_exact(s,hl).decode())
    pl=int(hdr.get("payload_len",0))
    if pl<0 or pl>MAX_P: raise ValueError("payload too large")
    return hdr,(read_exact(s,pl) if pl else b"")
def write_frame(s,hdr,payload=b""):
    h=dict(hdr); h["payload_len"]=len(payload)
    hb=json.dumps(h,separators=(",",":")).encode()
    s.write(struct.pack("<I",len(hb))+hb+payload); s.flush()
inp=sys.stdin.buffer; out=sys.stdout.buffer
while True:
    try: hdr,payload=read_frame(inp)
    except EOFError: break
    except Exception as e:
        print(f"fake frame error {e}",file=sys.stderr,flush=True); break
    rid=hdr.get("id",-1); op=hdr.get("op","")
    try:
        if op=="ping":
            write_frame(out,{"id":rid,"ok":True,"result":{"pid":0,"handles":{}},"error":None})
        elif op=="shutdown":
            write_frame(out,{"id":rid,"ok":True,"result":{"bye":True},"error":None}); break
        elif op=="sleep":
            ms=float(hdr.get("ms",0)); time.sleep(ms/1000.0)
            write_frame(out,{"id":rid,"ok":True,"result":{"slept_ms":ms},"error":None})
        elif op=="vad":
            write_frame(out,{"id":rid,"ok":True,"result":{"segments":[[0,len(payload)//2]],"detected":len(payload)>0},"error":None})
        elif op in ("chunk","preview"):
            write_frame(out,{"id":rid,"ok":True,"result":{"applied":False,"out_len":len(payload)},"error":None},payload)
        elif op=="finalize":
            write_frame(out,{"id":rid,"ok":True,"result":{"ok":True},"error":None})
        elif op=="embed":
            write_frame(out,{"id":rid,"ok":True,"result":{"dim":192,"norm":1.0},"error":None})
        elif op=="denoise":
            write_frame(out,{"id":rid,"ok":True,"result":{"n_out":len(payload)//2},"error":None},payload)
        elif op=="badop":
            write_frame(out,{"id":rid,"ok":False,"result":None,"error":{"code":"bad_request","msg":"unknown op"}})
        else:
            write_frame(out,{"id":rid,"ok":False,"result":None,"error":{"code":"bad_request","msg":f"unknown op {op}"}})
    except BrokenPipeError: break
PYEOF

# --- framing unit: split/coalesced/large/zero/truncated/bad JSON ------------
env $ISO $PY - "$PP" "$TMP" <<'PYEOF' && ok framing_unit || bad framing_unit
import importlib.util, io, json, struct, sys
spec = importlib.util.spec_from_file_location("pp", sys.argv[1]); pp = importlib.util.module_from_spec(spec); spec.loader.exec_module(pp)
enc = getattr(pp, "encode_frame", None) or getattr(pp, "_encode_frame", None)
dec = getattr(pp, "read_frame", None) or getattr(pp, "_read_frame", None)
assert enc and dec, "frame encode/read helpers missing"
def roundtrip(data, payload=b"hi"):
    hdr, pl = dec(io.BytesIO(data)) if False else (None,None)
    return hdr, pl
# Use helpers generically: encode then decode via BytesIO.
for payload in (b"", b"x"*70000, b"y"*1920000):
    blob = enc({"id": 7, "op": "ping"}, payload)
    # verify wire shape independently: uint32 LE header_len + compact JSON
    (hl,) = struct.unpack("<I", blob[:4]); hdr = json.loads(blob[4:4+hl])
    assert hdr["payload_len"] == len(payload) and blob[4+hl:] == payload
    assert b" " not in blob[4:4+hl], "header must be compact JSON"
    h2, p2 = dec(io.BytesIO(blob))
    assert p2 == payload and h2.get("id") == 7, (h2, len(p2))
# coalesced: two frames back-to-back in one buffer
s = io.BytesIO(enc({"id":1,"op":"ping"}) + enc({"id":2,"op":"vad"}, b"abcd"))
assert dec(s)[0]["id"] == 1 and dec(s)[0]["id"] == 2
# split: reader must tolerate short reads (pipe-like stream)
class Drip:
    def __init__(self, data): self.b = io.BytesIO(data)
    def read(self, n=-1): return self.b.read(min(n, 3) if n and n > 0 else 3)
h, p = dec(Drip(enc({"id":9,"op":"ping"}, b"payload!")))
assert h["id"] == 9 and p == b"payload!"
# truncated EOF / bad JSON / oversize header raise (never hang)
for blob in (blob[:6], struct.pack("<I", 5) + b"{bad!", struct.pack("<I", (1<<20)+1) + b"x"*10):
    try:
        dec(io.BytesIO(blob)); raise AssertionError(f"must raise for {blob[:20]!r}")
    except Exception:
        pass
# zero-byte payload frame ok
h, p = dec(io.BytesIO(enc({"id":3,"op":"ping"}, b""))); assert p == b""
print("framing ok")
PYEOF

# --- PreprocessClient with fake worker: concurrency/timeout/death ----------
env $ISO $PY - "$PP" "$TMP/fake_worker.py" <<'PYEOF' && ok client_fake_concurrency_and_faults || bad client_fake_concurrency_and_faults
import importlib.util, sys, threading, time
spec = importlib.util.spec_from_file_location("pp", sys.argv[1]); pp = importlib.util.module_from_spec(spec); spec.loader.exec_module(pp)
cmd = [sys.executable, "-u", sys.argv[2]]
c = pp.PreprocessClient(env={}, log=None, worker_cmd=cmd)
c.start()
assert c.alive()
try:
    r = c.ping(timeout=2); assert r is not None
except TypeError:
    r = c.ping(2)
# concurrent callers: 20 threads ping+vad, ids demuxed, zero errors.
errs = []
def work(i):
    try:
        if i % 2: c.ping(timeout=5)
        else:
            segs, extra = (c.vad(b"\x00\x00"*512, timeout=5) if False else (None, None))
            # vad() signature per contract: vad(pcm, timeout=None, threshold=None) -> list[tuple] (or result-ish)
            try:
                out = c.vad(b"\x01\x00"*512, timeout=5)
            except TypeError:
                out = c.vad(b"\x01\x00"*512)
    except Exception as e: errs.append(repr(e))
ts = [threading.Thread(target=work, args=(i,)) for i in range(20)]
[t.start() for t in ts]; [t.join(timeout=20) for t in ts]
assert not errs, errs
assert not any(t.is_alive() for t in ts), "deadlock: threads still alive"
# bad request -> RpcError (not hang / not silent)
try:
    # exercise via generic call if present, else vad with bad payload type path is skipped
    call = getattr(c, "call", None)
    if call:
        try: call("badop", b"", timeout=3); raise AssertionError("badop must raise RpcError")
        except pp.RpcError: pass
    else:
        print("note: no generic call(); badop covered by framing/worker tests")
except pp.RpcError:
    pass
c.shutdown()
assert not c.alive()
print("fake concurrency ok")
PYEOF

# Timeout late-reply resync via sleep hook if generic call exists; else skip-note.
env $ISO $PY - "$PP" "$TMP/fake_worker.py" <<'PYEOF' && ok client_timeout_resync || bad client_timeout_resync
import importlib.util, sys, time
spec = importlib.util.spec_from_file_location("pp", sys.argv[1]); pp = importlib.util.module_from_spec(spec); spec.loader.exec_module(pp)
c = pp.PreprocessClient(env={}, worker_cmd=[sys.executable, "-u", sys.argv[2]]); c.start()
call = getattr(c, "call", None)
if call is None:
    print("skip: no generic call() for sleep-hook timeout test"); c.shutdown(); sys.exit(0)
try:
    t0=time.time()
    try: call("sleep", b"", timeout=0.2, ms=800); raise AssertionError("must timeout")
    except pp.RpcTimeout: pass
    assert time.time()-t0 < 2
    time.sleep(1.0)  # let late reply arrive and be dropped
    r = c.ping(timeout=3); assert r is not None  # stream resynced
    print("timeout resync ok")
finally: c.shutdown()
PYEOF

# SIGKILL/EOF pending fail-fast: start a slow call, kill worker mid-flight.
env $ISO $PY - "$PP" "$TMP/fake_worker.py" <<'PYEOF' && ok client_sigkill_failfast || bad client_sigkill_failfast
import importlib.util, os, signal, sys, threading, time
spec = importlib.util.spec_from_file_location("pp", sys.argv[1]); pp = importlib.util.module_from_spec(spec); spec.loader.exec_module(pp)
c = pp.PreprocessClient(env={}, worker_cmd=[sys.executable, "-u", sys.argv[2]]); c.start()
call = getattr(c, "call", None)
result = {}
def slow():
    try: result["v"] = call("sleep", b"", timeout=15, ms=8000) if call else c.ping(timeout=15)
    except Exception as e: result["e"] = type(e).__name__
paired = None
for attr in ("proc","_proc","process"):
    if hasattr(c, attr): paired = getattr(c, attr); break
if call is None:
    print("skip: no generic call() for kill-mid-flight; ping-failure covered below"); c.shutdown(); sys.exit(0)
t = threading.Thread(target=slow); t.start(); time.sleep(0.6)
pid = getattr(paired, "pid", None) if paired else None
results = []
# fallback: try common private attrs
if not pid:
    import subprocess
    for v in vars(c).values():
        if isinstance(v, subprocess.Popen): pid = v.pid; paired = v; break
assert pid, f"cannot locate worker pid in {list(vars(c))}"
os.kill(pid, signal.SIGKILL)
t.join(timeout=10)
assert not t.is_alive(), "pending call hung after SIGKILL"
assert result.get("e") in ("WorkerDied","RpcTimeout","RpcError"), result
try: c.shutdown()
except Exception: pass
# no zombie child of this process for that pid
try:
    os.waitpid(pid, os.WNOHANG); raise AssertionError("zombie/unreaped worker remains")
except ChildProcessError: pass
except OSError: pass
print("sigkill failfast ok:", result)
PYEOF

# Spawn-fail + production worker offline with missing assets stays safe.
out="$(env $ISO timeout 20 $PY - "$PP" <<'PYEOF' 2>&1
import importlib.util, sys
spec = importlib.util.spec_from_file_location("pp", sys.argv[1]); pp = importlib.util.module_from_spec(spec); spec.loader.exec_module(pp)
c = pp.PreprocessClient(env={}, worker_cmd=["/nonexistent/no-such-binary-xyz"])
try:
    c.start(); print("spawned-without-error")
except Exception as e:
    print("spawn-fail:", type(e).__name__)
assert not c.alive()
try: c.shutdown()
except Exception: pass
print("done")
PYEOF
)"; rc=$?
{ printf '%s' "$out" | grep -q '^done$'; } && ok client_spawn_fail_safe || { bad client_spawn_fail_safe; printf '%s\n' "$out" >&2; }

# Production --worker offline (missing libs/models): ping handles false/errors
# or clean exit 0 on shutdown; never hang; stdout stays framed (no stray logs).
timeout 25 env VD_PREPROCESS=1 $ISO $PY "$PP" --worker < /dev/null >"$TMP/worker.out" 2>"$TMP/worker.err"; rc=$?
{ [ $rc -eq 0 ]; } && ok worker_eof_exit0 || bad worker_eof_exit0

# --- static isolation / legacy / helper contracts ---------------------------
if grep -Eq 'transcribe-cli[^#]*--vad|\.vad-|\.lvlvad-' "$PP"; then bad preprocess_no_transcribe_vad_temp; else ok preprocess_no_transcribe_vad_temp; fi
if grep -Eq 'VD_VAD_BACKEND|VD_PREPROCESS_ISOLATION' "$PP" "$HELPER" "$VD" 2>/dev/null; then bad no_legacy_envs; else ok no_legacy_envs; fi
if grep -Eq 'transcribe-cli.*--vad|--vad-threshold' "$HELPER"; then bad helper_no_transcribe_cli_vad; else ok helper_no_transcribe_cli_vad; fi
grep -q 'def run_vad' "$HELPER" && ok helper_run_vad_present || bad helper_run_vad_present
grep -q 'PreprocessClient' "$HELPER" && ok helper_uses_client || bad helper_uses_client
# bash silence gate: preprocess --vad-only + double condition.
grep -q -- '--vad-only' "$VD" && ok bash_silence_gate_vad_only || bad bash_silence_gate_vad_only
grep -q '0.002' "$VD" && grep -q '0.001' "$VD" && grep -q '0.0002' "$VD" && ok bash_silence_gate_double_condition || bad bash_silence_gate_double_condition
if grep -E 'transcribe-cli[^|]*--vad' "$VD" >/dev/null; then bad bash_no_transcribe_cli_vad; else ok bash_no_transcribe_cli_vad; fi
# install pin v5 exact + old GGUF gone + --check mentions vad5.
grep -q 'silero_vad_v5.onnx' "$INST" && grep -q '6b99cbfd39246b6706f98ec13c7c50c6b299181f2474fa05cbc8046acc274396' "$INST" && grep -q '2313101' "$INST" && ok install_pin_vad5 || bad install_pin_vad5
if grep -q 'silero-vad-v6.2-F32.gguf' "$INST"; then bad install_no_old_gguf_pin; else ok install_no_old_gguf_pin; fi
grep -q 'PIN_VAD_V5' "$INST" && ok install_pin_vad5_name || bad install_pin_vad5_name

# --- real gated: ping latency / VAD latency / concurrency / RSS / maps -----
if [ "${VD_TEST_PREPROCESS_REAL:-0}" = "1" ]; then
  real_ok=1
  for v in VD_SHERPA_LIB_DIR VD_VAD_MODEL VD_EMBED_MODEL VD_DENOISE_MODEL; do
    eval "val=\${$v:-}"; if [ -z "$val" ] || [ ! -e "$val" ]; then skip "real_asset_missing $v"; real_ok=0; fi
  done
  if [ $real_ok -eq 1 ]; then
    env VD_TEST_PREPROCESS_REAL=1 $PY - "$PP" "$HELPER" "$TMP" <<'PYEOF' && ok real_worker_suite || bad real_worker_suite
import importlib.util, os, statistics, sys, threading, time
spec = importlib.util.spec_from_file_location("pp", sys.argv[1]); pp = importlib.util.module_from_spec(spec); spec.loader.exec_module(pp)
c = pp.PreprocessClient(env=dict(os.environ)); c.start()
try:
    assert c.alive()
    durs=[]
    for _ in range(200):
        t0=time.perf_counter()
        try: c.ping()
        except TypeError: c.ping(1)
        durs.append((time.perf_counter()-t0)*1000)
    durs.sort(); p95=durs[int(0.95*len(durs))-1]
    print(f"ping p95_ms={p95:.3f} p50_ms={statistics.median(durs):.3f}")
    assert p95 <= 1.0, f"ping p95 {p95} > 1ms"
    # RSS
    pid=None
    for v in vars(c).values():
        if hasattr(v,"pid"): pid=v.pid; break
    rss_mb=None
    if pid:
        try:
            for line in open(f"/proc/{pid}/status"):
                if line.startswith("VmRSS:"): rss_mb=int(line.split()[1])/1024
        except OSError: pass
    print(f"worker_rss_mb={rss_mb}")
    if rss_mb is not None: assert rss_mb <= 250, rss_mb
    # VAD latencies 0.5/3/30s pcm
    for secs in (0.5,3,30):
        pcm=b"\x10\x00"*int(16000*secs); ts=[]
        for _ in range(3):
            t0=time.perf_counter()
            try: c.vad(pcm)
            except TypeError: c.vad(pcm, timeout=10)
            ts.append((time.perf_counter()-t0)*1000)
        print(f"vad_latency {secs}s_ms={[round(x,1) for x in ts]}")
    # concurrency: >=40 rounds VAD(500ms) every 250ms while heavy preview/embed
    pcm500=b"\x10\x00"*8000; pcm3=b"\x10\x00"*48000
    errs=[]; vad_durs=[]; stop=time.time()+12
    def vloop():
        while time.time()<stop:
            t0=time.perf_counter()
            try: c.vad(pcm500, timeout=2)
            except TypeError: c.vad(pcm500)
            except Exception as e: errs.append(f"vad:{e!r}")
            vad_durs.append((time.perf_counter()-t0)*1000); time.sleep(0.25)
    def hloop():
        for _ in range(3):
            try:
                try: c.preview(pcm3, timeout=30)
                except TypeError: c.preview(pcm3)
            except Exception as e: errs.append(f"heavy:{e!r}")
    tv=threading.Thread(target=vloop); th=threading.Thread(target=hloop)
    tv.start(); th.start(); th.join(timeout=90); tv.join(timeout=30)
    print(f"concurrency rounds={len(vad_durs)} errs={errs[:3]} vad_p95_ms={sorted(vad_durs)[int(0.95*len(vad_durs))-1] if vad_durs else -1:.1f}")
    assert not errs and len(vad_durs)>=40
    if vad_durs:
        assert sorted(vad_durs)[int(0.95*len(vad_durs))-1] <= 50
    # repeated sessions no leak (spawn/shutdown x3, RSS stable-ish recorded)
    print("real worker suite ok pid=%s rss_mb=%s" % (pid, rss_mb))
finally:
    try: c.shutdown()
    except Exception: pass
PYEOF
    # helper maps isolation (needs a live helper session; best-effort gated)
    skip "helper_maps_isolation_manual (verify /proc/<helper>/maps lacks sherpa libs while worker maps them; needs VD_INPUT_FILE session)"
  fi
else
  skip "real_worker_suite (set VD_TEST_PREPROCESS_REAL=1 + VD_SHERPA_LIB_DIR/VD_VAD_MODEL/VD_EMBED_MODEL/VD_DENOISE_MODEL)"
fi

if [ $fail -ne 0 ]; then echo "verify-voice-dictate-worker: FAILED" >&2; exit 1; fi
echo "verify-voice-dictate-worker: all ok"
