-- UPI payment alerts for OBS: shows and speaks each payment that the UPI Pay app confirms.
-- Add it in OBS under Tools, Scripts, +. It sets itself up; there is nothing else to install on the computer.
obs = obslua
local NAME, URL = "UPI Payment Alert", "http://127.0.0.1:8020/"
local WINDOWS = package.config:sub(1, 1) == "\\"
local FILES = {
["start.sh"] = [==[
#!/bin/sh
# Started by OBS on a Mac. The first time, it gets Python with uv (https://github.com/astral-sh/uv), all inside this folder.
cd "$(dirname "$0")" || exit 1
if ! ./venv/bin/python -c "" 2>/dev/null; then
  if [ "$(sysctl -n hw.optional.arm64 2>/dev/null)" = 1 ]; then name=uv-aarch64-apple-darwin sum=51c6170e8e3a01cef9f33b94f582b7b81ac65046f55d40afb35f9cff5a68c179
  else name=uv-x86_64-apple-darwin sum=5296d5aa2b9143360405eea866f8ef4d5dc8986b164eb0dc35e8f876a9304d30; fi
  export UV_PYTHON_INSTALL_DIR="$PWD/python" UV_CACHE_DIR="$PWD/cache"
  curl -fsSL --retry 5 --connect-timeout 20 -o uv.tar.gz "https://github.com/astral-sh/uv/releases/download/0.12.10/$name.tar.gz" &&
  echo "$sum  uv.tar.gz" | shasum -a 256 -c - && tar -xzf uv.tar.gz --strip-components 1 && rm uv.tar.gz &&
  ./uv venv --no-config --clear --managed-python --python 3.12 venv ||
  { printf 'the first download did not finish. Check the internet connection' > failed; exit 1; }
fi
exec ./venv/bin/python speak.py "$@"
]==],
["start.cmd"] = [==[
@echo off
rem Started by OBS on Windows. The first time, it gets Python with uv (https://github.com/astral-sh/uv), all inside this folder.
cd /d "%~dp0"
set PYTHONUTF8=1
set "UV_PYTHON_INSTALL_DIR=%~dp0python"
set "UV_CACHE_DIR=%~dp0cache"
set "SYS=%SystemRoot%\System32"
if exist venv\Scripts\python.exe venv\Scripts\python.exe -c "" && goto run
call :setup > setup.log 2>&1 || goto bad
:run
venv\Scripts\python.exe speak.py %*
exit /b
:setup
"%SYS%\curl.exe" -fsSL --retry 5 --connect-timeout 20 -o uv.zip https://github.com/astral-sh/uv/releases/download/0.12.10/uv-x86_64-pc-windows-msvc.zip || exit /b 1
"%SYS%\certutil.exe" -hashfile uv.zip SHA256 | "%SYS%\findstr.exe" /i f65744f94072152b1f86ba2aace4d01f1124d9a8ecb235805039e3718c36cac2 || exit /b 1
"%SYS%\tar.exe" -xf uv.zip || exit /b 1
del uv.zip
uv.exe venv --no-config --clear --managed-python --python 3.12 venv || exit /b 1
exit /b 0
:bad
> failed echo the first download did not finish. Check the internet connection
]==],
["speak.py"] = [==[
"""Speaks UPI payment alerts. OBS starts and stops this, see obs-voice.lua.

Arguments: a number that obs-voice.lua also puts in run.txt, the process number of OBS, then extra phone addresses to try (for testing).
"""
import os, sys
if sys.platform != "win32": os.closerange(3, 512)  # files of OBS that this program must not keep open
import base64, io, json, logging, platform, queue, re, subprocess, tempfile, threading, time, traceback
import install
from phone import HERE, Phone, serve

os.environ["HF_HUB_OFFLINE"] = "1"
WINDOWS, APPLE_CHIP = sys.platform == "win32", sys.platform == "darwin" and platform.machine() == "arm64"
COMPUTER = "Windows" if WINDOWS else "this Mac"
FIRST_CODE, CODES, PER_SECOND = 151669, 12800, 25


class Voice:
    """Indic-Mio. Needs a Mac with an Apple chip."""
    def __init__(self):
        global mx, np, sf, torch, stream_generate, make_sampler
        logging.disable(logging.WARNING)
        import mlx.core as mx, numpy as np, soundfile as sf, torch, torchaudio
        from miocodec import MioCodecModel
        from mlx_lm import load, stream_generate
        from mlx_lm.sample_utils import make_sampler
        # Learning a new speaker needs a big extra model. The four speakers here are already learned, so leave it empty.
        type(torchaudio.pipelines.WAVLM_BASE_PLUS).get_model = lambda self, **k: torchaudio.models.wavlm_model(**self._params)
        self.lm, self.tokenizer = load(HERE + "/model/lm")
        self.codec = MioCodecModel.from_pretrained(config_path=HERE + "/model/codec/config.yaml", weights_path=HERE + "/model/codec/model.safetensors").eval()
        self.codec.local_encoder = self.codec.ssl_feature_extractor.model.encoder = None
        self.rate = self.codec.config.sample_rate
        self.speakers = [torch.from_numpy(np.frombuffer(base64.b64decode(s), "<f4").copy()) for s in json.load(open(HERE + "/voices.json"))]
        self.saved = {}
        self.wav("नमस्ते भैया! <happy>", "", 0)  # the first line is slow, so make it now

    def codes(self, text):
        """A good reading takes 5 to 25 letters a second; anything else is a skipped or endless one, so try again."""
        letters = len(re.sub(r"<[a-z]+>|\s", "", text)); best = None
        for seed in (7, 8, 9):
            mx.random.seed(seed)
            prompt = self.tokenizer.apply_chat_template([{"role": "user", "content": text}], add_generation_prompt=True, tokenize=True)
            limit = int(PER_SECOND * (3 + letters / 4))
            ids = [r.token for r in stream_generate(self.lm, self.tokenizer, prompt, max_tokens=limit, sampler=make_sampler(temp=0.8, top_p=0.9))]
            codes = [i - FIRST_CODE for i in ids if FIRST_CODE <= i < FIRST_CODE + CODES]
            if codes and len(ids) < limit and letters / (len(codes) / PER_SECOND) < 25: return codes
            best = best or codes
            print("  trying that line again", flush=True)
        return best

    def wav(self, text, plain, speaker):
        if (text, speaker) in self.saved: return self.saved[text, speaker]
        codes = self.codes(text)
        if not codes: return b""
        w = self.codec.decode(global_embedding=self.speakers[speaker], content_token_indices=torch.tensor(codes)).float().numpy()
        out = io.BytesIO()
        sf.write(out, w / max(.05, np.abs(w).max()) * .9, self.rate, format="WAV", subtype="PCM_16")
        if len(self.saved) < 40: self.saved[text, speaker] = out.getvalue()  # the same words may come again
        return out.getvalue()


# Windows' own voices, asked through PowerShell. The words arrive as an environment variable, so they can never run as a command.
SPEECH = "$ErrorActionPreference='Stop'; [Console]::OutputEncoding=[Text.Encoding]::UTF8; $k=[Windows.Media.SpeechSynthesis.SpeechSynthesizer,Windows.Media.SpeechSynthesis,ContentType=WindowsRuntime]; "
LIST = SPEECH + "$k::AllVoices | ForEach-Object { $_.Language + '|' + $_.DisplayName }"
SAY = SPEECH + ("Add-Type -AssemblyName System.Runtime.WindowsRuntime; $s=New-Object Windows.Media.SpeechSynthesis.SpeechSynthesizer; "
    "$s.Voice=$k::AllVoices | Where-Object { $_.DisplayName -eq $env:UPI_VOICE } | Select-Object -First 1; "
    "$m=[System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object { $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1' } | Select-Object -First 1; "
    "$t=$m.MakeGenericMethod([Windows.Media.SpeechSynthesis.SpeechSynthesisStream]).Invoke($null, @($s.SynthesizeTextToStreamAsync($env:UPI_TEXT))); $t.Wait(); "
    "$f=[IO.File]::Create($env:UPI_WAV); [System.IO.WindowsRuntimeStreamExtensions]::AsStreamForRead($t.Result).CopyTo($f); $f.Close()")


def powershell(script, **env):
    exe = os.environ.get("SystemRoot", r"C:\Windows") + r"\System32\WindowsPowerShell\v1.0\powershell.exe"
    return subprocess.run([exe, "-NoProfile", "-NonInteractive", "-Command", script], env={**os.environ, **env}, stdin=subprocess.DEVNULL, capture_output=True, timeout=30, check=True, creationflags=0x08000000).stdout.decode("utf-8", "replace")


class SystemVoice:
    """The voice that comes with the computer: on Windows and Intel Macs, and on other Macs until the better voice is there."""
    def __init__(self):
        if WINDOWS: found = [line.split("|", 1) for line in powershell(LIST).splitlines() if "|" in line]
        else: found = [(m[2], m[1]) for m in re.finditer(r"(?m)^(.+?)\s+([a-z]{2}_[A-Z]{2})\s+#", subprocess.run(["/usr/bin/say", "-v", "?"], capture_output=True, encoding="utf-8", timeout=30).stdout)]
        found = list(dict.fromkeys((lang.replace("_", "-"), name) for lang, name in found))
        self.hindi = [n for lang, n in found if lang == "hi-IN"]
        self.english = [n for lang, n in found if lang == "en-IN"] or [n for lang, n in found if WINDOWS and lang.startswith("en")]
        if WINDOWS and not self.hindi + self.english: raise OSError("Windows has no voice")

    def wav(self, text, plain, speaker):
        text = re.sub(r"<[a-z]+>", "", text).strip()
        in_hindi = bool(re.search("[\u0900-\u097f]", text))
        if in_hindi and not self.hindi: text, in_hindi = plain, False
        if not text: return b""
        names = self.hindi if in_hindi else self.english
        name = names[speaker % len(names)] if names else None
        file = os.path.join(tempfile.mkdtemp(prefix="upi"), "line.wav")
        try:
            if WINDOWS: powershell(SAY, UPI_TEXT=text, UPI_VOICE=name or "", UPI_WAV=file)
            else: subprocess.run(["/usr/bin/say", *(["-v", name] if name else []), "-o", file, "--file-format=WAVE", "--data-format=LEI16@22050", "-f", "-"], input=text.replace("[[", " "), encoding="utf-8", timeout=30, check=True)
            with open(file, "rb") as f: return f.read()
        finally:
            if os.path.exists(file): os.remove(file)
            os.rmdir(os.path.dirname(file))

    def note(self):
        return f"Alerts use the voice that comes with {COMPUTER}." + ("" if self.hindi else " It has no Hindi voice, so Hindi written in English letters is read by the English one." + (" To add one, open Windows Settings, Time & language, Speech." if WINDOWS else ""))


def listen(phone, work):
    known, last = "new", 0
    while True:
        try:
            if not phone.where:
                if not phone.find(): time.sleep(2); continue
                print("Connected to the phone. Waiting for payments.", flush=True)
            code, _, body = phone.call(f"work/{known}/{last}")
            if code != 200: time.sleep(2); continue
            r = json.loads(body)
            if known not in ("new", "restarted") and r["epoch"] != known: known = "restarted"; continue
            known, last = r["epoch"], r["last"]
            for e in r["events"]: work.put(e)
        except (OSError, ValueError): print("Lost the phone. Looking for it.", flush=True); time.sleep(1)


def stop():
    if install.child: install.child.terminate()
    os._exit(0)


def stop_when_told(token):  # obs-voice.lua changes run.txt to stop this program
    while True:
        try: now = open(HERE + "/run.txt").read().strip()
        except OSError: now = token
        if now not in (token, ""): stop()
        time.sleep(.5)


def stop_with(obs):
    if WINDOWS:
        import ctypes
        kernel = ctypes.WinDLL("kernel32"); kernel.OpenProcess.restype = ctypes.c_void_p
        handle = kernel.OpenProcess(0x00100000, False, obs)  # the right to wait for it to end
        if handle: kernel.WaitForSingleObject(ctypes.c_void_p(handle), 0xFFFFFFFF)
        stop()
    while True:
        try: os.kill(obs, 0)
        except ProcessLookupError: stop()
        time.sleep(2)


def get_better(status, basic, done):
    for pause in (60, 300, 900, None):
        def progress(p): status["note"] = f"Downloading a more natural voice (1.8 GB): {p}%." + (" After that, it needs a few more minutes." if p == 100 else "") + f" Until it is ready, alerts use the voice that comes with {COMPUTER}."
        try: progress(0); install.install(progress); done.set(); return
        except Exception as x:
            traceback.print_exc(); sys.stderr.flush()
            status["note"] = f"The more natural voice is not installed: {x if isinstance(x, OSError) else 'something went wrong'}. " + basic.note()
        if pause: time.sleep(pause)


def main():
    if WINDOWS: sys.stdout = sys.stderr = open(HERE + "/voice.log", "w", encoding="utf-8", buffering=1)  # not from start.cmd: that locks the file, and a reload could not start
    threading.Thread(target=stop_when_told, args=(sys.argv[1],), daemon=True).start()
    threading.Thread(target=stop_with, args=(int(sys.argv[2]),), daemon=True).start()
    phone, status, work, better = Phone(sys.argv[3:]), {"voice": "starting", "note": "The voice is starting. This takes about 10 seconds."}, queue.Queue(), threading.Event()
    try: serve(phone, status)  # first, so the page opens at once
    except OSError:
        with open(HERE + "/failed", "w") as f: f.write("another program on this computer already uses port 8020")
        raise
    threading.Thread(target=listen, args=(phone, work), daemon=True).start()
    voice = None

    def use(make):
        nonlocal voice
        try: voice = make(); status.update(voice="ready", note=voice.note() if isinstance(voice, SystemVoice) else "The voice is ready."); print("The voice is ready.", flush=True)
        except Exception:  # alerts still appear, silently
            if voice: status["note"] = "The more natural voice could not start. " + voice.note()
            else: status.update(voice="failed", note="The voice could not start, so alerts are silent.")
            traceback.print_exc()
    if APPLE_CHIP and install.installed(): use(Voice)
    if not voice:
        use(SystemVoice)
        if APPLE_CHIP and voice and not install.installed(): threading.Thread(target=get_better, args=(status, voice, better), daemon=True).start()
    while True:
        try: e = work.get(timeout=1)
        except queue.Empty:
            if better.is_set(): better.clear(); use(Voice)  # in this thread, because it is also the one that speaks
            continue
        for i, text in enumerate(e["say"]):
            t, plain = time.time(), (e.get("plain") or [""] * 9)[i]
            try: wav = voice.wav(text, plain, e["voice"]) if voice else b""
            except Exception as x: print("  could not speak a line:", x, flush=True); wav = b""
            try: code = phone.call(f"audio/{e['id']}/{i}", wav, "audio/wav")[0]
            except OSError: print("  lost the phone while sending speech", flush=True); break
            if code != 200: print("  phone did not take the speech:", code, flush=True); continue
            print(f"{'Test' if e['test'] else 'Payment'} {e['id']}, line {i + 1} of {len(e['say'])}: made in {time.time() - t:.1f}s", flush=True)


main()
]==],
["phone.py"] = [==[
"""Finds the phone and serves the alert page to OBS. Only this computer can open the page."""
import concurrent.futures, hashlib, hmac, http.client, http.server, json, os, re, secrets, socket, subprocess, sys, threading, time, urllib.error, urllib.request, webbrowser
from qr import qr_svg

HERE = os.path.dirname(os.path.abspath(__file__))
PORT, PHONE_PORT = 8020, 8000
SITE = "https://hmshukmr.github.io/upi-alerts/"


def networks():
    """The start of every address on this computer's own networks, such as 192.168.1."""
    if sys.platform == "win32": mine = socket.gethostbyname_ex(socket.gethostname())[2]
    else: mine = re.findall(r"inet ([\d.]+) ", subprocess.run(["/sbin/ifconfig"], capture_output=True, text=True).stdout)
    return [ip for ip in mine if re.match(r"192\.168\.|10\.|172\.(1[6-9]|2\d|3[01])\.", ip)]


class Phone:
    """The QR code holds a secret. The phone that scanned it proves that it knows the secret, so its address is never needed."""
    def __init__(self, extra=()):
        self.extra, self.where, self.file = list(extra), None, HERE + "/phone.json"
        try: self.saved = json.load(open(self.file))
        except (OSError, ValueError): self.saved = {}
        if not self.saved.get("secret"): self.forget()

    def save(self):
        with os.fdopen(os.open(self.file, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as f: json.dump(self.saved, f)

    def forget(self):
        self.where, self.saved = None, {"secret": "".join(secrets.choice("ABCDEFGHJKMNPQRSTUVWXYZ23456789") for _ in range(26))}
        self.save()

    def disconnect(self):
        """A new code, and the phone is told, so that it does not go on saying that OBS is connected."""
        address, secret = self.where or self.saved.get("address"), self.saved["secret"]
        self.forget()
        def tell():
            for _ in range(3):
                if self.proves(address, secret):  # the old code goes only to the phone that knows it
                    try: urllib.request.urlopen(urllib.request.Request(f"http://{address}/api/pc/bye", b"{}", {"X-Code": secret}), timeout=4).close(); return
                    except urllib.error.HTTPError: return  # an older app
                    except OSError: pass
                time.sleep(2)
        if address: threading.Thread(target=tell, daemon=True).start()

    def proves(self, address, secret=None):
        secret, nonce = secret or self.saved["secret"], secrets.token_hex(16)
        try:
            c = http.client.HTTPConnection(address, timeout=1.5)
            c.request("GET", "/api/pc/hello/" + nonce)
            proof = json.loads(c.getresponse().read(500))["proof"]
            c.close()
        except (OSError, ValueError, KeyError, TypeError, http.client.HTTPException): return None
        return address if hmac.compare_digest(str(proof), hmac.new(secret.encode(), nonce.encode(), hashlib.sha256).hexdigest()) else None

    def find(self):
        """Asks the last address first, then every address on this computer's own networks."""
        near = [f"{ip.rsplit('.', 1)[0]}.{i}:{PHONE_PORT}" for ip in networks() for i in range(1, 255) if f"{ip.rsplit('.', 1)[0]}.{i}" != ip]
        secret = self.saved["secret"]
        for group in ([self.saved["address"]] if self.saved.get("address") else [], self.extra + near):
            if not group: continue
            with concurrent.futures.ThreadPoolExecutor(64) as pool: found = next((a for a in pool.map(self.proves, group) if a), None)
            if found and secret == self.saved["secret"]:
                self.saved["address"] = self.where = found
                self.save()
                return found

    def call(self, path, body=None, kind="application/json", timeout=30):
        where = self.where
        if not where: raise ConnectionError("not connected")
        r = urllib.request.Request(f"http://{where}/api/pc/{path}", body, {"X-Code": self.saved["secret"], "Content-Type": kind})
        try:
            with urllib.request.urlopen(r, timeout=timeout) as a: return a.status, a.headers.get_content_type(), a.read()
        except urllib.error.HTTPError as e:
            if e.code == 401: self.where = None
            return e.code, "application/json", e.read()
        except OSError:
            if self.where == where: self.where = None
            raise


LOOK = HERE + "/look.json"  # theme, design, animation and size of the alert; obs-voice.lua reads the size


def read_look():
    try: return json.load(open(LOOK))
    except (OSError, ValueError): return {}


def save_look(body):
    try: look = json.loads(body)
    except ValueError: return False
    if not isinstance(look, dict) or set(look) != {"theme", "design", "animation", "w", "h"}: return False
    if not all(type(look[k]) is int and 100 <= look[k] <= 1000 for k in "wh"): return False  # the controls start at 1000
    if not all(isinstance(look[k], str) and re.fullmatch("[a-z]{1,20}", look[k]) for k in ("theme", "design", "animation")): return False
    with open(LOOK + ".new", "w") as f: json.dump(look, f)
    for tries in range(150):  # Windows refuses while OBS is reading the old file
        try: os.replace(LOOK + ".new", LOOK); break
        except PermissionError:
            if tries == 149: raise
            time.sleep(.02)
    return True


def serve(phone, status):
    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, *a): pass

        def reply(self, code, kind, body):
            self.send_response(code)
            for k, v in (("Content-Type", kind), ("Content-Length", str(len(body))), ("Cache-Control", "no-store")): self.send_header(k, v)
            self.end_headers()
            self.wfile.write(body)

        def handle_any(self):
            # Other websites open on this computer cannot send this header or this host name, so they cannot use the page's controls.
            if self.headers.get("Host") != f"127.0.0.1:{PORT}": return self.reply(403, "text/plain", b"")
            if self.path == "/" and self.command == "GET": return self.reply(200, "text/html; charset=utf-8", open(HERE + "/overlay.html", "rb").read())
            if self.headers.get("X-UPI") != "1": return self.reply(403, "text/plain", b"")
            body = self.rfile.read(min(int(self.headers.get("Content-Length") or 0), 10_000)) if self.command == "POST" else None
            if self.path == "/local/forget" and self.command == "POST": phone.disconnect()
            if self.path == "/local/site" and self.command == "POST": webbrowser.open(SITE + "#update")
            if self.path == "/local/look" and self.command == "POST" and not save_look(body): return self.reply(400, "text/plain", b"")
            if self.path.startswith("/local/"):
                info = {"connected": bool(phone.where), "voice": status["voice"], "note": status["note"], "look": read_look(), "known": bool(phone.saved.get("address")) and not phone.where, "qr": "" if phone.where else qr_svg("UPIPAY1:" + phone.saved["secret"])}
                return self.reply(200, "application/json", json.dumps(info).encode())
            if self.path.startswith("/api/pc/"):
                try: return self.reply(*phone.call(self.path[8:], body, timeout=40))
                except OSError: return self.reply(503, "application/json", b'{"error":"The phone is not connected."}')
            self.reply(404, "text/plain", b"")

        def do_GET(self):
            try: self.handle_any()
            except (BrokenPipeError, ConnectionResetError): pass
        do_POST = do_GET

    http.server.ThreadingHTTPServer.daemon_threads = True
    http.server.ThreadingHTTPServer.allow_reuse_address = sys.platform != "win32"  # there it would let two programs share the port
    for tries in range(20):  # an earlier copy may still be closing
        try: server = http.server.ThreadingHTTPServer(("127.0.0.1", PORT), Handler); break
        except OSError:
            if tries == 19: raise
            time.sleep(.5)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    with open(HERE + "/ready", "w") as f: f.write("yes")
]==],
["qr.py"] = [==[
"""Draws a QR code. Same code as the payment page, which was checked with a scanner."""

# ---------- QR code: byte mode, error correction M, versions 1-6 ----------
QR_M = [(10, 1, 16), (16, 1, 28), (26, 1, 44), (18, 2, 32), (24, 2, 43), (16, 4, 27)]  # ecc, blocks, data


def gf_mul(a, b):
    r = 0
    while b:
        if b & 1:
            r ^= a
        a = a << 1 ^ (0x11D if a & 128 else 0)
        b >>= 1
    return r


def ecc_bytes(data, n):
    gen, root = [1], 1
    for _ in range(n):
        gen = [a ^ gf_mul(b, root) for a, b in zip(gen + [0], [0] + gen)]
        root = gf_mul(root, 2)
    rem = list(data) + [0] * n
    for i in range(len(data)):
        factor = rem[i]
        for j, g in enumerate(gen):
            rem[i + j] ^= gf_mul(g, factor)
    return rem[-n:]


def qr_matrix(text):
    raw = text.encode()
    for version, (n_ecc, blocks, size) in enumerate(QR_M, 1):
        if len(raw) + 2 <= blocks * size:
            break
    else:
        raise ValueError("too long for the QR code")
    bits = "0100" + f"{len(raw):08b}" + "".join(f"{b:08b}" for b in raw) + "0000"
    words = [int(bits[i:i + 8], 2) for i in range(0, len(bits), 8)]
    words += [(0xEC, 0x11)[i % 2] for i in range(blocks * size - len(words))]
    data = [words[i * size:(i + 1) * size] for i in range(blocks)]
    ecc = [ecc_bytes(d, n_ecc) for d in data]
    stream = "".join(f"{b:08b}" for group in (data, ecc) for col in zip(*group) for b in col)

    n = version * 4 + 17
    m = [[None] * n for _ in range(n)]
    for cy, cx in ((3, 3), (3, n - 4), (n - 4, 3)):
        for y in range(max(0, cy - 4), min(n, cy + 5)):
            for x in range(max(0, cx - 4), min(n, cx + 5)):
                m[y][x] = max(abs(y - cy), abs(x - cx)) not in (2, 4)
    if version > 1:
        c = n - 7
        for y in range(c - 2, c + 3):
            for x in range(c - 2, c + 3):
                m[y][x] = max(abs(y - c), abs(x - c)) != 1
    for i in range(8, n - 8):
        m[6][i] = m[i][6] = i % 2 == 0
    fmt = [bool(0x5412 >> i & 1) for i in range(15)]  # level M, mask 0
    for i in range(15):
        y, x = (i, 8) if i < 6 else (i + 1, 8) if i < 8 else (8, 7) if i == 8 else (8, 14 - i)
        m[y][x] = fmt[i]
        y, x = (8, n - 1 - i) if i < 8 else (n - 15 + i, 8)
        m[y][x] = fmt[i]
    m[n - 8][8] = True

    pos, up = 0, True
    for right in (c for c in range(n - 1, 0, -2)):
        if right <= 6:
            right -= 1
        for y in (range(n - 1, -1, -1) if up else range(n)):
            for x in (right, right - 1):
                if m[y][x] is None:
                    bit = pos < len(stream) and stream[pos] == "1"
                    m[y][x] = bit ^ ((x + y) % 2 == 0)
                    pos += 1
        up = not up
    return m


def qr_svg(text):
    m = qr_matrix(text)
    n = len(m) + 8
    path = "".join(f"M{x + 4} {y + 4}h1v1h-1z" for y, row in enumerate(m) for x, on in enumerate(row) if on)
    return (f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {n} {n}" shape-rendering="crispEdges" '
            f'role="img" aria-label="QR code to connect your phone"><path fill="#fff" d="M0 0h{n}v{n}H0z"/>'
            f'<path d="{path}"/></svg>')
]==],
["install.py"] = [==[
"""Downloads the better voice (Indic-Mio) the first time. Only for Macs with an Apple chip."""
import hashlib, importlib, importlib.util, os, shutil, subprocess, sys, time
from phone import HERE

SITE = os.environ.get("HF_ENDPOINT", "https://huggingface.co")
LM = "SPRINGLab/Indic-Mio/resolve/25feace00ca76c71c40b1e8d921fd3c2943c545e/"  # Apache-2.0
CODEC = "Aratako/MioCodec-25Hz-44.1kHz-v2/resolve/67faba34153fe74e6665991c432a7327e23c5c1c/"  # MIT
FILES = [  # where it goes, where it comes from, size, SHA-256
    ("lm/added_tokens.json", LM + "added_tokens.json", 309597, "311ceaa5f505d8537ba21aed6440b5ef52400ff910671f5660ee21795e8106af"),
    ("lm/chat_template.jinja", LM + "chat_template.jinja", 205, "4d8364de810c76f3b4ab34127c1484ae44ab0b183298f7e33ecddf4404ad61f7"),
    ("lm/config.json", LM + "config.json", 1394, "c82ec19beeaf78500faa6bf7ff0a9dec43636ecd5216ae7a328df621ea38cfee"),
    ("lm/generation_config.json", LM + "generation_config.json", 183, "5a9b6a7841fafad4a3377a401235479153b04f29caba162c1f3ec5e224cbe16d"),
    ("lm/merges.txt", LM + "merges.txt", 1671853, "8831e4f1a044471340f7c0a83d7bd71306a5b867e95fd870f74d0c5308a904d5"),
    ("lm/model.safetensors", LM + "model.safetensors", 1217825224, "065f42f7ab6148b66f43e9be0d01ac336343dfe16161350c37b71a87c3e1981b"),
    ("lm/special_tokens_map.json", LM + "special_tokens_map.json", 613, "76862e765266b85aa9459767e33cbaf13970f327a0e88d1c65846c2ddd3a1ecd"),
    ("lm/tokenizer.json", LM + "tokenizer.json", 13817944, "abcde038b87ccd029a4523b0c5cec1da6d84b4f3d68b351495df086d63033f1f"),
    ("lm/tokenizer_config.json", LM + "tokenizer_config.json", 2272720, "02d7f8bbaf5aeee68753ede80a5408ceaa4c31a1055c942f9717da46e226b8cd"),
    ("lm/vocab.json", LM + "vocab.json", 2776833, "ca10d7e9fb3ed18575dd1e277a2579c16d108e32f27439684afa0e10b1440910"),
    ("codec/config.yaml", CODEC + "config.yaml", 2705, "bfabffffaaa5709b8dc69585111ee3d53c1b0609c23d293cd1b4903eafa5bec1"),
    ("codec/model.safetensors", CODEC + "model.safetensors", 528105436, "8e319ef2231bad184f17cb73fd5a21b685c25c6c1622ef33ed9271187e81cd4a"),
]
TOTAL = sum(f[2] for f in FILES)
child = None  # the download that is running


def size(path):
    try: return os.path.getsize(path)
    except OSError: return 0


def installed():
    return all(size(f"{HERE}/model/{to}") == n for to, _, n, _ in FILES) and all(importlib.util.find_spec(m) for m in ("mlx_lm", "miocodec", "torch", "transformers", "soundfile"))


def run(command, tick=lambda: None, **more):
    global child
    child = subprocess.Popen(command, **more)
    while child.poll() is None: tick(); time.sleep(.5)
    code, child = child.returncode, None
    return code


def fetch(to, url, n, sha, tick):
    path = f"{HERE}/model/{to}"; part = path + ".part"
    if size(path) == n: return
    os.makedirs(os.path.dirname(path), exist_ok=True)
    for _ in range(5):
        if size(part) < n: run(["/usr/bin/curl", "-fsSL", "-C", "-", "--connect-timeout", "20", "--speed-limit", "1000", "--speed-time", "60", "-o", part, f"{SITE}/{url}"], lambda: tick(size(part)))
        if size(part) >= n:
            with open(part, "rb") as f: good = hashlib.file_digest(f, "sha256").hexdigest() == sha
            if good: os.replace(part, path); return
            os.remove(part)
        time.sleep(3)
    raise OSError("could not download " + url)


def install(progress):
    """Continues where an earlier try stopped."""
    if shutil.disk_usage(HERE).free < 5_000_000_000: raise OSError("it needs 5 GB of free space")
    before = 0
    for to, url, n, sha in FILES:
        fetch(to, url, n, sha, lambda now: progress(int(100 * (before + now) / TOTAL)))
        before += n; progress(int(100 * before / TOTAL))
    uv, cache = HERE + "/uv", HERE + "/cache"
    if run([uv if os.path.exists(uv) else "uv", "pip", "install", "--no-config", "--python", sys.executable, "-r", HERE + "/requirements.txt"], env={"UV_CACHE_DIR": cache, **os.environ}): raise OSError("its tools could not be installed")
    shutil.rmtree(cache, ignore_errors=True)
    importlib.invalidate_caches()
    if not installed(): raise OSError("some files are missing")
]==],
["requirements.txt"] = [==[
annotated-doc==0.0.7
annotated-types==0.9.0
anyio==4.17.0
cffi==2.1.1
click==8.5.1
docstring-parser==0.18.0
einops==0.8.2
filelock==4.7.0
fsspec==2026.9.0
h11==0.16.0
hf-xet==1.8.2
httpcore2==2.18.4
httpx2==2.18.4
huggingface-hub==2.8.0
idna==3.22
jinja2==3.1.6
json5==0.18.0
jsonargparse==4.55.0
julius==0.2.8
kernels==0.19.3
markdown-it-py==4.4.0
markupsafe==3.0.4
mdurl==0.1.2
miocodec @ https://github.com/Aratako/MioCodec/archive/f41765d4d6f48649461fbb0c67add80169ce0f00.zip
mlx==0.33.0
mlx-lm==0.32.2
mlx-metal==0.33.0
mpmath==1.3.0
networkx==3.7
numpy==2.6.0
packaging==26.4
protobuf==7.37.1
pycparser==3.12
pydantic==2.14.4
pydantic-core==2.50.5
pygments==2.21.1
pyyaml==6.0.5
regex==2026.12.32
rich==15.0.0
ruamel-yaml==0.19.1
safetensors==0.8.0
sentencepiece==0.2.3
setuptools==84.2.1
shellingham==1.5.4
soundfile==0.14.0
sympy==1.14.0
tokenizers==0.23.3
tomlkit==0.15.3
torch==2.16.0
torchaudio==2.11.1
tqdm==4.70.2
transformers==5.27.1
truststore==0.10.5
typer==0.31.1
typeshed-client==2.15.0
typing-extensions==4.16.0
typing-inspection==0.4.5
]==],
["voices.json"] = [==[
["nnKuvbodxz6ubBc+71F4PkC4F8BfA50+jsuTPVaPcD2pf0A9d4V6wMK7ITwTu9s+3Jl+PVIUoj0UMaM+JYkiwKZRNj/9i9o+qQKCPmOqSb0V5du9p2sgwR1Arb1w8oo+n+i1PeiZLMB34nc9fYvaPavFUD5m3+I+axcIvgvAHj8QVdQ/ysbgPnKekD7M5ik8lExQPpKZkj0AiXc9mzEXPh15bT+hEQW+PstpwOcnmj4Tkh6+NFR1PrxAzj6NrLk++gfTPQqqMT4sm00+6IPkPtzocj7E5iW8AEk6wPkrvj7V4Fg+03g1PlEBCj+mNu4+46e7PRu0Sb6xGBk+dhh4PbBAKT+icFU+3HgRvSxqPcC+7OI+tkANP+0X5T+lwcw9eE8ewMhNLz+Yfls/IQrgPZtDJD8oMpE+LvfqPuIaN8Af1b4+2ozrPaD5HsCtnko/S91Lvfy6ADwUjR4/mfgzve2NtT4SLqg+H/nzPqwUR8CsVKE+6sUlPsgg/j7k/ZY9FlcgvnjJ5DvSa1Q/Y7lQPq4IVT8ooWc+NYEhPWznID9Nz+8+bKVjP/RXPT6SZtk9oQ4zP6x2Jz4HJUrAPB2dPVZyiD5W758+yeowPw8wO8Az9Yy9QpfNPog1Nz7AepA++h+8Pc3ZH70yiuI+SSjqPYXlLD5WZAA+OFmfPm3XGL0=", "ppmZPmV1Jz/2dgK9D3wSPw26XcBc+6I+GkDYPkPbpj67BjC83ANSwKjkD77C7O0+gEcyP+9vNz7ISwQ/l0QJwCbArD6cuPE+WFgCP3ZKvj0QrA498CUfwbfnij4fUx0+NE4uPkOfR8AOJMQ9yu4UPALR2z0wdQE/c+AQPj8USTw3Pry+r+cGPkVAgj6q6Vs+rQ6WPg0Qxr38f7s+3JI8vWhzCD8QjVI9SucrwJB6iT7D3Pu9I0OlPpwvsD7zSyc/3BU7Pk4tvjxqZhI8WasvPnJW5b1pLrQ+zKhQwFdZFTzZ21s+dNgoP5cyJj9LVqk8CwMGPl63dD6s2+k+fLK1PtQKED99Qcu9x5uevSgJKMC0oXU+1+RYPswuuz5nz5A+iMAvwBQISj4IEDY+WOTmPohPvT40RmQ+XjRePqKBQ8CBjHa9TubTPMCdNMD/HJU+3VUFvh22bb7JuoQ+Lj6pPjrFLz+LVgW+QJ/AOpKsM8CsYc88TUHpPlESnz6cHEFAJPIBPjaWyT67hYA/iAv0u953Zj4afRA+6+IIPlbZSD6Mu5A/4uUcP6xJdj5tP4I+D98wP/jqiz6d0EjABVG3PoR4sD7k9YU+xFxMPt7/BsAcnzg+fI0AP666eDxi/Ty9fqPmPmeADj4LWXs+pb/CPqA1Hz8LHuA+xWIHPi/PsD4=", "CCL1PeUA9z5SiIY+8xyQPg/1SsBYzk4+RWnoPfVCnT5evQc+MolYwMlM6z5rHzc+cKmDPo0Clz7onzQ/QIc4wNCyOT+PTtI+fg/yPpEvUD0ejm8+KhQfwYDQ6T3mLPo91ZUKvHdLHMADALs+9hEHPjDp5TzygqA+dNppPvE3Kz9sQsO86xgNPom6gD5xynI+IBU2PXsKID56nek9NIJQPoCJnT+qZ0i+eJ0owKDsDz8a/zQ+YrArPqKwLD85YI4+FGMsPrtJtz4NFUS+E04KP9CXFzykT5w+YpJfwOIWtT4q5Zg+OiCMPqTBvj6M+gw+ipKMPLXErD6ftQk/vM1GPHiJJT/2HBQ+TgawvGFvVsA6Ago/bW+5Pim1gj2J2tQ+T9k4wCPdQj9hOXQ/BI7yPXwfUD/SWgS99WugPsNUScCxs60989cXPjqSOsA0jqs+44PyvV/8lr3i4Ee9qhQ4PrVgBz85RUq+7/GgPlKvR8D4bHw+byyjPo6VFz+jnME/uGGNPf6UjTwHntw+T5CWPoHThD9XSVA+IhdbPv5Wiz42akk/zbmUPlrhOT7eGR0/49t0P8wOmz4mhkXA9iZ2PoBx3z31OiA/nsi0PU2tOsAVSFA9UCr0PM5R4TuGc1c+pJuKPnq0IT5ER8k9kDWWPi9E3z73gbO9JHxhPjasR70=", "pSBPPoB2tT6oLwE+gU6oPuChO8C9/no+isUsPbfEjT6JLI89KUpdwESk9T7wsA89XkloPqQFRz4UmDo/gDpFwOqYPz8BvcQ+KHwBP5K8iD3cylE+8fMdwXG2qT6yBsq88mPXPTt3GcC4g+s+5S7bPd3hob3+8D8+lDNpPkyIRz8IEW28vNqKPiP/PD69N+I+sJwOPUduSD5PN3g+X0a7PgPEnT+vrWu+NN9AwAzDBD+7j50+KWH4PUx2Hz9DZsM+IJN9PgwnEz/eXja+c+EKP6yWqb0Z4E0+m8xVwPOfsD4jfE0+/U4lPsKLjT79+7g9oA24vESq6z4iwsQ+yOADPe/rKz85OuY9bnCyPZoXTsCutRM/XARrPn7ttT1X9uA+QBctwFsiMD/8BYM/y3IJPv8JOz8/3yK9PyfVPkY3NMAXFmA+9GJuPV43O8AXgQ8/pUfWPH8w7jyhCQG97LFkPoQ0/z6nOSm+dkVVPiACXsD1ICo+e3J3Poc0KT8y874/R5EavZdOAD2K+os+bmuqPjj8YD+eF0k+dYQIPusmcj5r1Eo/z1GePjqbcj53l+U+sj1cPwOvvz7ERUnAZ1aPPiae6bwHwi8/BQxKPqNdV8DlYJE8CromPjCGFj7qHGo+87LSPtjlz7qUwMg9aMQbPiDrAD/gF+c787+PPg8thL0="]]==],
["overlay.html"] = [==[
<!DOCTYPE html>
<html lang="en">
<meta charset="utf-8">
<title>UPI payment alert</title>
<style>
html,body{margin:0;height:100%;overflow:hidden;background:transparent}
p{margin:0;overflow-wrap:anywhere}
.stage{position:absolute;overflow:hidden;display:flex;justify-content:center;align-items:flex-start}
#card{left:0;top:0;align-items:center}
.fit{position:relative;flex:none}.move{position:relative;visibility:hidden}.move.in,.move.out{visibility:visible}
.alert{position:relative;box-sizing:border-box;color:var(--light);font-family:system-ui,"Kohinoor Devanagari","Nirmala UI",sans-serif;text-align:center}
.message:empty{display:none!important}.amount{white-space:nowrap;font-variant-numeric:tabular-nums}
.alert.tall .name{line-height:1.45} /* Hindi letters reach higher and lower than English ones */
.alert.tall.s-ticker .name{font-size:max(22px,min(53px,calc(640px/var(--m))))}.alert.tall.s-words{padding-top:16px}
.line{color:var(--light);-webkit-text-stroke:9px var(--dark);paint-order:stroke fill}

/* 1. Classic */
.s-classic{--main:#0b6b46;--pop:#ffe08a;--dark:#06301f;--light:#fff;display:flex;flex-direction:column;justify-content:center;width:660px;min-height:346px;padding:22px 36px 26px;background:var(--main);border:4px solid var(--light);border-radius:22px}
.s-classic .top{font-size:26px;font-weight:600}.s-classic .name{font-size:46px;font-weight:800;line-height:1.2}.s-classic .amount{font-size:92px;font-weight:800;line-height:1.1;color:var(--pop)}.s-classic .message{font-size:34px;font-weight:600;line-height:1.35;margin-top:10px}

/* 2. News banner, along the bottom of the stream */
.s-ticker{--main:#c0161f;--pop:#ffe100;--dark:#10182f;--light:#fff;width:980px;overflow:hidden;background:var(--dark);border-bottom:8px solid var(--pop);text-align:left;font-family:"Avenir Next Condensed","Bahnschrift Condensed","Bahnschrift","Kohinoor Devanagari","Nirmala UI",sans-serif}
.s-ticker .lead{display:flex;height:128px;align-items:stretch}
.s-ticker .who{flex:1;min-width:0;display:flex;flex-direction:column;justify-content:center;padding:0 70px 0 36px;background:var(--main);clip-path:polygon(0 0,100% 0,calc(100% - 44px) 100%,0 100%)}
.s-ticker .top{font-size:28px;font-weight:600;line-height:1.2}.s-ticker .name{font-size:max(30px,min(62px,calc(900px/var(--m))));font-weight:800;line-height:1.05}
.s-ticker .amount{padding:0 36px 0 14px;font-size:min(112px,calc(900px/var(--n)));font-weight:800;line-height:128px;color:var(--pop)}
.s-ticker .run{overflow:hidden;margin:0 36px}.s-ticker .message{width:max-content;padding:10px 0 12px;font-size:46px;font-weight:600;line-height:1.25;white-space:nowrap}

/* 3. Gold coin */
.s-coin{--main:#8a5a00;--pop:#ffcf33;--dark:#4a2f00;--light:#fff8dc;width:620px}
.disc{position:relative;width:460px;height:460px;margin:0 auto;border-radius:50%;background:repeating-conic-gradient(var(--main) 0 2deg,var(--pop) 2deg 4deg)}
.disc::before{content:"";position:absolute;inset:16px;border-radius:50%;background:radial-gradient(circle at 34% 26%,#fff9,#fff0 46%),var(--pop);border:7px solid var(--main);box-shadow:inset 0 0 0 12px var(--pop),inset 0 0 0 16px var(--main)}
.disc svg{position:absolute;inset:0;font:700 31px system-ui,sans-serif;fill:var(--dark)}
.disc .amount{position:absolute;inset:0;display:grid;place-items:center;font:800 min(124px,calc(620px/var(--n)))/1 "Bodoni 72","Didot","Bodoni MT","Georgia",serif;color:var(--dark);text-shadow:0 3px 0 #fff8}
.s-coin .name{position:relative;width:max-content;max-width:610px;margin:-66px auto 0;padding:10px 60px;box-sizing:border-box;background:var(--main);font-size:max(32px,min(54px,calc(1300px/var(--m))));font-weight:800;line-height:1.15;clip-path:polygon(0 0,100% 0,calc(100% - 26px) 50%,100% 100%,0 100%,26px 50%)}
.s-coin .message{margin-top:18px;font-size:38px;font-weight:700;line-height:1.3}
.s-coin .top{display:none}.s-coin.test .top{display:block;font-size:26px;font-weight:700}

/* 4. Chat */
.s-chat{--main:#1f7a4d;--pop:#ffd84d;--dark:#14231b;--light:#fff;width:720px;padding-left:112px;text-align:left}
.s-chat .face{position:absolute;left:0;top:0;width:92px;height:92px;border-radius:50%;background:var(--main);font-size:48px;font-weight:700;line-height:92px;text-align:center}
.say{position:relative;width:max-content;max-width:100%;box-sizing:border-box;padding:18px 30px 20px;border-radius:8px 38px 38px 38px;background:var(--light);color:var(--dark)}
.s-chat .name{font-size:34px;font-weight:800;line-height:1.25;color:var(--main)}.s-chat .top{font-size:27px;font-weight:500}.s-chat .amount{font-size:92px;font-weight:700;line-height:1.1;letter-spacing:-2px}
.s-chat .message{margin-top:12px;border-radius:38px;background:var(--main);color:var(--light);font-size:37px;font-weight:500;line-height:1.32}
.dots{position:absolute;left:112px;top:0;padding:30px 34px;display:none;gap:12px}.dots i{width:18px;height:18px;border-radius:50%;background:var(--main)}

/* 5. Comic */
.s-comic{--main:#e0202c;--pop:#ffe100;--dark:#111;--light:#fff;width:820px;padding-top:26px;font-family:"Chalkboard SE","Comic Sans MS","Kohinoor Devanagari","Nirmala UI",sans-serif}
.boom{position:relative;height:430px;display:grid;place-items:center}.boom i{position:absolute;inset:0;clip-path:var(--burst);background:var(--dark)}
.boom i+i{inset:12px 20px;background:radial-gradient(circle,#0003 0 4px,#0000 5px) 0 0/18px 18px,var(--main)}.boom i+i+i{inset:62px 110px;background:var(--pop)}
.s-comic .amount{position:relative;font:italic 400 min(160px,calc(780px/var(--n)))/1 Impact,"Segoe UI Black",sans-serif;color:var(--light);-webkit-text-stroke:16px var(--dark);paint-order:stroke fill;transform:rotate(-6deg)}
.cap{position:absolute;z-index:1;left:6px;top:0;max-width:560px;padding:8px 24px 10px;background:var(--pop);border:6px solid var(--dark);color:var(--dark);text-align:left;transform:rotate(-3deg)}
.s-comic .top{font-size:24px;font-weight:700}.s-comic .name{font-size:max(28px,min(50px,calc(1000px/var(--m))));font-weight:700;line-height:1.1}
.s-comic .message{position:relative;width:max-content;max-width:700px;box-sizing:border-box;margin:-34px 10px 0 auto;padding:20px 40px;background:var(--light);border:6px solid var(--dark);border-radius:60px;color:var(--dark);font-size:36px;font-weight:700;line-height:1.25}
.s-comic .message::before{content:"";position:absolute;left:80px;top:-44px;border:22px solid #0000;border-bottom-color:var(--dark)}

/* 6. Neon tubes on nothing, with a soft dark haze so they read over bright video */
.s-neon{--main:#ff2f9e;--pop:#38f0ff;--dark:#14051f;--light:#ffe9f7;width:780px;padding:36px 40px 44px;background:radial-gradient(closest-side,color-mix(in srgb,var(--dark) 90%,#0000) 40%,#0000)}
.s-neon .top{font-size:28px;font-weight:500;letter-spacing:1px}
.s-neon .name{font:400 max(52px,min(124px,calc(1300px/var(--m))))/1.05 "SignPainter","Snell Roundhand","Segoe Script","Kohinoor Devanagari","Nirmala UI",cursive;color:#fff;text-shadow:0 0 6px var(--main),0 0 18px var(--main),0 0 40px var(--main)}
.s-neon .amount{font:700 min(170px,calc(1050px/var(--n)))/1.1 "Avenir Next","Segoe UI",sans-serif;color:var(--dark);-webkit-text-stroke:5px var(--pop);filter:drop-shadow(0 0 5px var(--pop)) drop-shadow(0 0 20px var(--pop))}
.s-neon svg{display:block;width:520px;height:34px;margin:4px auto 14px;fill:none;stroke:var(--main);stroke-width:6;stroke-linecap:round;filter:drop-shadow(0 0 8px var(--main))}
.s-neon .message{font-size:38px;font-weight:500;line-height:1.3;text-shadow:0 0 10px var(--main)}

/* 7. Receipt, out of a printer */
.s-receipt{--main:#23211c;--pop:#fff;--dark:#23211c;--light:#fbfaf4;width:660px}
.slot{position:relative;z-index:1;height:58px;border-radius:16px;background:linear-gradient(#4a4d52,#25272b)}.slot::before{content:"";position:absolute;left:24px;right:24px;bottom:12px;height:12px;border-radius:6px;background:#000}.slot::after{content:"";position:absolute;right:26px;top:12px;width:14px;height:14px;border-radius:50%;background:#4be37c}
.feed{overflow:hidden;margin:-18px 40px 0;position:relative;z-index:2}
.paper{padding:34px 44px 56px;text-align:left;background:var(--light);color:var(--main);font-family:"Courier New","Kohinoor Devanagari","Nirmala UI",monospace;font-weight:700;-webkit-mask:conic-gradient(from -45deg at bottom,#0000,#000 1deg 89deg,#0000 90deg) 50%/29px 100%}
.s-receipt .top{font-size:27px}.s-receipt .name{font-size:40px;line-height:1.2;padding-bottom:16px;border-bottom:4px dashed}
.s-receipt .total{display:flex;justify-content:space-between;align-items:baseline;padding:14px 0;font-size:34px}.s-receipt .amount{font-size:min(84px,calc(480px/var(--n)));letter-spacing:-3px}
.s-receipt .message{padding-top:16px;border-top:4px dashed;font-size:32px;line-height:1.3}

/* 8. Railway flip board */
.s-board{--main:#2a2e33;--pop:#ffc61a;--dark:#101214;--light:#f4f1e6;display:flex;flex-direction:column;justify-content:center;min-height:440px;width:840px;padding:26px 28px 28px;background:var(--dark);border:10px solid #5b6168;font-family:"Helvetica Neue","Segoe UI","Kohinoor Devanagari","Nirmala UI",sans-serif}
.s-board .top{font-size:28px;font-weight:500;text-align:left}
.tiles{display:flex;flex-wrap:wrap;gap:6px;margin-top:14px;perspective:900px}.tiles b{min-width:44px;padding:0 5px;box-sizing:border-box;border-radius:5px;background:linear-gradient(var(--main) 48.5%,#000 48.5% 51.5%,var(--main) 51.5%);font-size:44px;font-weight:700;line-height:66px;text-align:center}
.s-board .amount{gap:8px;flex-wrap:nowrap}.s-board .amount b{min-width:min(72px,calc(660px/var(--n)));padding:0 3px;color:var(--pop);font-size:min(92px,calc(880px/var(--n)));line-height:126px}
.s-board .message{margin-top:18px;color:var(--pop);font-size:36px;font-weight:500;line-height:1.3;text-align:left}

/* 9. Rangoli */
.s-rangoli{--main:#d11a68;--pop:#ffb31a;--dark:#4b1040;--light:#fff;width:640px}
.flower{position:relative;width:620px;height:620px;margin:0 auto}.flower svg{position:absolute;inset:0;overflow:visible}
.flower .in-disc{position:absolute;inset:120px;display:flex;flex-direction:column;justify-content:center;align-items:center}
.s-rangoli .top{max-width:280px;margin-bottom:10px;font-size:25px;font-weight:600;line-height:1.2}.s-rangoli .name{max-width:350px;font:700 max(27px,min(50px,calc(560px/var(--m))))/1.15 "Baloo 2","Devanagari MT","Kohinoor Devanagari","Nirmala UI",system-ui,sans-serif}.s-rangoli .amount{font-size:min(96px,calc(560px/var(--n)));font-weight:800;line-height:1.15;color:var(--pop)}
.s-rangoli .message{margin-top:8px;font-size:40px;font-weight:700;line-height:1.3}

/* 10. Big words, no background */
.s-words{--main:#1d4fc4;--pop:#ffe100;--dark:#000;--light:#fff;width:860px;font-family:"Avenir Next Condensed","Bahnschrift Condensed","Bahnschrift","Kohinoor Devanagari","Nirmala UI",sans-serif}
.s-words p{color:var(--light);-webkit-text-stroke:14px var(--dark);paint-order:stroke fill}
.s-words .top{display:none}.s-words.test .top{display:block;font-size:32px;font-weight:700;-webkit-text-stroke:0}
.s-words .name{font-size:max(64px,min(140px,calc(1500px/var(--m))));font-weight:900;line-height:1}
.s-words .amount{font:400 min(270px,calc(1550px/var(--n)))/1.05 Impact,"Segoe UI Black",sans-serif;color:var(--pop);-webkit-text-stroke-width:20px}
.s-words .message{font-size:58px;font-weight:800;line-height:1.15}.s-words .message span{display:inline-block}

/* 11. Back of a painted truck */
.s-truck{--main:#a81e22;--pop:#ffc91f;--dark:#123a63;--light:#fff6dc;width:860px;font-family:"Rockwell","Cooper Black","Georgia","Kohinoor Devanagari","Nirmala UI",serif}
.tail{position:relative;padding:36px 44px 34px;border:10px solid var(--dark);border-radius:16px 16px 0 0;background:conic-gradient(from -45deg at 50% 100%,var(--pop) 90deg,#0000 0) 0 0/30px 15px repeat-x,conic-gradient(from 135deg at 50% 0,var(--pop) 90deg,#0000 0) 0 100%/30px 15px repeat-x,conic-gradient(from 225deg at 100% 50%,var(--pop) 90deg,#0000 0) 0 0/15px 30px repeat-y,conic-gradient(from 45deg at 0 50%,var(--pop) 90deg,#0000 0) 100% 0/15px 30px repeat-y,var(--main)}
.tail svg{position:absolute;top:34px;left:34px;width:150px;height:110px}.tail svg+svg{left:auto;right:34px}
.s-truck .top{max-width:480px;margin:0 auto 6px;font-size:27px}.s-truck .name{max-width:480px;margin:0 auto;font-size:max(34px,min(78px,calc(900px/var(--m))));font-weight:800;line-height:1.08;text-shadow:4px 4px 0 var(--dark)}
.horn{display:flex;justify-content:space-between;align-items:center;gap:16px;margin-top:18px;font-size:42px;font-weight:800;color:var(--pop);text-shadow:3px 3px 0 var(--dark)}
.s-truck .amount{padding:4px 28px;border:7px solid var(--light);border-radius:18px;background:var(--dark);color:var(--light);font:900 min(112px,calc(490px/var(--n)))/1.15 system-ui,"Segoe UI Black",sans-serif;text-shadow:none}
.s-truck .message{margin-top:22px;padding:12px 22px;background:var(--light);color:var(--dark);font-size:35px;font-weight:700;line-height:1.3}
.bumper{display:flex;justify-content:space-between;height:46px;padding:0 34px;box-sizing:border-box;align-items:center;border-radius:0 0 12px 12px;background:repeating-linear-gradient(-45deg,var(--pop) 0 26px,var(--dark) 26px 52px)}
.bumper i{width:58px;height:58px;box-sizing:border-box;border:7px solid var(--light);border-radius:50%;background:var(--main)}

/* 12. Auto rickshaw. The windscreen is a fare meter. */
.s-auto{--main:#177a3a;--pop:#ffc400;--dark:#15171a;--light:#fff;width:680px;padding:0 20px 34px}
.canopy{position:relative;margin:0 34px;padding:30px 60px 20px;border-radius:170px 170px 0 0/110px 110px 0 0;background:var(--pop);color:var(--dark)}
.s-auto .top{font-size:26px;font-weight:600}.s-auto .name{font-size:max(28px,min(58px,calc(760px/var(--m))));font-weight:800;line-height:1.12}
.screen{position:relative;margin:0 22px;padding:22px 16px;border:12px solid var(--pop);border-top-width:0;background:linear-gradient(115deg,#0000 55%,#ffffff14 55% 68%,#0000 68%),var(--dark)}
.screen::before,.screen::after{content:"";position:absolute;top:26px;left:-50px;width:26px;height:58px;border-radius:12px;background:var(--dark);border:4px solid var(--pop)}.screen::after{left:auto;right:-50px}
.s-auto .amount{display:flex;justify-content:center;align-items:center;gap:calc(var(--h)*.09);height:var(--h);--h:min(136px,calc(800px/var(--n)));color:var(--pop);font-size:var(--h);font-weight:700;line-height:1}
.s-auto .amount svg{height:100%;overflow:visible;fill:none;stroke:currentColor;stroke-width:12;stroke-linecap:round;transform:skewX(-5deg)}.s-auto .amount .no{opacity:.1}
.nose{position:relative;padding:22px 96px 30px;border-radius:14px 14px 90px 90px;background:var(--main)}.nose::before,.nose::after{content:"";position:absolute;top:24px;left:30px;width:44px;height:44px;border-radius:50%;border:6px solid var(--light);background:var(--pop)}.nose::after{left:auto;right:30px}
.s-auto .message{padding:10px 18px;border:5px solid var(--dark);border-radius:10px;background:var(--light);color:var(--dark);font-size:33px;font-weight:700;line-height:1.28}
.s-auto.bare .nose{height:44px}.wheel{position:absolute;left:50%;bottom:0;width:92px;height:60px;margin-left:-46px;border-radius:0 0 26px 26px;background:var(--dark);z-index:-1}

/* 13. Postcard with a stamp */
.s-postcard{--main:#a3261e;--pop:#2a5ca8;--dark:#22252b;--light:#fbf3df;width:860px;padding:20px;font-family:"Bradley Hand","Segoe Print","Kohinoor Devanagari","Nirmala UI",cursive}
.post{display:flex;min-height:380px;border:18px solid;border-image:repeating-linear-gradient(-45deg,var(--main) 0 26px,var(--light) 26px 44px,var(--pop) 44px 70px,var(--light) 70px 88px) 18;background:var(--light);color:var(--dark);transform:rotate(-1.6deg);text-align:left}
.note{flex:1;min-width:0;display:flex;flex-direction:column;justify-content:center;padding:20px 26px 24px 42px;border-right:3px solid color-mix(in srgb,var(--dark) 30%,var(--light))}
.s-postcard .top{font:600 25px/1.3 system-ui,sans-serif}.s-postcard .name{color:var(--main);font-size:max(36px,min(82px,calc(560px/var(--m))));font-weight:700;line-height:1.15}.s-postcard .message{margin-top:12px;font-size:36px;font-weight:700;line-height:1.3}
.to{position:relative;width:286px;padding:22px 24px;box-sizing:border-box}.to>i{display:block;height:3px;margin:34px 0 0 150px;background:color-mix(in srgb,var(--dark) 35%,var(--light))}.alert.tall.s-postcard .name{font-size:max(34px,min(64px,calc(430px/var(--m))));line-height:1.35}
.stamp{width:234px;height:180px;margin:0 0 0 auto;padding:9px;box-sizing:border-box;background:var(--main);-webkit-mask:conic-gradient(#000 0 0) content-box no-repeat,radial-gradient(circle,#0000 6px,#000 6.5px) -9px -9px/18px 18px;display:grid;place-items:center}
.s-postcard .amount{display:grid;place-items:center;width:188px;height:134px;border:3px solid var(--light);background:repeating-conic-gradient(from 3deg at 50% 120%,#ffffff24 0 6deg,#0000 6deg 12deg);color:var(--light);font:800 min(62px,calc(268px/var(--n)))/1 system-ui,sans-serif}
.to>svg{position:absolute;left:8px;top:150px;width:150px;height:150px;overflow:visible;fill:none;stroke:var(--dark);stroke-width:4;opacity:.75}.to>svg text{fill:var(--dark);stroke:none;font:700 21px system-ui,sans-serif;letter-spacing:1px}

/* 14. Kite */
.s-kite{--main:#d3202b;--pop:#ffcb2e;--dark:#1b2a6b;--light:#fff;width:640px}
.sky{position:relative;width:600px;height:580px;margin:0 auto;transform-origin:50% 45%}.sky svg{position:absolute;inset:0;overflow:visible}
.sky .mid{position:absolute;left:0;right:0;top:252px;transform:translateY(-50%)}
.s-kite .top{max-width:210px;margin:0 auto;font-size:23px;font-weight:600;line-height:1.15}.s-kite .amount{font-size:min(98px,calc(440px/var(--n)));font-weight:800;line-height:1.15;color:var(--pop)}
.s-kite .name{position:relative;width:max-content;max-width:600px;box-sizing:border-box;margin:-50px auto 0;padding:8px 58px 10px;background:var(--pop);color:var(--dark);font-size:max(30px,min(56px,calc(1200px/var(--m))));font-weight:800;line-height:1.15;clip-path:polygon(0 0,100% 0,calc(100% - 26px) 50%,100% 100%,0 100%,26px 50%)}
.s-kite .message{margin-top:12px;font-size:40px;font-weight:700;line-height:1.3}

/* 15. Arcade game */
.s-arcade{--main:#a8431c;--pop:#ffd800;--dark:#1a1440;--light:#fff;width:840px;padding:14px;font-family:"Menlo","Consolas","Kohinoor Devanagari","Nirmala UI",monospace}
.game{position:relative;padding:28px 34px 74px;background:radial-gradient(#fff 0 0) 14px 20%/8px 8px no-repeat,radial-gradient(#fff 0 0) calc(100% - 12px) 34%/8px 8px no-repeat,radial-gradient(#fff 0 0) 20px 62%/6px 6px no-repeat,radial-gradient(#fff 0 0) calc(100% - 20px) 70%/6px 6px no-repeat,radial-gradient(#fff 0 0) 84% 12px/6px 6px no-repeat,radial-gradient(#fff 0 0) 13% 16px/6px 6px no-repeat,var(--dark);box-shadow:-14px 0 0 var(--light),14px 0 0 var(--light),0 -14px 0 var(--light),0 14px 0 var(--light)}
.game::after{content:"";position:absolute;left:0;right:0;bottom:0;height:48px;background:linear-gradient(var(--dark) 0 0) 0 22px/100% 4px no-repeat,linear-gradient(90deg,var(--dark) 4px,#0000 0) 10px 0/52px 22px repeat-x,linear-gradient(90deg,var(--dark) 4px,#0000 0) 36px 26px/52px 22px repeat-x,var(--main);border-top:4px solid var(--light)}
.s-arcade .top{font-size:25px;font-weight:700}.s-arcade .name,.s-arcade .amount{display:flex;justify-content:center;align-items:center;gap:26px}.s-arcade .name{margin-top:12px;color:var(--light)}.s-arcade .amount{margin-top:16px;color:var(--pop)}
.s-arcade canvas{image-rendering:pixelated;filter:drop-shadow(6px 6px 0 var(--main))}.s-arcade .amount svg{width:84px;height:84px}
.s-arcade .message{margin-top:20px;font-size:31px;font-weight:700;line-height:1.32}

/* 16. Cassette */
.s-cassette{--main:#d9592b;--pop:#ffd35c;--dark:#26201d;--light:#fbf4e4;width:800px}
.tape{position:relative;padding:28px 34px 74px;border-radius:26px;background:radial-gradient(circle at 20px 20px,var(--light) 0 7px,#0000 8px),radial-gradient(circle at calc(100% - 20px) 20px,var(--light) 0 7px,#0000 8px),radial-gradient(circle at 20px calc(100% - 20px),var(--light) 0 7px,#0000 8px),radial-gradient(circle at calc(100% - 20px) calc(100% - 20px),var(--light) 0 7px,#0000 8px),var(--dark)}
.tape::after{content:"";position:absolute;left:130px;right:130px;bottom:0;height:52px;background:radial-gradient(circle at 18% 50%,var(--dark) 0 9px,#0000 10px),radial-gradient(circle at 82% 50%,var(--dark) 0 9px,#0000 10px),var(--main);clip-path:polygon(26px 0,calc(100% - 26px) 0,100% 100%,0 100%)}
.label{overflow:hidden;border-radius:14px;background:linear-gradient(var(--main) 0 0) 0 100%/100% 34% no-repeat,var(--light);color:var(--dark);padding:16px 30px 20px}
.s-cassette .top{font-size:24px;font-weight:600}.alert.tall.s-cassette .name{margin-top:8px;line-height:1.35}.s-cassette .name{width:max-content;max-width:100%;margin:0 auto 14px;padding:0 24px;box-sizing:border-box;border-bottom:4px solid var(--dark);font-family:"Bradley Hand","Segoe Print","Kohinoor Devanagari","Nirmala UI",cursive;font-size:max(34px,min(72px,calc(1000px/var(--m))));font-weight:700;line-height:1.08}
.window{display:flex;justify-content:space-between;align-items:center;height:170px;padding:0 20px;border:6px solid var(--light);border-radius:90px;background:var(--dark)}.window svg{width:132px;height:132px;flex:none}
.s-cassette .amount{color:var(--pop);font-size:min(112px,calc(490px/var(--n)));font-weight:800;line-height:1}
.s-cassette .message{margin:18px 6px 6px;font-size:36px;font-weight:600;line-height:1.3;color:var(--light)}

/* 17. Newspaper */
.s-news{--main:#a3161c;--pop:#ffe27a;--dark:#1c1a17;--light:#f4efe2;width:800px;padding:18px;font-family:"Georgia","Times New Roman","Kohinoor Devanagari","Nirmala UI",serif}
.page{padding:20px 40px 0;background:linear-gradient(90deg,#0000 49.6%,#0001 50%,#0000 50.4%),var(--light);color:var(--dark);transform:rotate(1.4deg);box-shadow:0 0 0 2px color-mix(in srgb,var(--dark) 25%,var(--light))}
.mast{font-size:54px;font-weight:700;line-height:1.15;letter-spacing:-1px;padding-bottom:8px;border-bottom:3px solid}.mast+div{height:5px;margin:4px 0 14px;background:var(--dark)}
.s-news .top{font-size:26px;font-style:italic}.s-news .name{font-size:max(46px,min(104px,calc(1160px/var(--m))));font-weight:900;line-height:1.02;letter-spacing:-1px}
.s-news .amount{margin-bottom:12px;color:var(--main);font:900 min(180px,calc(1080px/var(--n)))/1 "Times New Roman",serif;letter-spacing:-3px}
.s-news .message{display:inline;padding:2px 10px;background:linear-gradient(#0000 12%,var(--pop) 12% 92%,#0000 92%);-webkit-box-decoration-break:clone;box-decoration-break:clone;font-size:37px;font-weight:700;font-style:italic;line-height:1.36}
.cols{display:flex;gap:26px;margin-top:20px;height:74px}.cols i{flex:1;background:repeating-linear-gradient(color-mix(in srgb,var(--dark) 30%,var(--light)) 0 5px,#0000 5px 14px)}

/* 18. Small bar */
.s-mini{--main:#0b6b46;--pop:#ffe08a;--dark:#10261c;--light:#fff;width:600px}
.pill{display:flex;align-items:center;gap:18px;min-height:88px;padding:8px 32px 8px 8px;box-sizing:border-box;border-radius:44px;background:var(--dark);text-align:left}.pill svg{width:72px;height:72px;flex:none}.pill div{flex:1;min-width:0}
.s-mini .top{font-size:19px;font-weight:600;line-height:1.2}.s-mini .top:empty{display:none}.s-mini .name{font-size:max(23px,min(37px,calc(560px/var(--m))));font-weight:700;line-height:1.12}.s-mini .amount{color:var(--pop);font-size:min(50px,calc(300px/var(--n)));font-weight:800}
.s-mini .message{width:max-content;max-width:560px;box-sizing:border-box;margin:8px 0 0 28px;padding:8px 22px 10px;border-radius:8px 24px 24px 24px;background:var(--light);color:var(--dark);font-size:27px;font-weight:600;line-height:1.28;text-align:left}

/* 19 and on. The parts of these templates are called .a, .b, .c and .d inside each template. */
.alert{--in:"Kohinoor Devanagari","Nirmala UI";--hand:"Bradley Hand","Segoe Print",var(--in),cursive;--serif:"Georgia","Times New Roman",var(--in),serif;--slab:"Rockwell","Cooper Black","Georgia",var(--in),serif;--mono:"Menlo","Consolas",var(--in),monospace;--cond:"Avenir Next Condensed","Bahnschrift Condensed","Bahnschrift",var(--in),sans-serif}
.art{position:absolute;left:0;top:0;width:100%;height:100%;overflow:visible}.a,.b,.c,.d{position:relative;box-sizing:border-box}

/* Payment speaker, as shops have */
.s-soundbox{--main:#0e5a66;--pop:#ffd166;--dark:#08232b;--light:#fff;width:800px}
.s-soundbox .a{width:540px;margin:0 auto;padding:30px 30px 124px;border-radius:64px 64px 40px 40px;background:linear-gradient(#0000 calc(100% - 14px),#0004 0),var(--main)}
.s-soundbox .a::after{content:"";position:absolute;left:42px;right:42px;bottom:30px;height:72px;background:radial-gradient(circle,var(--dark) 0 6px,#0000 7px) 50% 0/24px 24px}
.s-soundbox .b{padding:20px 20px 22px;border-radius:38px;background:var(--dark)}
.s-soundbox svg{position:absolute;right:-116px;top:80px;width:100px;height:240px;fill:none;stroke:var(--pop);stroke-width:15;stroke-linecap:round;overflow:visible}.s-soundbox svg:first-child{right:auto;left:-116px;transform:scaleX(-1)}
.s-soundbox .top{font-size:26px;font-weight:600}.s-soundbox .name{font-size:max(28px,min(54px,calc(780px/var(--m))));font-weight:800;line-height:1.12}.s-soundbox .amount{color:var(--pop);font-size:min(124px,calc(680px/var(--n)));font-weight:800;line-height:1.1}
.s-soundbox .message{width:max-content;max-width:780px;box-sizing:border-box;margin:20px auto 0;padding:14px 34px 16px;border-radius:38px;background:var(--light);color:var(--dark);font-size:35px;font-weight:600;line-height:1.3}

/* Shagun envelope */
.s-shagun{--main:#a3142a;--pop:#ffd76a;--dark:#4a0713;--light:#fff4dd;width:860px;font-family:var(--serif)}
.s-shagun .a{overflow:hidden;min-height:390px;padding:44px 50px 44px 246px;display:flex;flex-direction:column;justify-content:center;border-radius:12px;background:radial-gradient(circle,#ffffff1f 0 3px,#0000 4px) 0 0/26px 26px,var(--main);box-shadow:inset 0 0 0 12px var(--main),inset 0 0 0 17px var(--pop)}
.s-shagun svg{position:absolute;left:-196px;top:50%;width:400px;height:400px;margin-top:-200px;overflow:visible}
.s-shagun .top{font-size:28px;font-style:italic}.s-shagun .name{font-size:max(34px,min(76px,calc(960px/var(--m))));font-weight:700;line-height:1.1}.s-shagun .amount{color:var(--pop);font:900 min(140px,calc(860px/var(--n)))/1.12 "Times New Roman",serif}
.s-shagun .message{width:730px;box-sizing:border-box;margin:-12px auto 0;padding:14px 30px 18px;background:var(--light);color:var(--dark);font-size:35px;font-weight:700;line-height:1.3;position:relative;border-radius:0 0 12px 12px}

/* Matchbox */
.s-matchbox{--main:#c4281c;--pop:#ffc93c;--dark:#1d2b4f;--light:#fff3d4;width:820px;font-family:var(--slab)}
.s-matchbox .a{display:flex}.s-matchbox .b{flex:1;min-width:0;padding:22px 26px 28px;border:12px solid var(--light);background:repeating-conic-gradient(from 5deg at 50% 66%,var(--pop) 0 10deg,var(--main) 10deg 20deg)}
.s-matchbox .c{width:max-content;max-width:100%;margin:0 auto;padding:10px 34px 12px;background:var(--light);color:var(--dark);border:5px solid var(--dark)}
.s-matchbox .d{width:max-content;margin:18px auto 0;padding:26px 56px;border:8px solid var(--light);border-radius:50%;background:var(--dark)}
.s-matchbox svg{flex:none;width:118px;align-self:stretch;height:auto;background:var(--dark)}
.s-matchbox .top{font-size:24px}.s-matchbox .name{font-size:max(30px,min(60px,calc(860px/var(--m))));font-weight:800;line-height:1.1}.s-matchbox .amount{color:var(--pop);font:900 min(116px,calc(660px/var(--n)))/1 system-ui,sans-serif}
.s-matchbox .message{padding:14px 30px 18px;background:radial-gradient(circle,#ffffff2e 0 2px,#0000 3px) 0 0/11px 11px,var(--dark);font-size:34px;font-weight:700;line-height:1.3}

/* Film poster */
.s-poster{--main:#a51f3a;--pop:#ffd23f;--dark:#2a0f3d;--light:#fff3d6;width:660px}
.s-poster .a{min-height:660px;display:flex;flex-direction:column;justify-content:space-between;padding:34px 30px 0;border:14px solid var(--light);background:repeating-conic-gradient(from 0deg at 50% 64%,var(--main) 0 8deg,var(--dark) 8deg 16deg);overflow:hidden}
.s-poster .top{font-size:28px;font-weight:700}.s-poster .name{margin:12px 0;color:var(--pop);font:900 max(46px,min(150px,calc(1000px/var(--m))))/1 "Arial Black","Segoe UI Black",var(--in),sans-serif;letter-spacing:-2px;transform:rotate(-6deg);text-shadow:2px 2px 0 var(--dark),4px 4px 0 var(--dark),6px 6px 0 var(--dark),8px 8px 0 var(--dark),10px 10px 0 var(--dark)}
.s-poster .amount{font:italic 900 min(190px,calc(930px/var(--n)))/1.05 system-ui,sans-serif;-webkit-text-stroke:16px var(--dark);paint-order:stroke fill}.s-poster .b{color:var(--pop);font-size:36px;letter-spacing:10px;line-height:1;margin:6px 0 24px}
.s-poster .message{margin:0 -30px;padding:16px 34px 20px;background:var(--pop);color:var(--dark);font-size:34px;font-weight:800;line-height:1.25}

/* Warli wall painting */
.s-warli{--main:#8a3a1e;--pop:#ffd9a3;--dark:#4a1c0c;--light:#fff6ea;width:880px}
.s-warli .a{padding:46px 130px 160px;border:10px solid var(--light);background:conic-gradient(from 135deg at 50% 0,var(--light) 90deg,#0000 0) 0 0/32px 16px repeat-x,radial-gradient(circle,#0000001c 0 3px,#0000 4px) 0 0/17px 19px,var(--main)}
.s-warli svg{position:absolute;fill:var(--light);stroke:var(--light);stroke-width:4;stroke-linecap:round;overflow:visible}.s-warli .r{left:0;right:0;bottom:8px;width:100%;height:132px}.s-warli .n{left:22px;top:44px;width:110px;height:110px}.s-warli .t{right:22px;top:36px;width:110px;height:150px}
.s-warli .top{font-size:27px;font-weight:600}.s-warli .name{font-size:max(32px,min(66px,calc(960px/var(--m))));font-weight:800;line-height:1.1}.s-warli .amount{color:var(--pop);font-size:min(132px,calc(860px/var(--n)));font-weight:800;line-height:1.12}.s-warli .message{margin-top:6px;font-size:34px;font-weight:600;line-height:1.3}

/* Glass of chai */
.s-chaiglass{--main:#9a4b18;--pop:#ffd9a0;--dark:#3b1a08;--light:#fff7ea;width:680px}
.s-chaiglass .a{width:460px;height:520px;margin:0 auto}.s-chaiglass .b{position:absolute;left:70px;right:70px;top:222px}
.s-chaiglass .amount{font-size:min(118px,calc(470px/var(--n)));font-weight:800;line-height:1.2}
.s-chaiglass .c{width:max-content;max-width:670px;margin:-52px auto 0;padding:12px 60px 14px;border-radius:26px 26px 70px 70px;background:var(--light);color:var(--dark);border-bottom:12px solid var(--pop)}
.s-chaiglass .top{font-size:25px;font-weight:600}.s-chaiglass .name{font-size:max(30px,min(56px,calc(1000px/var(--m))));font-weight:800;line-height:1.12}.s-chaiglass .message{margin-top:16px;font-size:38px;font-weight:700;line-height:1.3}

/* Samosa */
.s-samosa{--main:#2f7d32;--pop:#f5b041;--dark:#4a2408;--light:#fffaf0;width:680px}
.s-samosa .a{width:620px;height:480px;margin:0 auto}.s-samosa .b{position:absolute;left:90px;right:90px;top:222px;color:var(--dark)}
.s-samosa .amount{font-size:min(122px,calc(470px/var(--n)));font-weight:900;line-height:1.1}.s-samosa .top{font-size:25px;font-weight:700}
.s-samosa .name{width:max-content;max-width:660px;box-sizing:border-box;position:relative;margin:-6px auto 0;padding:8px 48px 11px;border-radius:44px;border:7px solid var(--dark);background:var(--main);font-size:max(30px,min(56px,calc(1080px/var(--m))));font-weight:800;line-height:1.12}
.s-samosa .message{margin-top:14px;font-size:38px;font-weight:700;line-height:1.3}

/* LED sign: the letters are drawn as dots */
.s-led{--main:#4a4f57;--pop:#ff9d2e;--dark:#0d0d0f;--light:#fff1dc;width:880px;padding-top:46px;font-family:var(--mono)}
.s-led::before,.s-led::after{content:"";position:absolute;top:0;left:130px;width:12px;height:60px;background:repeating-linear-gradient(var(--main) 0 10px,#0000 10px 14px)}.s-led::after{left:auto;right:130px}
.s-led .a{padding:26px 26px 30px;border:18px solid var(--main);border-radius:20px;background:radial-gradient(circle,#ffffff17 0 2.4px,#0000 3px) 0 0/9px 9px,var(--dark)}
.s-led .top{font-size:25px;font-weight:700}.s-led .name,.s-led .amount{display:flex;justify-content:center;margin-top:16px}.s-led .amount{color:var(--pop);margin-top:22px}.s-led canvas{image-rendering:pixelated}
.s-led .message{margin-top:24px;font-size:32px;font-weight:700;line-height:1.32}

/* Diya */
.s-diya{--main:#9c3a14;--pop:#ffc53d;--dark:#3a0f2c;--light:#fff8e1;width:760px}
.s-diya .a{width:680px;height:476px;margin:0 auto}.s-diya .b{position:absolute;left:100px;right:100px;top:296px}.s-diya .amount{font-size:min(124px,calc(720px/var(--n)));font-weight:800;line-height:1.05}
.s-diya .c{width:max-content;max-width:740px;margin:-6px auto 0;padding:10px 50px 14px;border-radius:36px;background:var(--dark)}.s-diya .top{font-size:25px;font-weight:600}.s-diya .name{color:var(--pop);font-size:max(30px,min(60px,calc(1140px/var(--m))));font-weight:800;line-height:1.12}
.s-diya .message{margin-top:14px;font-size:38px;font-weight:700;line-height:1.3}

/* Holi */
.s-holi{--main:#d11a75;--pop:#ffd21f;--dark:#2b1a6b;--light:#fff;width:880px}
.s-holi .a{width:880px;height:560px;display:grid;place-items:center}.s-holi .b{max-width:520px}
.s-holi .top{font-size:27px;font-weight:700}.s-holi .name{font-size:max(34px,min(78px,calc(900px/var(--m))));font-weight:900;line-height:1.08}.s-holi .amount{color:var(--pop);font-size:min(146px,calc(620px/var(--n)));font-weight:900;line-height:1.08}
.s-holi .message{margin-top:-14px;font-size:40px;font-weight:800;line-height:1.3;position:relative}

/* Eid moon */
.s-eid{--main:#0f6b5c;--pop:#ffd87a;--dark:#0c1f3f;--light:#f5fbff;width:700px}
.s-eid .a{width:640px;height:640px;margin:0 auto}.s-eid .b{position:absolute;left:80px;right:80px;top:262px;height:300px;display:flex;flex-direction:column;justify-content:center}
.s-eid .top{font-size:26px;font-weight:600}.s-eid .name{font-size:max(30px,min(64px,calc(820px/var(--m))));font-weight:800;line-height:1.12}.s-eid .amount{color:var(--pop);font-size:min(126px,calc(720px/var(--n)));font-weight:800;line-height:1.12}
.s-eid .message{margin-top:16px;font-size:38px;font-weight:700;line-height:1.3}

/* Christmas tree */
.s-xmas{--main:#17693a;--pop:#ffd24a;--dark:#7d1522;--light:#fff;width:700px}
.s-xmas .a{width:620px;height:660px;margin:0 auto}.s-xmas .b{position:absolute;left:110px;right:110px;top:462px}.s-xmas .amount{font-size:min(116px,calc(560px/var(--n)));font-weight:800;line-height:1}
.s-xmas .c{width:max-content;max-width:680px;margin:-46px auto 0;padding:10px 46px 14px;border-radius:14px;background:var(--dark);border:6px solid var(--light)}.s-xmas .top{font-size:25px;font-weight:600}.s-xmas .name{font-size:max(30px,min(58px,calc(1040px/var(--m))));font-weight:800;line-height:1.12}
.s-xmas .message{margin-top:14px;font-size:38px;font-weight:700;line-height:1.3}

/* Birthday cake */
.s-cake{--main:#b02a5f;--pop:#ffd34f;--dark:#3f1026;--light:#fff5f0;width:800px}
.s-cake svg{display:block;width:400px;height:104px;margin:0 auto -4px}
.s-cake .b{width:540px;margin:0 auto;padding:20px 30px 22px;border-radius:30px 30px 0 0;background:var(--light);color:var(--dark)}
.s-cake .c{width:720px;margin:0 auto;padding:66px 30px 22px;border-radius:26px 26px 0 0;background:radial-gradient(circle,var(--pop) 30px,#0000 31px) 0 -16px/72px 72px repeat-x,linear-gradient(var(--pop) 0 0) 0 0/100% 21px no-repeat,var(--main)}
.s-cake .d{height:24px;border-radius:12px;background:var(--light)}
.s-cake .top{font-size:26px;font-weight:600}.s-cake .name{font-size:max(30px,min(62px,calc(880px/var(--m))));font-weight:800;line-height:1.1}.s-cake .amount{font-size:min(140px,calc(960px/var(--n)));font-weight:800;line-height:1.1}
.s-cake .message{margin-top:16px;font-size:38px;font-weight:700;line-height:1.3}

/* Pumpkin */
.s-pumpkin{--main:#b84a08;--pop:#ffc42e;--dark:#24102f;--light:#fff4e2;width:740px}
.s-pumpkin .a{width:680px;height:550px;margin:0 auto}.s-pumpkin .b{position:absolute;left:130px;right:130px;top:398px}.s-pumpkin .amount{color:var(--pop);font-size:min(104px,calc(500px/var(--n)));font-weight:900;line-height:1.1}
.s-pumpkin .c{width:max-content;max-width:720px;margin:10px auto 0;padding:8px 46px 12px;border-radius:14px;background:var(--dark)}.s-pumpkin .top{font-size:25px;font-weight:600}.s-pumpkin .name{font-size:max(30px,min(60px,calc(1100px/var(--m))));font-weight:800;line-height:1.12}
.s-pumpkin .message{margin-top:14px;font-size:38px;font-weight:700;line-height:1.3}

/* Ghost */
.s-ghost{--main:#6235c4;--pop:#b9ffb0;--dark:#221a3a;--light:#faf8ff;width:700px}
.s-ghost .a{width:600px;height:650px;margin:0 auto}.s-ghost .b{position:absolute;left:62px;right:62px;top:304px;height:266px;display:flex;flex-direction:column;justify-content:center;color:var(--dark)}
.s-ghost .top{font-size:27px;font-weight:600}.s-ghost .name{font-size:max(32px,min(70px,calc(860px/var(--m))));font-weight:800;line-height:1.08}.s-ghost .amount{color:var(--main);font-size:min(124px,calc(610px/var(--n)));font-weight:900;line-height:1.1}
.s-ghost .message{margin-top:8px;font-size:38px;font-weight:700;line-height:1.3}

/* Quest scroll */
.s-scroll{--main:#8c1c13;--pop:#d9a859;--dark:#362111;--light:#f7e6bf;width:820px;font-family:var(--serif)}
.s-scroll .a{z-index:1;height:56px;margin:0 24px;border-radius:28px;background:linear-gradient(#0000 60%,#0003),var(--pop);box-shadow:-18px 0 0 -8px var(--main),18px 0 0 -8px var(--main)}
.s-scroll .b{margin:-14px 60px;padding:44px 50px 54px;background:linear-gradient(90deg,var(--pop),#0000 7% 93%,var(--pop)),var(--light);color:var(--dark)}
.s-scroll svg{position:absolute;z-index:2;right:34px;bottom:-34px;width:130px;height:130px}
.s-scroll .top{font-size:28px;font-style:italic}.s-scroll .name{font-size:max(36px,min(80px,calc(1040px/var(--m))));font-weight:700;line-height:1.08}.s-scroll .amount{color:var(--main);font:900 min(150px,calc(930px/var(--n)))/1.1 "Times New Roman",serif}.s-scroll .message{font-size:36px;font-weight:700;font-style:italic;line-height:1.32}

/* Role-playing game battle */
.s-battle{--main:#2743b8;--pop:#ffe14a;--dark:#0b1240;--light:#fff;width:880px;font-family:var(--mono)}
.s-battle .a,.s-battle .b{border:7px solid var(--light);border-radius:20px;background:linear-gradient(var(--main),var(--dark));box-shadow:0 0 0 5px var(--dark);text-align:left}
.s-battle .a{width:max-content;min-width:440px;max-width:760px;margin:5px 5px 0;padding:16px 28px 20px}.s-battle .a i{display:block;height:16px;margin-top:10px;border:4px solid var(--light);border-radius:14px;background:linear-gradient(90deg,var(--pop) 84%,var(--dark) 0)}
.s-battle .b{margin:0 5px 5px;padding:22px 60px 24px 32px}.s-battle .b::after{content:"";position:absolute;right:24px;bottom:22px;border:13px solid #0000;border-top:18px solid var(--light);border-bottom:0}
.s-battle .name{font-size:max(28px,min(46px,calc(1000px/var(--m))));font-weight:700;line-height:1.15}.s-battle .amount{color:var(--pop);font:900 min(180px,calc(1080px/var(--n)))/1.15 system-ui,sans-serif;-webkit-text-stroke:20px var(--dark);paint-order:stroke fill}
.s-battle .top{font-size:30px;font-weight:700}.s-battle .message{margin-top:6px;font-size:33px;font-weight:700;line-height:1.35}

/* Cyberpunk */
.s-cyber{--main:#d61b6f;--pop:#f7f01a;--dark:#0b0a16;--light:#d9fbff;width:900px;font-family:var(--cond)}
.s-cyber .a{padding:32px 60px 58px 66px;text-align:left;background:repeating-linear-gradient(#ffffff12 0 2px,#0000 2px 7px),linear-gradient(90deg,var(--main) 18px,#0000 0),var(--dark);clip-path:polygon(0 0,calc(100% - 74px) 0,100% 74px,100% 100%,84px 100%,0 calc(100% - 84px))}
.s-cyber .b{width:max-content;margin:12px 0 0 -30px;padding:4px 74px 6px 30px;background:var(--pop);color:var(--dark);clip-path:polygon(0 0,100% 0,calc(100% - 46px) 100%,0 100%)}
.s-cyber .a>i{position:absolute;right:44px;bottom:18px;width:210px;height:26px;background:repeating-linear-gradient(90deg,var(--pop) 0 4px,#0000 4px 9px,var(--pop) 9px 18px,#0000 18px 22px)}
.s-cyber .top{font-size:30px;font-weight:600;letter-spacing:1px}.s-cyber .name{font-size:max(36px,min(88px,calc(1240px/var(--m))));font-weight:800;line-height:1.05;text-shadow:4px 0 0 var(--main)}.s-cyber .amount{font:900 min(136px,calc(980px/var(--n)))/1.1 var(--mono);letter-spacing:-4px}.s-cyber .message{margin-top:18px;font-size:39px;font-weight:600;line-height:1.28}

/* Trading card */
.s-card{--main:#1c6fae;--pop:#ffd257;--dark:#14223a;--light:#fffbea;width:560px}
.s-card .a{padding:20px;border:9px solid var(--dark);border-radius:38px;background:var(--pop)}.s-card .b,.s-card .d{border-radius:14px;background:var(--light);color:var(--dark)}
.s-card .b{padding:8px 20px 10px}.s-card .c{display:grid;place-items:center;height:330px;margin:14px 0;border:9px solid var(--light);background:repeating-conic-gradient(from 6deg at 50% 50%,var(--main) 0 12deg,var(--dark) 12deg 24deg)}.s-card .d{padding:14px 22px 18px}
.s-card .c svg{position:absolute;left:50%;top:50%;width:300px;height:300px;margin:-158px 0 0 -150px}
.s-card .name{font-size:max(28px,min(50px,calc(760px/var(--m))));font-weight:800;line-height:1.12}.s-card .amount{position:relative;font-size:min(136px,calc(690px/var(--n)));font-weight:900;line-height:1;-webkit-text-stroke:16px var(--dark);paint-order:stroke fill}.s-card .top{font-size:26px;font-weight:700}.s-card .message{margin-top:4px;font-size:31px;font-weight:600;line-height:1.28}

/* Cricket jersey, from the back */
.s-jersey{--main:#1b5cb5;--pop:#ffa034;--dark:#0c2550;--light:#fff;width:720px}
.s-jersey .a{width:700px;height:680px;margin:0 auto}.s-jersey .b{position:absolute;left:164px;right:164px;top:124px;height:470px;display:flex;flex-direction:column;justify-content:center}
.s-jersey .name{font:800 max(32px,min(78px,calc(700px/var(--m))))/1.08 var(--cond);letter-spacing:1px}.s-jersey .amount{font-size:min(140px,calc(530px/var(--n)));font-weight:900;line-height:1.25;-webkit-text-stroke:12px var(--dark);paint-order:stroke fill;color:var(--pop)}.s-jersey .top{order:3;font-size:25px;font-weight:600}
.s-jersey .message{margin-top:4px;font-size:38px;font-weight:700;line-height:1.3}

/* Ground scoreboard with floodlights */
.s-score{--main:#1d5a34;--pop:#ffd93b;--dark:#0c1f14;--light:#fff;width:880px}
.s-score>svg{display:block;width:860px;height:150px;margin:0 auto -8px}.s-score .a{padding:20px 26px 26px;border:14px solid var(--dark);background:var(--main)}
.s-score .b{display:flex;gap:16px;margin-top:12px}.s-score .c,.s-score .d{background:var(--dark);padding:18px 24px}.s-score .d{display:grid;align-content:center}.s-score .c{flex:1;min-width:0;display:flex;align-items:center;justify-content:center}
.s-score .top{font-size:28px;font-weight:700}.s-score .name{font:800 max(30px,min(74px,calc(560px/var(--m))))/1.1 var(--cond)}
.s-score .amount{display:flex;align-items:center;gap:calc(var(--h)*.1);height:var(--h);--h:min(116px,calc(560px/var(--n)));color:var(--pop);font-size:var(--h);font-weight:700;line-height:1}.s-score .amount svg{height:100%;overflow:visible;fill:none;stroke:currentColor;stroke-width:12;stroke-linecap:round;transform:skewX(-5deg)}.s-score .amount .no{opacity:.12}
.s-score .message{margin-top:16px;font-size:35px;font-weight:700;line-height:1.3}

/* Old television */
.s-tv{--main:#8f4a22;--pop:#8dffcf;--dark:#122320;--light:#f2fff9;width:880px;padding-top:110px}
.s-tv>svg{position:absolute;left:260px;top:0;width:320px;height:124px}
.s-tv .a{margin-bottom:34px;padding:34px 178px 34px 34px;border:9px solid var(--dark);border-radius:44px;background:repeating-linear-gradient(3deg,#0000001f 0 5px,#0000 5px 17px),var(--main)}
.s-tv .a::before,.s-tv .a::after{content:"";position:absolute;bottom:-42px;left:110px;width:34px;height:36px;background:var(--dark);transform:skewX(14deg)}.s-tv .a::after{left:auto;right:110px;transform:skewX(-14deg)}
.s-tv .b{min-height:390px;box-sizing:border-box;padding:28px 34px;display:flex;flex-direction:column;justify-content:center;border:9px solid var(--dark);border-radius:70px/56px;background:repeating-linear-gradient(#ffffff14 0 3px,#0000 3px 9px),radial-gradient(#ffffff26,#0000 70%),var(--dark)}
.s-tv .c{position:absolute;right:38px;top:44px;width:100px;height:calc(100% - 88px);background:repeating-linear-gradient(var(--dark) 0 8px,#0000 8px 18px) 0 100%/100% 118px no-repeat}.s-tv .c i{display:block;width:84px;height:84px;margin:0 auto 22px;box-sizing:border-box;border:9px solid var(--dark);border-radius:50%;background:linear-gradient(90deg,#0000 44%,var(--dark) 44% 56%,#0000 56%),var(--light)}
.s-tv .top{font-size:27px;font-weight:600}.s-tv .name{font-size:max(32px,min(74px,calc(980px/var(--m))));font-weight:800;line-height:1.1}.s-tv .amount{color:var(--pop);font-size:min(140px,calc(860px/var(--n)));font-weight:800;line-height:1.1}.s-tv .message{font-size:33px;font-weight:600;line-height:1.3}

/* Old computer window */
.s-window{--main:#0a2a8c;--pop:#ffd84a;--dark:#15171c;--light:#d9d9d6;width:820px;font-family:"Tahoma","Verdana",var(--in),sans-serif}
.s-window .a{padding:8px;border:5px solid;border-color:#fff #6d6d6d #6d6d6d #fff;outline:4px solid var(--dark);margin:4px;background:var(--light);color:var(--dark);text-align:left}
.s-window .b{display:flex;align-items:center;gap:8px;height:58px;padding:0 8px 0 18px;background:var(--main);color:var(--light);font-size:29px;font-weight:700}.s-window .b span{flex:1}.s-window .b i,.s-window .d{box-sizing:border-box;border:4px solid;border-color:#fff #6d6d6d #6d6d6d #fff;background:var(--light);color:var(--dark);font-style:normal;text-align:center}.s-window .b i{width:44px;height:42px;font-size:26px;line-height:32px}
.s-window .c{display:flex;gap:30px;align-items:center;padding:28px 26px 20px}.s-window .c svg{flex:none;width:150px;height:150px}.s-window .c div{min-width:0}
.s-window .d{width:200px;margin:0 auto 18px;padding:8px 0 10px;font-size:29px}
.s-window .top{font-size:28px}.s-window .name{font-size:max(32px,min(58px,calc(920px/var(--m))));font-weight:700;line-height:1.12}.s-window .amount{color:var(--main);font-size:min(118px,calc(790px/var(--n)));font-weight:700;line-height:1.15;letter-spacing:-3px}.s-window .message{margin-top:4px;font-size:31px;line-height:1.35}

/* Vinyl record */
.s-vinyl{--main:#c2451e;--pop:#ffc857;--dark:#191417;--light:#fff3de;width:900px}
.s-vinyl .a{height:470px}.s-vinyl .b{position:absolute;right:14px;top:14px;width:442px;height:442px;border-radius:50%;background:radial-gradient(circle,#0000 0 112px,#0000 113px),repeating-radial-gradient(circle,#ffffff21 0 2px,#0000 2px 11px),var(--dark)}
.s-vinyl .b i{position:absolute;inset:0;border-radius:50%;background:conic-gradient(#0000 20deg,#ffffff38 45deg,#0000 70deg 200deg,#ffffff38 225deg,#0000 250deg)}
.s-vinyl .amount{position:absolute;inset:104px;display:grid;place-items:center;border:8px solid var(--light);border-radius:50%;background:var(--pop);color:var(--dark);font-size:min(74px,calc(300px/var(--n)));font-weight:900}
.s-vinyl .c{position:absolute;left:0;top:0;width:470px;height:470px;padding:40px 34px;display:flex;flex-direction:column;justify-content:flex-end;text-align:left;background:radial-gradient(circle at 100% 0,var(--pop) 0 70px,var(--dark) 71px 120px,var(--pop) 121px 170px,var(--dark) 171px 220px,#0000 221px),var(--main)}
.s-vinyl .top{font-size:27px;font-weight:600}.s-vinyl .name{font-size:max(36px,min(88px,calc(740px/var(--m))));font-weight:900;line-height:1.02;letter-spacing:-1px}
.s-vinyl .message{padding:14px 34px 18px;background:var(--light);color:var(--dark);font-size:34px;font-weight:700;line-height:1.3;text-align:left}

/* Film clapperboard */
.s-clapper{--main:#b3261e;--pop:#ffd447;--dark:#1a1c20;--light:#fff;width:840px;padding-top:76px}
.s-clapper .a{height:74px;margin:0 10px;background:repeating-linear-gradient(-60deg,var(--light) 0 46px,var(--dark) 46px 92px);border:6px solid var(--dark)}.s-clapper .a:first-child{transform-origin:0 100%;transform:rotate(-5deg)}
.s-clapper .b{margin:0 10px;border:6px solid var(--dark);background:var(--dark);text-align:left}.s-clapper .c{padding:18px 32px 18px;border-bottom:4px solid var(--light)}.s-clapper .d{padding:4px 32px;background:var(--main);text-align:center}
.s-clapper .top{font-size:27px;font-weight:600}.s-clapper .name{font-size:max(34px,min(78px,calc(1200px/var(--m))));font-weight:800;line-height:1.1}.s-clapper .amount{font-size:min(150px,calc(1100px/var(--n)));font-weight:900;line-height:1.15}.s-clapper .message{padding:16px 32px 20px;border-top:4px solid var(--light);font-family:var(--hand);font-size:38px;font-weight:700;line-height:1.3}

/* Boarding pass */
.s-boarding{--main:#0d4f8b;--pop:#ffc93d;--dark:#10233c;--light:#fff;width:920px}
.s-boarding .a{display:flex;min-height:370px;color:var(--dark);text-align:left;-webkit-mask:radial-gradient(circle at calc(100% - 330px) 0,#0000 24px,#000 25px) 0 0/100% 51% no-repeat,radial-gradient(circle at calc(100% - 330px) 100%,#0000 24px,#000 25px) 0 100%/100% 50% no-repeat}
.s-boarding .b{flex:1;min-width:0;padding:0 34px 26px;background:linear-gradient(var(--main) 84px,var(--light) 0)}.s-boarding .c{width:330px;padding:0 26px 26px;border-left:5px dashed var(--dark);background:linear-gradient(var(--main) 84px,var(--light) 0);display:flex;flex-direction:column}
.s-boarding .d{display:flex;align-items:center;justify-content:space-between;height:84px;color:var(--light)}.s-boarding .d svg{width:58px;height:58px}
.s-boarding .c>i{height:92px;background:repeating-linear-gradient(90deg,var(--dark) 0 5px,#0000 5px 9px,var(--dark) 9px 19px,#0000 19px 24px,var(--dark) 24px 27px,#0000 27px 34px)}
.s-boarding .top{font-size:29px;font-weight:700}.s-boarding .name{margin-top:24px;font-size:max(36px,min(86px,calc(880px/var(--m))));font-weight:800;line-height:1.06}.s-boarding .message{margin-top:12px;font-size:34px;font-weight:600;line-height:1.3}.s-boarding .amount{flex:1;display:grid;place-items:center;color:var(--main);font-size:min(92px,calc(390px/var(--n)));font-weight:900;line-height:1.1}

/* Cafe chalkboard */
.s-chalk{--main:#96602c;--pop:#ffe28a;--dark:#24332c;--light:#fbfdf8;width:840px;padding-top:74px;font-family:"Chalkduster","Segoe Print",var(--in),cursive}
.s-chalk>svg{position:absolute;left:220px;top:0;width:400px;height:90px}.s-chalk .a{padding:30px 40px 34px;border:24px solid var(--main);border-radius:10px;background:radial-gradient(ellipse at 22% 74%,#ffffff17,#0000 40%),radial-gradient(ellipse at 78% 22%,#ffffff14,#0000 44%),var(--dark)}
.s-chalk .a svg{position:absolute;left:26px;top:26px;width:108px;height:108px;opacity:.85}.s-chalk .a svg+svg{left:auto;right:26px}.s-chalk .b{height:12px;margin:2px auto 14px;width:62%;border-bottom:5px solid var(--light);border-radius:50%;opacity:.8}
.s-chalk .top{max-width:500px;margin:0 auto;font-size:27px}.s-chalk .name{max-width:520px;margin:0 auto;font-size:max(32px,min(66px,calc(760px/var(--m))));line-height:1.2}.s-chalk .amount{color:var(--pop);font-size:min(124px,calc(900px/var(--n)));line-height:1.15}.s-chalk .message{font-size:34px;line-height:1.36}

/* Terminal */
.s-terminal{--main:#3a4350;--pop:#6dff9c;--dark:#0b0f14;--light:#e4edf5;width:880px;font-family:var(--mono)}
.s-terminal .a{border-radius:20px;overflow:hidden;background:var(--dark);border:4px solid var(--main);text-align:left}.s-terminal .b{display:flex;gap:14px;align-items:center;height:58px;padding:0 24px;background:var(--main)}.s-terminal .b i{width:22px;height:22px;border-radius:50%;background:var(--light)}.s-terminal .b i:first-child{background:var(--pop)}
.s-terminal .c{padding:24px 34px 30px}.s-terminal .d{color:var(--pop);font-size:30px;font-weight:700;margin-bottom:8px}
.s-terminal .top{font-size:28px}.s-terminal .name{font-size:max(32px,min(66px,calc(1160px/var(--m))));font-weight:700;line-height:1.16}.s-terminal .amount{color:var(--pop);font-size:min(128px,calc(1120px/var(--n)));font-weight:700;line-height:1.2;letter-spacing:-4px}.s-terminal .message{font-size:32px;line-height:1.4}
.s-terminal .c::after{content:"";display:block;width:24px;height:40px;margin-top:12px;background:var(--pop);animation:cursor 1s steps(1) infinite}

/* Cat with a sign */
.s-cat{--main:#c23b5e;--pop:#ffb45c;--dark:#33202a;--light:#fffaf2;width:740px}
.s-cat .a{width:460px;height:316px;margin:0 auto}.s-cat .b{margin:-40px auto 0;padding:52px 36px 32px;border:10px solid var(--dark);border-radius:32px;background:var(--light);color:var(--dark)}
.s-cat .b>svg{position:absolute;left:50%;top:-46px;width:520px;height:92px;margin-left:-260px}
.s-cat .top{font-size:27px;font-weight:600}.s-cat .name{font-size:max(32px,min(72px,calc(1100px/var(--m))));font-weight:800;line-height:1.1}.s-cat .amount{color:var(--main);font-size:min(134px,calc(960px/var(--n)));font-weight:900;line-height:1.12}.s-cat .message{font-size:35px;font-weight:600;line-height:1.3}

/* Cherry blossom */
.s-sakura{--main:#bf2a4a;--pop:#ffc0d3;--dark:#3b1f2b;--light:#fff6f3;width:880px;padding:16px 10px 10px}
.s-sakura .a{display:flex;align-items:center;min-height:390px;padding:34px 370px 34px 48px;border-radius:14px;background:var(--light);color:var(--dark);text-align:left}
.s-sakura .c{position:absolute;right:36px;top:50%;width:310px;height:310px;margin-top:-140px;border-radius:50%;background:var(--main);display:grid;place-items:center;color:var(--light)}.s-sakura .a>svg{position:absolute;right:-6px;left:auto;top:-22px;width:520px;height:230px}
.s-sakura .top{font-size:27px;font-weight:600}.s-sakura .name{font:700 max(34px,min(80px,calc(720px/var(--m))))/1.1 var(--serif)}.s-sakura .message{margin-top:12px;font-size:34px;font-weight:600;line-height:1.34}.s-sakura .amount{padding-top:34px;font-size:min(108px,calc(410px/var(--n)));font-weight:800}
.s-sakura .d{position:absolute;inset:0;overflow:hidden;pointer-events:none}.s-sakura .d i{position:absolute;top:-30px;width:24px;height:18px;border-radius:100% 0 100% 0;background:var(--pop);animation:petal 5s linear infinite}

/* Planet with rings */
.s-planet{--main:#6b2fb3;--pop:#ffc65c;--dark:#160b33;--light:#fff;width:840px}
.s-planet .a{width:820px;height:520px;margin:0 auto}.s-planet .b{position:absolute;left:210px;right:210px;top:128px}
.s-planet .top{font-size:25px;font-weight:600;line-height:1.15}.s-planet .amount{font-size:min(140px,calc(590px/var(--n)));font-weight:900;line-height:1.15}
.s-planet .name{position:relative;margin-top:-14px;font-size:max(36px,min(78px,calc(1300px/var(--m))));font-weight:900;line-height:1.1}.s-planet .message{margin-top:8px;font-size:38px;font-weight:700;line-height:1.3}

/* Hot-air balloon */
.s-balloon{--main:#c8322b;--pop:#ffc93a;--dark:#1c2c54;--light:#fffaf0;width:700px}
.s-balloon .a{width:600px;height:730px;margin:0 auto}.s-balloon .b{position:absolute;left:24px;right:24px;top:210px;padding:12px 10px 16px;background:var(--dark);border-block:8px solid var(--light)}
.s-balloon .top{font-size:26px;font-weight:600}.s-balloon .amount{color:var(--pop);font-size:min(136px,calc(780px/var(--n)));font-weight:900;line-height:1.05}
.s-balloon .name{position:relative;width:max-content;max-width:680px;box-sizing:border-box;margin:-64px auto 0;padding:8px 46px 12px;border-radius:16px;background:var(--dark);border:7px solid var(--light);font-size:max(30px,min(58px,calc(1080px/var(--m))));font-weight:800;line-height:1.12}.s-balloon .message{margin-top:14px;font-size:38px;font-weight:700;line-height:1.3}

/* Glass */
.s-glass{--main:#2f6df0;--pop:#a9d4ff;--dark:#101722;--light:#fff;width:900px}
.s-glass .a{display:flex;align-items:center;gap:36px;padding:32px 46px;border-radius:44px;text-align:left}.s-glass .a::before,.s-glass .a::after{content:"";position:absolute;inset:0;border-radius:inherit}
.s-glass .a::before{background:var(--dark);opacity:.76}.s-glass .a::after{border:2px solid #ffffff73;background:linear-gradient(160deg,#ffffff38,#ffffff0a 42%,#0000 60%)}
.s-glass .amount,.s-glass .b{z-index:1}.s-glass .amount{position:relative;padding-right:36px;border-right:2px solid #ffffff59;font-size:min(108px,calc(640px/var(--n)));font-weight:700;letter-spacing:-3px;line-height:1.2}.s-glass .b{flex:1;min-width:0}
.s-glass .top{color:var(--pop);font-size:25px;font-weight:600}.s-glass .name{font-size:max(30px,min(56px,calc(720px/var(--m))));font-weight:700;line-height:1.14}.s-glass .message{margin-top:6px;font-size:32px;font-weight:500;line-height:1.32}

/* Thin lines */
.s-line{--main:#7a6a45;--pop:#f3d9a0;--dark:#0e0f12;--light:#fff;width:980px;padding:32px 130px 36px;background:linear-gradient(90deg,#0000,var(--dark) 24% 76%,#0000)}
.s-line::before,.s-line::after{content:"";position:absolute;left:0;right:0;top:0;height:4px;background:linear-gradient(90deg,#0000,var(--pop) 25% 75%,#0000)}.s-line::after{top:auto;bottom:0}
.s-line .top{font-size:27px;font-weight:400}.s-line .name{font-size:max(34px,min(68px,calc(1100px/var(--m))));font-weight:300;line-height:1.16}.s-line .amount{color:var(--pop);font-size:min(120px,calc(1000px/var(--n)));font-weight:200;line-height:1.15}.s-line .message{margin-top:4px;font:italic 400 35px/1.36 var(--serif)}

/* Highway sign */
.s-highway{--main:#0a6240;--pop:#ffd21f;--dark:#17201c;--light:#fff;width:840px;font-family:"DIN Alternate","Bahnschrift","Avenir Next",var(--in),sans-serif}
.s-highway::before,.s-highway::after{content:"";position:absolute;top:30px;bottom:0;left:150px;width:30px;background:linear-gradient(90deg,#ffffff4d 30%,#0000 0),var(--dark)}.s-highway::after{left:auto;right:150px}
.s-highway .a{z-index:1;display:flex;align-items:center;gap:30px;padding:30px 40px 32px;border:9px solid var(--light);outline:9px solid var(--main);margin:9px;border-radius:30px;background:var(--main);text-align:left}.s-highway .a svg{flex:none;width:150px;height:250px}.s-highway .b{flex:1;min-width:0}
.s-highway .c{z-index:1;width:max-content;max-width:760px;margin:20px auto 34px}
.s-highway .top{font-size:29px;font-weight:600}.s-highway .name{font-size:max(36px,min(84px,calc(920px/var(--m))));font-weight:700;line-height:1.08}.s-highway .amount{font-size:min(140px,calc(830px/var(--n)));font-weight:700;line-height:1.1}.s-highway .message{padding:14px 32px 17px;border:7px solid var(--dark);border-radius:18px;background:var(--pop);color:var(--dark);font-size:35px;font-weight:700;line-height:1.28}

/* Heart */
.s-heart{--main:#c4153f;--pop:#ffc9d6;--dark:#4a0719;--light:#fff;width:760px}
.s-heart .a{width:680px;height:590px;margin:0 auto}.s-heart .b{position:absolute;left:90px;right:90px;top:132px;height:260px;display:flex;flex-direction:column;justify-content:center}
.s-heart .top{font-size:27px;font-weight:600}.s-heart .name{font-size:max(32px,min(70px,calc(900px/var(--m))));font-weight:800;line-height:1.08}.s-heart .amount{color:var(--light);font-size:min(138px,calc(660px/var(--n)));font-weight:900;line-height:1.08}
.s-heart .message{margin-top:4px;font-size:39px;font-weight:700;line-height:1.3}

/* The animated overlays: a live picture (canvas) with the words on top. .flat: this computer can't draw them, so the number is plain. */
.live{position:absolute;left:0;top:0;width:100%;height:100%}.live~p{position:absolute;margin:0}.live~.amount{left:0;right:0;opacity:0;font-weight:900;color:var(--pop)}.flat .live~.amount{opacity:1}.flat .live{display:none}
.s-gold{--main:#7a4a12;--pop:#ffc23d;--dark:#0d0a08;--light:#fff4dc;width:1000px;height:620px}.s-gold .top{left:0;right:0;top:104px;font-size:27px;font-weight:500;color:var(--pop)}.s-gold .name{left:120px;right:120px;top:138px;font-size:54px;font-weight:700;line-height:1.15}.s-gold .amount{top:215px;font-size:150px}.s-gold .message{left:110px;right:110px;top:426px;height:84px;display:grid;place-content:center;font-size:33px;font-weight:500;line-height:1.25}.s-gold.flat{background:var(--dark);border:8px solid var(--pop);border-radius:64px}
.s-mayur{--main:#0a78b8;--pop:#ffc84a;--dark:#04233f;--light:#fff8e4;width:1000px;height:920px}.s-mayur .top{left:0;right:0;top:584px;font-size:25px;font-weight:500;color:var(--pop)}.s-mayur .name{left:110px;right:110px;top:612px;font-size:48px;font-weight:700;line-height:1.15}.s-mayur .amount{top:680px;font-size:100px}.s-mayur .message{left:100px;right:100px;top:800px;height:76px;display:grid;place-content:center;font-size:29px;font-weight:500;line-height:1.25}.s-mayur.flat::before{content:"";position:absolute;inset:562px 54px 24px;background:var(--dark);border:8px solid var(--pop);border-radius:34px}
.s-aatish{--main:#c22f8e;--pop:#ffc24d;--dark:#0b0f38;--light:#fff6e2;width:1000px;height:720px;text-shadow:0 2px 8px var(--dark),0 0 3px var(--dark)}.s-aatish .top{left:0;right:0;top:84px;font-size:27px;font-weight:500;color:var(--pop)}.s-aatish .name{left:120px;right:120px;top:116px;font-size:54px;font-weight:700;line-height:1.15}.s-aatish .amount{top:225px;font-size:150px}.s-aatish .message{left:110px;right:110px;top:410px;height:78px;display:grid;place-content:center;font-size:32px;font-weight:500;line-height:1.25}.s-aatish.flat::before{content:"";position:absolute;inset:46px 40px;background:var(--dark);border:3px solid var(--pop);border-radius:48px}
.s-gold.test .top{top:82px}.s-mayur.test .top{top:573px;font-size:22px;padding:2px 14px}.s-aatish.test .top{top:64px}.s-gold.bare:not(.test) .top{top:122px}.s-gold.bare .name{top:158px}.s-mayur.bare:not(.test) .top{top:596px}.s-mayur.bare .name{top:626px}.s-aatish.bare:not(.test) .top{top:98px}.s-aatish.bare .name{top:132px}

/* A test must never look like money. */
.alert.test .top{width:max-content;max-width:none;margin:0 auto 6px;padding:3px 16px;box-sizing:border-box;border:2px solid #fff;border-radius:8px;background:#a92116;color:#fff;text-shadow:none}
.s-ticker.test .top,.s-chat.test .top,.s-comic.test .top,.s-receipt.test .top,.s-board.test .top{margin-left:0}
.s-postcard.test .top,.s-mini.test .top,.s-cyber.test .top,.s-window.test .top,.s-vinyl.test .top,.s-clapper.test .top,.s-boarding.test .top,.s-terminal.test .top,.s-sakura.test .top,.s-glass.test .top,.s-highway.test .top,.s-battle.test .top{margin-left:0}.s-samosa.test .top,.s-planet.test .top,.s-heart.test .top,.s-jersey.test .top,.s-ghost.test .top{font-size:22px;padding:3px 10px}.s-rangoli.test .top,.s-kite.test .top{font-size:22px;padding:3px 10px}.s-mini.test .top{margin-bottom:2px;font-size:19px;padding:1px 10px}

/* Colours for any template. Without one, a template keeps its own. */
.alert[data-theme=green]{--main:#0b6b46;--pop:#ffe08a;--dark:#06301f;--light:#f1fbf5}
.alert[data-theme=marigold]{--main:#b3470a;--pop:#ffc738;--dark:#431505;--light:#fff5df}
.alert[data-theme=pink]{--main:#c2185b;--pop:#ffe14d;--dark:#4a0a2e;--light:#fff0f6}
.alert[data-theme=blue]{--main:#1d4fc4;--pop:#8fe6ff;--dark:#0b1a45;--light:#eef4ff}
.alert[data-theme=purple]{--main:#6a2bc2;--pop:#5ff0e0;--dark:#1c0a3a;--light:#f5efff}
.alert[data-theme=red]{--main:#c0161f;--pop:#ffe100;--dark:#3d060a;--light:#fff3f0}
.alert[data-theme=peacock]{--main:#046a78;--pop:#6ff2c4;--dark:#03263a;--light:#ebfbf8}
.alert[data-theme=chai]{--main:#7a3e1c;--pop:#ffcb85;--dark:#2d1408;--light:#fff4e4}
.alert[data-theme=lime]{--main:#3d6410;--pop:#d8ff3e;--dark:#131d04;--light:#f8ffe6}
.alert[data-theme=gold]{--main:#6e4c00;--pop:#ffd43b;--dark:#171102;--light:#fff8de}
.alert[data-theme=black]{--main:#3a3d42;--pop:#fff;--dark:#0b0c0d;--light:#f3f4f5}
.alert[data-theme=tricolour]{--main:#08602f;--pop:#ff9f3d;--dark:#0b1f5e;--light:#fff}


/* While it is on the stream: every template keeps moving a little, whichever way it came in. */
@keyframes breathe{50%{transform:scale(1.014)}}@keyframes throb{50%{transform:scale(1.05)}}@keyframes tilt{from{transform:rotate(-.7deg)}to{transform:rotate(.7deg)}}@keyframes hum{0%,8%,16%,60%,68%,to{opacity:1}4%,64%{opacity:.62}12%{opacity:.8}}
@keyframes wobble{0%{transform:rotate(-1deg)}33%{transform:rotate(.8deg)}66%{transform:rotate(-.3deg) scale(1.01)}}@keyframes turny{from{transform:perspective(1400px) rotateY(-11deg)}to{transform:perspective(1400px) rotateY(11deg)}}@keyframes turnx{from{transform:perspective(1400px) rotateX(5deg)}to{transform:perspective(1400px) rotateX(-5deg)}}
@keyframes bob{50%{transform:translateY(-8px)}}@keyframes nod{0%,70%,to{transform:rotate(0)}76%,88%{transform:rotate(-12deg)}82%,94%{transform:rotate(12deg)}}@keyframes flick{0%,92%,to{transform:rotateX(0)}96%{transform:rotateX(-88deg)}}@keyframes hang2{from{transform:rotate(-1.3deg)}to{transform:rotate(1.3deg)}}
@keyframes jolt{0%,88%,to{transform:none}90%{transform:translate(-9px,2px) skewX(-6deg)}93%{transform:translate(8px,-2px)}96%{transform:translate(-4px) skewX(3deg)}}@keyframes scan{from{background-position:0 0,0 0,0 0}to{background-position:0 90px,0 0,0 0}}@keyframes lift{from{transform:translate(0,0) rotate(0)}to{transform:translate(8px,-8px) rotate(-6deg)}}
@keyframes nudge{50%{transform:translateY(-14px)}}@keyframes hearts{0%{opacity:0}30%{opacity:1}to{opacity:0;translate:0 -90px}}@keyframes sheen{0%,60%{transform:translateX(-130%) skewX(-18deg)}to{transform:translateX(420%) skewX(-18deg)}}@keyframes snap{0%,86%,to{transform:rotate(-5deg)}90%{transform:rotate(-14deg)}94%{transform:rotate(0)}}
.idle{animation:breathe 3s ease-in-out infinite}
[data-d=ticker]>.idle,[data-d=board]>.idle,[data-d=mini]>.idle,[data-d=neon]>.idle,[data-d=score]>.idle,[data-d=window]>.idle,[data-d=highway]>.idle,[data-d=glass]>.idle,[data-d=line]>.idle,[data-d=terminal]>.idle,[data-d=clapper]>.idle,[data-d=cassette]>.idle,[data-d=arcade]>.idle{animation:none}
[data-d=coin]>.idle{animation:turny 2.2s ease-in-out infinite alternate}[data-d=card]>.idle{animation:turny 2.6s ease-in-out infinite alternate}[data-d=vinyl]>.idle,[data-d=boarding]>.idle{animation:turnx 2.8s ease-in-out infinite alternate}
[data-d=comic]>.idle{animation:wobble .6s steps(1) infinite}[data-d=words]>.idle,[data-d=samosa]>.idle{animation:wobble 1.6s ease-in-out infinite}
[data-d=truck]>.idle,[data-d=auto]>.idle{animation:idle .16s infinite}[data-d=truck]>.idle{animation-duration:.24s}
[data-d=postcard]>.idle,[data-d=news]>.idle,[data-d=shagun]>.idle,[data-d=matchbox]>.idle{animation:tilt 2.4s ease-in-out infinite alternate}
[data-d=kite]>.idle{animation:none}.s-kite .sky{animation:sway 2.2s ease-in-out infinite alternate}[data-d=jersey]>.idle,[data-d=receipt]>.idle{transform-origin:50% 0;animation:hang2 2.4s ease-in-out infinite alternate}
[data-d=chalk]>.idle,[data-d=led]>.idle{transform-origin:50% 0;animation:hang2 2.4s ease-in-out infinite alternate}
[data-d=ghost]>.idle,[data-d=balloon]>.idle,[data-d=planet]>.idle,[data-d=scroll]>.idle,[data-d=holi]>.idle{animation:floaty 1.7s ease-in-out infinite alternate}
[data-d=cyber]>.idle{animation:jolt 3.2s 1.4s infinite}
.s-classic{overflow:hidden}.s-classic::after,.s-glass .b::after,.s-ticker::after,.s-mini .pill::after{content:"";position:absolute;top:0;bottom:0;left:0;width:22%;background:linear-gradient(90deg,#fff0,#ffffff40,#fff0);transform:translateX(-130%) skewX(-18deg);animation:sheen 3.6s 1.2s ease-in-out infinite both;pointer-events:none}.s-mini .pill{position:relative;overflow:hidden}.s-glass .a{overflow:hidden}.s-glass .b::after{top:-60px;bottom:-60px;left:-80%}
.s-ticker .amount,.s-mini .amount,.s-words .amount{animation:throb 1.4s 1.4s ease-in-out infinite}.s-chat .face{animation:nod 3s 1.6s infinite}.s-neon .amount{animation:hum 3.4s 1.6s infinite}.s-neon .name{animation:hum 4.6s 2s infinite}
.tiles b{animation:flick 4.8s calc(1.6s + var(--i)*.16s) infinite}
.s-arcade .amount svg{animation:hop .5s infinite steps(3)}.s-arcade .amount svg:last-child{animation-delay:.25s}.bumper i{animation:blink 1s 1.2s infinite steps(1)}.to>svg{transform-origin:center}
.s-soundbox svg path{animation:ring .8s .5s infinite both}.s-soundbox svg path+path{animation-delay:.64s}.s-soundbox svg path+path+path{animation-delay:.78s}.s-shagun svg{animation:turn 24s linear infinite}.s-matchbox .d,.s-boarding .c>i{animation:breathe 1.6s ease-in-out infinite}
.s-poster .b span{display:inline-block;animation:throb 1s calc(var(--i)*.14s) ease-in-out infinite}.s-warli .r .m{animation:bob .62s ease-in-out infinite}.s-warli .r .m:nth-child(2n){animation-delay:-.31s}.s-warli .n{animation:turn 14s linear infinite}
.s-samosa .art .eye{animation-duration:3s}.s-led .amount{animation:hum 4s 2s infinite}.s-eid .lamps{transform-box:fill-box;transform-origin:50% 0;animation:sway2 1.8s ease-in-out infinite alternate}@keyframes sway2{from{transform:rotate(-6deg)}to{transform:rotate(6deg)}}.s-eid .tw{animation:twinkle 1.4s infinite}.s-eid .tw~.tw{animation-delay:.5s}
.s-xmas .bulbs~path{transform-box:fill-box;transform-origin:center;animation:throb 1.2s infinite}.glow{animation:twinkle 1.1s infinite}.s-battle .b::after{animation:nudge .6s steps(2) infinite}.s-battle .amount{animation:bob 1.1s 1.2s ease-in-out infinite}.s-cyber .a{animation:scan .9s linear infinite}
.s-card .c svg{animation:turn 9s linear infinite}.lamp circle{animation:twinkle 1.7s infinite}.lamp circle:nth-child(3n){animation-delay:.6s}.s-score .amount{animation:hum 4.4s 2s infinite}.s-tv .b{animation:scan 1.4s linear infinite}.s-window .c svg{animation:bob 1.2s ease-in-out infinite}.s-clapper .a:first-child{animation:snap 3.4s 1.6s infinite}
.s-boarding .d svg{animation:lift .9s ease-in-out infinite alternate}.s-chalk .a svg{animation:tilt2 1.4s ease-in-out infinite alternate}@keyframes tilt2{from{transform:rotate(-5deg)}to{transform:rotate(5deg)}}.s-cat .b>svg{animation:bob 1.3s ease-in-out infinite}.s-planet .st{animation:twinkle 1.3s infinite}.s-planet .st:nth-child(2n){animation-delay:.6s}
.s-line::before,.s-line::after{animation:gleam 2.2s ease-in-out infinite}@keyframes gleam{50%{opacity:.35;transform:scaleX(.8)}}.s-highway .a svg{animation:nudge 1.1s ease-in-out infinite}[data-d=heart]>.idle{animation:beat 1.1s .6s infinite}.s-heart .small{animation:hearts 2s infinite}.s-heart .small~.small{animation-delay:.5s}.s-heart .small~.small~.small{animation-delay:1s}


/* Built-in animations: each template arrives in its own way. */
@keyframes drop{from{opacity:0;transform:translateY(-50%)}60%{opacity:1;transform:translateY(5px)}}
@keyframes pop{from{opacity:0;transform:scale(.3)}60%{opacity:1;transform:scale(1.02)}}
@keyframes wipe{from{clip-path:inset(0 50%)}to{clip-path:inset(0)}}
@keyframes up{from{transform:translateY(130px)}}
@keyframes toss{from{opacity:0;transform:perspective(1400px) scale(.15) rotateY(1440deg)}40%{opacity:1}75%{transform:perspective(1400px) scale(1) rotateY(180deg)}}
@keyframes unroll{from{opacity:0;transform:scaleX(0)}}
@keyframes typing{50%{transform:translateY(-12px)}}@keyframes gone{to{visibility:hidden}}
@keyframes slam{from{opacity:0;transform:scale(1.8)}60%{opacity:1;transform:scale(.94)}80%{transform:scale(1.01)}}
@keyframes boom{from{transform:scale(0) rotate(-50deg)}65%{transform:scale(1.03) rotate(4deg)}}
@keyframes flicker{0%,18%,22%,40%,46%{opacity:.08}20%,42%,60%,100%{opacity:1}}
@keyframes feed{from{transform:translateY(-100%)}}
@keyframes flap{from{transform:rotateX(-92deg)}25%{transform:rotateX(0)}26%{transform:rotateX(-92deg)}50%{transform:rotateX(0)}51%{transform:rotateX(-92deg)}}
@keyframes bloom{from{opacity:0;transform:scale(0) rotate(-120deg)}}@keyframes turn{to{transform:rotate(360deg)}}
.own .s-classic{animation:drop .7s cubic-bezier(.2,.8,.3,1) both}
.own .s-ticker{animation:wipe .6s cubic-bezier(.2,.8,.2,1) both}.own .s-ticker .name{animation:up .45s .35s ease-out both}.own .s-ticker .amount{animation:up .45s .5s ease-out both}.own .s-ticker .message{animation:up .45s .7s ease-out both}
.own .disc{animation:toss 1.3s cubic-bezier(.3,.2,.4,1) both}.own .s-coin .name{animation:unroll .4s 1.2s ease-out both}.own .s-coin .message{animation:pop .4s 1.5s both}
.own .dots{display:flex;animation:gone 0s 1.1s both}.own .dots i{animation:typing .55s infinite}.own .dots i:nth-child(2){animation-delay:.14s}.own .dots i:nth-child(3){animation-delay:.28s}
.own .face{animation:pop .3s both}.own .s-chat .say:not(.dots){transform-origin:0 0;animation:pop .35s 1.1s both}.own .s-chat .message.say{animation-delay:1.8s}
.own .boom{animation:boom .5s ease-out both}.own .s-comic .cap{animation:slam .35s .45s both}.own .s-comic .message{animation:pop .35s .85s both}
.own .s-neon .name{animation:flicker 1s both}.own .s-neon .amount{animation:flicker 1.1s .35s both}.own .s-neon svg{animation:flicker .8s .7s both}.own .s-neon .message{animation:flicker .8s 1s both}
.own .paper{animation:feed 1.7s steps(16) both}
.own .tiles b{animation:flap .9s calc(var(--i)*45ms) linear both}.own .s-board .message{animation:flicker .5s 1.2s both}
.own .flower g{animation:bloom .8s calc(var(--i)*.16s) cubic-bezier(.2,.8,.3,1.2) both}.own .in-disc{animation:pop .4s .7s both}.own .s-rangoli .message{animation:pop .4s 1.1s both}.flower .spin{animation:turn 40s linear infinite}
.own .s-words .name{animation:slam .4s both}.own .s-words .amount{animation:slam .45s .45s both}.own .s-words .message span{animation:pop .3s calc(1s + var(--i)*.09s) both}

@keyframes drive{from{transform:translateX(-112%)}62%{transform:translateX(2.5%) rotate(.5deg)}80%{transform:translateX(-1%) rotate(-.3deg)}}
@keyframes blink{50%{background:var(--pop)}}
@keyframes ride{from{transform:translateX(118%)}70%{transform:translateX(-2%)}}@keyframes idle{50%{transform:translateY(-3px)}}@keyframes lamps{from,45%{opacity:.1}55%{opacity:1}70%{opacity:.3}}
@keyframes post{from{opacity:0;transform:translate(60%,-70%) rotate(38deg)}70%{opacity:1;transform:translate(0) rotate(-3deg)}}@keyframes cancel{from{opacity:0;transform:scale(2.4) rotate(-40deg)}70%{opacity:1;transform:scale(.95)}}
@keyframes rise{from{transform:translate(-30%,125%) rotate(-24deg)}55%{transform:translate(4%,-3%) rotate(9deg)}80%{transform:translate(-1%,1%) rotate(-4deg)}}@keyframes sway{from{transform:rotate(-2.5deg)}to{transform:rotate(2.5deg)}}
@keyframes boot{from{clip-path:inset(49% 0)}to{clip-path:inset(-14px)}}@keyframes hop{50%{transform:translateY(-22px)}}
@keyframes insert{from{opacity:0;transform:translateY(-70%)}55%{opacity:1;transform:translateY(12px)}72%{transform:translateY(12px)}}
@keyframes press{from{opacity:0;transform:scale(0) rotate(-1080deg)}30%{opacity:1}}
@keyframes open{from{clip-path:inset(0 44% round 44px)}to{clip-path:inset(0 0 round 44px)}}
.own .s-truck{animation:drive 1.1s ease-out both}
.own .s-auto{animation:ride 1s ease-out both}.own .s-auto .amount path:not(.no){animation:lamps .6s .8s both}
.own .post{animation:post .8s cubic-bezier(.2,.7,.3,1) both}.own .to>svg{animation:cancel .35s 1s both}
.own .sky{animation:rise 1.4s ease-out both,sway 2.4s 1.4s ease-in-out infinite alternate}.own .s-kite .name{animation:unroll .4s 1.1s ease-out both}.own .s-kite .message{animation:pop .4s 1.4s both}
.own .game{animation:boot .5s steps(6) both}
.own .tape{animation:insert .8s ease-out both}.window svg{animation:turn 5s linear infinite}
.own .page{animation:press .9s cubic-bezier(.2,.7,.3,1) both}
.own .pill{animation:open .5s .1s cubic-bezier(.2,.8,.2,1) both}.own .s-mini .message{animation:pop .35s .6s both}

/* How 19 and on arrive */
@keyframes ring{50%{opacity:.15}}@keyframes shake{20%,60%{transform:translateX(-7px)}40%,80%{transform:translateX(7px)}}
@keyframes burn{50%{transform:scale(.94,1.05) skewX(2deg)}}@keyframes steam{from{opacity:0;transform:translateY(20px)}50%{opacity:.95}to{opacity:0;transform:translateY(-16px)}}
@keyframes roll{from{clip-path:inset(0 0 100% 0)}to{clip-path:inset(0 0 -40px 0)}}@keyframes across{from{clip-path:inset(0 100% 0 0)}to{clip-path:inset(0)}}
@keyframes hang{from{transform:translateY(-120%)}60%{transform:translateY(0) rotate(1.6deg)}80%{transform:rotate(-1deg)}}
@keyframes sink{from{transform:translateY(115%)}65%{transform:translateY(-3%)}}@keyframes floaty{from{transform:translateY(-6px)}to{transform:translateY(6px)}}
@keyframes twinkle{50%{opacity:.35}}@keyframes glitch{0%{opacity:0;clip-path:inset(40% 0 40% 0);transform:translateX(-60px)}20%{opacity:1;clip-path:inset(10% 0 60% 0);transform:translateX(40px)}40%{clip-path:inset(55% 0 5% 0);transform:translateX(-24px)}60%{clip-path:inset(0);transform:translateX(12px)}}
@keyframes hit{from{opacity:0;transform:translateY(60px) scale(.3)}50%{opacity:1;transform:translateY(-50px) scale(1.12)}}@keyframes hp{from{background-size:0 100%}}
@keyframes reveal{from{opacity:0;transform:perspective(1500px) rotateY(180deg) scale(.6)}60%{opacity:1}}@keyframes clap{from,30%{transform:rotate(-26deg)}60%{transform:rotate(0)}75%{transform:rotate(-7deg)}to{transform:rotate(-5deg)}}
@keyframes slide{from{transform:translateX(-46%)}}@keyframes cursor{50%{opacity:0}}@keyframes peek{from{transform:translateY(100%)}70%{transform:translateY(-5%)}}@keyframes wink{94%{transform:scaleY(1)}97%{transform:scaleY(.08)}}
@keyframes petal{to{transform:translate(-90px,560px) rotate(420deg)}}@keyframes beat{0%,60%{transform:scale(1)}15%{transform:scale(1.045)}30%{transform:scale(1)}42%{transform:scale(1.03)}}@keyframes tune{from{clip-path:inset(49% 4%);filter:brightness(4)}50%{clip-path:inset(49% 0);filter:brightness(3)}to{clip-path:inset(0)}}
.own .s-soundbox .a{animation:pop .45s ease-out both,shake .35s .6s 3}.own .s-soundbox .message{animation:pop .4s .9s both}
.own .s-shagun .a{animation:drop .7s ease-out both}.own .s-shagun .message{animation:feed .5s .7s ease-out both;z-index:-1}
.own .s-matchbox .a{animation:pop .5s ease-out both}.own .s-matchbox .a svg{animation:slide .5s .5s ease-out both;z-index:-1}.own .s-matchbox .message{animation:across .5s .8s ease-out both}
.own .s-poster .a{animation:roll .8s ease-out both}.own .s-poster .name{animation:poster .5s .6s ease-out both}@keyframes poster{from{opacity:0;transform:rotate(-6deg) scale(2.4)}to{opacity:1;transform:rotate(-6deg)}}.own .s-poster .amount{animation:slam .45s 1s both}
.own .s-warli .a{animation:across .9s ease-out both}
.own .s-chaiglass .a{animation:drop .6s ease-out both}.steam path{animation:steam 2.4s ease-in-out infinite}.steam path+path{animation-delay:.5s}.steam path+path+path{animation-delay:1s}.own .s-chaiglass .c{animation:unroll .4s .5s ease-out both}.own .s-chaiglass .message{animation:pop .4s .9s both}
.own .s-samosa .a{animation:toss2 .9s ease-out both}@keyframes toss2{from{transform:translateY(-120%) rotate(-300deg)}65%{transform:translateY(0)}78%{transform:translateY(-22px)}}.own .s-samosa .name{animation:unroll .4s .8s ease-out both}.own .s-samosa .message{animation:pop .4s 1.1s both}
.own .s-led{animation:hang .8s ease-out both}.own .s-led .name{animation:across .5s .7s steps(18) both}.own .s-led .amount{animation:across .6s 1.1s steps(18) both}
.flame{transform-box:fill-box;transform-origin:50% 100%;animation:burn .5s ease-in-out infinite}.own .s-diya .a{animation:sink .8s ease-out both}.own .s-diya .c{animation:unroll .4s .7s ease-out both}.own .s-diya .message{animation:pop .4s 1s both}
.own .s-holi .art path,.own .s-holi .art circle{transform-box:fill-box;transform-origin:center;animation:pop .35s both}.own .s-holi .art path~path{animation-delay:.15s}.own .s-holi .art path~path~path{animation-delay:.28s}.own .s-holi .art path~path~path~path~path{animation-delay:.5s}.own .s-holi .b{animation:slam .4s .75s both}.own .s-holi .message{animation:pop .4s 1.1s both}
.own .s-eid .a{animation:roll 1s ease-out both}.own .s-eid .message{animation:pop .4s 1s both}
.own .s-xmas .a{transform-origin:50% 100%;animation:grow .7s cubic-bezier(.2,.8,.3,1.2) both}@keyframes grow{from{transform:scale(.4,0)}}.bulbs circle{animation:twinkle 1s infinite}.bulbs circle:nth-child(2n){animation-delay:.5s}.own .s-xmas .c{animation:pop .4s .6s both}.own .s-xmas .message{animation:pop .4s .9s both}
.own .s-cake .d{animation:unroll .3s both}.own .s-cake .c{animation:drop .5s .25s ease-out both}.own .s-cake .b{animation:drop .5s .6s ease-out both}.own .s-cake>svg{animation:drop .5s .95s ease-out both}.own .s-cake .message{animation:pop .4s 1.3s both}
.own .s-pumpkin .a{animation:boom .6s ease-out both}.own .s-pumpkin .c{animation:unroll .4s .6s ease-out both}.own .s-pumpkin .message{animation:pop .4s .9s both}
.own .s-ghost .a{animation:peek 1s ease-out both}.eye{transform-box:fill-box;transform-origin:center;animation:wink 4s infinite}.own .s-ghost .message{animation:pop .4s 1s both}
.own .s-scroll{animation:roll 1s .15s ease-out both}.own .s-scroll svg{animation:slam .35s 1.1s both}
.own .s-battle .a{animation:slide2 .4s ease-out both}@keyframes slide2{from{transform:translateX(-110%)}}.own .s-battle .a i{animation:across .8s .4s ease-out both}.own .s-battle .amount{animation:hit .6s .5s ease-out both}.own .s-battle .b{animation:sink .45s .2s ease-out both}
.own .s-cyber .a{animation:tune .35s ease-out both}.own .s-cyber .name{animation:glitch .5s .3s steps(6) both}.own .s-cyber .b{animation:slide2 .4s .5s ease-out both}.own .s-cyber .message{animation:glitch .45s .8s steps(5) both}
.own .s-card .a{animation:reveal 1s ease-out both}
.own .s-jersey .a{animation:drop .6s ease-out both}.own .s-jersey .amount{animation:slam .45s .5s both}.own .s-jersey .message{animation:pop .4s .9s both}
.own .s-score{animation:sink .8s ease-out both}.own .lamp circle{animation:flicker .8s .8s both}.own .s-score .amount path:not(.no){animation:lamps .6s .9s both}
.own .s-tv{animation:drop .5s ease-out both}.own .s-tv .b{animation:tune .5s .5s ease-out both}
.own .s-window .a{animation:zoom .3s steps(5) both}@keyframes zoom{from{transform:scale(.1)}}
.own .s-vinyl .a{animation:drop .5s ease-out both}.own .s-vinyl .b{animation:slide .7s .45s ease-out both}.s-vinyl .b i{animation:turn 2.4s linear infinite}.own .s-vinyl .message{animation:across .5s .9s ease-out both}
.own .s-clapper .b{animation:pop .4s both}.own .s-clapper .a{animation:pop .4s both}.own .s-clapper .a:first-child{animation:clap .8s .2s ease-in both}
.own .s-boarding .a{animation:slide2 .7s cubic-bezier(.2,.8,.3,1) both}.own .s-boarding .c{animation:reveal .5s .7s ease-out both}.own .s-boarding .d svg{animation:slide3 .8s .5s ease-out both}@keyframes slide3{from{opacity:0;transform:translateX(-260px)}}
.own .s-chalk{transform-origin:50% 0;animation:hang .9s ease-out both}.own .s-chalk .name{animation:across .6s .7s both}.own .s-chalk .amount{animation:across .5s 1.1s both}.own .s-chalk .message{animation:across .5s 1.4s both}
.own .s-terminal .a{animation:zoom .25s both}.own .s-terminal .top{animation:across .3s .3s steps(20) both}.own .s-terminal .name{animation:across .4s .6s steps(14) both}.own .s-terminal .amount{animation:across .4s 1s steps(9) both}.own .s-terminal .message{animation:across .7s 1.4s steps(24) both}
.own .s-cat .b{animation:sink .5s ease-out both}.own .s-cat .a{animation:peek .5s .45s ease-out both;z-index:-1}
.own .s-sakura .a{animation:across .8s ease-out both}.own .s-sakura .c{animation:pop .5s .5s both}
.own .s-planet .a{animation:boom .7s ease-out both}.own .s-planet .name{animation:pop .4s .6s both}.own .s-planet .message{animation:pop .4s .9s both}
.own .s-balloon{animation:sink 1.1s ease-out both}
.own .s-glass .a{animation:soft .6s ease-out both}@keyframes soft{from{opacity:0;transform:translateY(26px) scale(.97)}}
.own .s-line::before,.own .s-line::after{animation:unroll .6s ease-out both}.own .s-line{animation:wipe .8s ease-out both}.own .s-line p{animation:soft .5s .5s both}.own .s-line .amount{animation-delay:.7s}.own .s-line .message{animation-delay:.9s}
.own .s-highway{animation:sink .8s ease-out both}.own .s-highway .c{animation:swing2 .7s .7s ease-out both}@keyframes swing2{from{opacity:0;transform:perspective(900px) rotateX(-90deg)}}
.own .s-heart .a{animation:boom .5s ease-out both}.own .s-heart .message{animation:pop .4s .7s both}
/* These parts arrive and then keep moving */
.own .s-words .amount{animation:slam .45s .45s both,throb 1.4s 1.4s ease-in-out infinite}.own .s-ticker .amount{animation:up .45s .5s ease-out both,throb 1.4s 1.4s ease-in-out infinite}.own .s-chat .face{animation:pop .3s both,nod 3s 1.6s infinite}
.own .s-neon .name{animation:flicker 1s both,hum 4.6s 2s infinite}.own .s-neon .amount{animation:flicker 1.1s .35s both,hum 3.4s 1.8s infinite}.own .tiles b{animation:flap .9s calc(var(--i)*45ms) linear both,flick 4.8s calc(1.8s + var(--i)*.16s) infinite}
.own .s-battle .amount{animation:hit .6s .5s ease-out both,bob 1.1s 1.2s ease-in-out infinite}.own .lamp circle{animation:flicker .8s .8s both,twinkle 1.7s 1.7s infinite}.own .lamp circle:nth-child(3n){animation-delay:.8s,2.2s}.own .s-led .amount{animation:across .6s 1.1s steps(18) both,hum 4s 2.2s infinite}
.own .s-line::before,.own .s-line::after{animation:unroll .6s ease-out both,gleam 2.2s 1s ease-in-out infinite}.own .s-clapper .a:first-child{animation:clap .8s .2s ease-in both,snap 3.4s 1.6s infinite}.own .s-boarding .d svg{animation:slide3 .8s .5s ease-out both,lift .9s 1.3s ease-in-out infinite alternate}
.own .s-cyber .a{animation:tune .35s ease-out both,scan .9s linear infinite}.own .s-tv .b{animation:tune .5s .5s ease-out both,scan 1.4s 1s linear infinite}.own .s-heart .message{animation:pop .4s .7s both}

/* Animations for any template */
@keyframes flip{from{opacity:0;transform:perspective(1600px) rotateX(-90deg)}40%{opacity:1}65%{transform:perspective(1600px) rotateX(14deg)}}
@keyframes swing{from{opacity:0;transform:rotate(var(--sw))}15%{opacity:1}30%{transform:rotate(calc(var(--sw)*-.85))}50%{transform:rotate(calc(var(--sw)*.55))}70%{transform:rotate(calc(var(--sw)*-.3))}}
@keyframes spin{from{opacity:0;transform:scale(0) rotate(-540deg)}}
.move{--sw:1.6deg}.move[data-d=ticker]{--sw:.5deg}
.in[data-animation=drop]{animation:drop .7s cubic-bezier(.2,.8,.3,1) both}
.in[data-animation=pop],.in[data-animation=coins]{animation:pop .5s ease-out both}
.in[data-animation=flip]{animation:flip .8s ease-out both;transform-origin:top}
.in[data-animation=swing]{animation:swing 1.6s ease-in-out both;transform-origin:top}
.in[data-animation=spin]{animation:spin .8s cubic-bezier(.2,.8,.3,1) both}
/* The animated overlays do their own arriving and leaving; only the words are moved here. */
[data-d=gold]>.idle,[data-d=mayur]>.idle,[data-d=aatish]>.idle{animation:none}
@keyframes word{from{opacity:0;transform:translateY(18px);filter:blur(6px)}}.own .live~p:not(.amount){animation:word .6s cubic-bezier(.2,.7,.2,1) both}.own .s-gold .top{animation-delay:1.05s!important}.own .s-gold .name{animation-delay:1.15s!important}.own .s-gold .message{animation-delay:1.45s!important}
.own .s-mayur .top{animation-delay:.95s!important}.own .s-mayur .name{animation-delay:1.05s!important}.own .s-mayur .message{animation-delay:1.6s!important}.own .s-aatish .top{animation-delay:.9s!important}.own .s-aatish .name{animation-delay:1s!important}.own .s-aatish .message{animation-delay:1.6s!important}

/* Leaving: every template has its own way out. */
@keyframes out-fade{to{opacity:0;transform:scale(.9)}}@keyframes out-up{30%{transform:translateY(4%)}to{transform:translateY(-125%)}}@keyframes out-down{25%{transform:translateY(-4%)}to{transform:translateY(125%)}}@keyframes out-left{25%{transform:translateX(3%)}to{transform:translateX(-120%)}}@keyframes out-right{25%{transform:translateX(-3%)}to{transform:translateX(120%)}}
@keyframes out-small{30%{opacity:1;transform:scale(1.06)}to{opacity:0;transform:scale(.1)}}@keyframes out-spin{to{opacity:0;transform:scale(0) rotate(400deg)}}@keyframes out-toss{to{opacity:0;transform:perspective(1400px) translateY(-60%) scale(.2) rotateY(900deg)}}@keyframes out-fold{to{opacity:0;transform:perspective(1500px) rotateX(-92deg)}}@keyframes out-flip{to{opacity:0;transform:perspective(1500px) rotateY(180deg) scale(.5)}}
@keyframes out-wipe{from{clip-path:inset(-30px)}to{clip-path:inset(0 50%)}}@keyframes out-erase{from{clip-path:inset(-30px)}to{clip-path:inset(0 0 0 100%)}}@keyframes out-roll{from{clip-path:inset(-30px)}to{clip-path:inset(0 0 100% 0)}}@keyframes out-shut{from{clip-path:inset(-30px)}to{clip-path:inset(49.5% 0)}}@keyframes out-pill{from{clip-path:inset(0 0 round 44px)}to{opacity:0;clip-path:inset(0 46% round 44px)}}
@keyframes out-burst{20%{transform:scale(.92)}to{opacity:0;transform:scale(1.45)}}@keyframes out-zoom{to{opacity:0;transform:scale(3)}}@keyframes out-flicker{0%,20%,44%{opacity:1}12%,32%{opacity:.15}60%,to{opacity:0}}@keyframes out-blink{0%,40%,80%{opacity:1}20%,60%,to{opacity:0}}
@keyframes out-tear{20%{transform:translateY(3%)}to{opacity:0;transform:translate(24%,110%) rotate(24deg)}}@keyframes out-post{to{opacity:0;transform:translate(90%,-90%) rotate(30deg) scale(.6)}}@keyframes out-fly{20%{transform:translateY(5%) rotate(-5deg)}to{transform:translate(35%,-130%) rotate(22deg)}}@keyframes out-press{to{opacity:0;transform:scale(0) rotate(-720deg)}}
@keyframes out-tip{40%{transform:rotate(-16deg)}to{opacity:0;transform:translate(-60%,30%) rotate(-70deg)}}@keyframes out-bite{0%,24%{clip-path:polygon(0 0,100% 0,100% 100%,0 100%)}25%,49%{clip-path:polygon(0 0,72% 0,64% 18%,74% 34%,62% 52%,72% 72%,64% 100%,0 100%)}50%,74%{clip-path:polygon(0 0,42% 0,34% 18%,44% 34%,32% 52%,42% 72%,34% 100%,0 100%)}75%,99%{clip-path:polygon(0 0,16% 0,9% 18%,18% 34%,7% 52%,16% 72%,9% 100%,0 100%)}to{clip-path:polygon(0 0,0 0,0 0,0 0,0 0,0 0,0 0,0 100%)}}
@keyframes out-dark{30%{opacity:1;filter:brightness(.4)}to{opacity:0;filter:brightness(0)}}@keyframes out-sink{to{transform:scale(1,0)}}@keyframes out-vanish{to{opacity:0;transform:translateY(-34%) scale(.8,1.25)}}@keyframes out-tv{45%{transform:scale(1,.012);filter:brightness(3)}to{opacity:0;transform:scale(0,.012);filter:brightness(4)}}
@keyframes out-glitch{20%{transform:translateX(30px);clip-path:inset(20% 0 30% 0)}40%{transform:translateX(-50px);clip-path:inset(60% 0 8% 0)}60%{transform:translateX(40px);clip-path:inset(5% 0 80% 0)}to{opacity:0;transform:translateX(-120px);clip-path:inset(48% 0 48% 0)}}@keyframes out-shutwin{to{transform:translateY(45%) scale(.05)}}@keyframes out-takeoff{25%{transform:translateX(-4%)}to{transform:translate(110%,-60%) rotate(-14deg)}}
@keyframes out-blow{to{opacity:0;transform:translateX(26%) skewX(-10deg)}}@keyframes out-warp{35%{transform:scale(1.25,.7)}to{opacity:0;transform:translateX(70%) scale(.02,.02)}}@keyframes out-rise{15%{transform:translateY(3%)}to{transform:translateY(-130%) rotate(3deg)}}@keyframes out-soft{to{opacity:0;transform:translateY(24px)}}@keyframes out-pass{to{opacity:0;transform:translateY(40%) scale(1.9)}}@keyframes out-pop{45%{transform:scale(1.16)}to{opacity:0;transform:scale(0)}}@keyframes out-duck{20%{transform:translateY(-5%)}to{transform:translateY(130%)}}@keyframes out-swing{30%{transform:rotate(5deg)}to{opacity:0;transform:rotate(-40deg) translateY(60%)}}
.move.out{animation:out-fade .4s ease-in both}
.out[data-animation=drop]{animation:out-down .6s ease-in both}.out[data-animation=pop]{animation:out-small .4s ease-in both}.out[data-animation=coins]{animation:out-small .4s ease-in both}.out[data-animation=flip]{animation:out-fold .5s ease-in both}.out[data-animation=swing]{animation:out-swing .7s ease-in both}.out[data-animation=spin]{animation:out-spin .6s ease-in both}.out[data-animation=flip],.out[data-animation=swing]{transform-origin:top}
.out[data-animation=own][data-d=classic]{animation:out-up .5s ease-in both}.out[data-animation=own][data-d=ticker]{animation:out-wipe .5s ease-in both}.out[data-animation=own][data-d=coin]{animation:out-toss .7s ease-in both}.out[data-animation=own][data-d=chat]{animation:out-soft .4s ease-in both}.out[data-animation=own][data-d=comic]{animation:out-burst .4s ease-in both}.out[data-animation=own][data-d=neon]{animation:out-flicker .6s ease-in both}.out[data-animation=own][data-d=receipt]{animation:out-tear .7s ease-in both}.out[data-animation=own][data-d=board]{transform-origin:50% 0;animation:out-fold .5s ease-in both}.out[data-animation=own][data-d=rangoli]{animation:out-spin .7s ease-in both}.out[data-animation=own][data-d=words]{animation:out-zoom .4s ease-in both}.out[data-animation=own][data-d=truck]{animation:out-right .8s ease-in both}.out[data-animation=own][data-d=auto]{animation:out-left .8s ease-in both}.out[data-animation=own][data-d=postcard]{animation:out-post .7s ease-in both}.out[data-animation=own][data-d=kite]{animation:out-fly .8s ease-in both}.out[data-animation=own][data-d=arcade]{animation:out-shut .4s steps(6) both}.out[data-animation=own][data-d=cassette]{animation:out-up .6s ease-in both}.out[data-animation=own][data-d=news]{animation:out-press .7s ease-in both}.out[data-animation=own][data-d=mini]{animation:out-pill .4s ease-in both}.out[data-animation=own][data-d=soundbox]{animation:out-small .4s ease-in both}.out[data-animation=own][data-d=shagun]{animation:out-down .6s ease-in both}.out[data-animation=own][data-d=matchbox]{animation:out-left .6s ease-in both}.out[data-animation=own][data-d=poster]{animation:out-roll .6s ease-in both}.out[data-animation=own][data-d=warli]{animation:out-erase .6s ease-in both}.out[data-animation=own][data-d=chaiglass]{animation:out-tip .8s ease-in both}.out[data-animation=own][data-d=samosa]{animation:out-bite .9s steps(1) both}.out[data-animation=own][data-d=led]{animation:out-up .7s ease-in both}.out[data-animation=own][data-d=diya]{animation:out-dark .7s ease-in both}.out[data-animation=own][data-d=holi]{animation:out-burst .5s ease-in both}.out[data-animation=own][data-d=eid]{animation:out-roll .7s ease-in both}.out[data-animation=own][data-d=xmas]{transform-origin:50% 100%;animation:out-sink .5s ease-in both}.out[data-animation=own][data-d=cake]{animation:out-down .6s ease-in both}.out[data-animation=own][data-d=pumpkin]{animation:out-spin .6s ease-in both}.out[data-animation=own][data-d=ghost]{animation:out-vanish .7s ease-in both}.out[data-animation=own][data-d=scroll]{animation:out-roll .7s ease-in both}.out[data-animation=own][data-d=battle]{animation:out-blink .6s steps(1) both}.out[data-animation=own][data-d=cyber]{animation:out-glitch .5s ease-in both}.out[data-animation=own][data-d=card]{animation:out-flip .7s ease-in both}.out[data-animation=own][data-d=jersey]{animation:out-up .6s ease-in both}.out[data-animation=own][data-d=score]{animation:out-down .7s ease-in both}.out[data-animation=own][data-d=tv]{animation:out-tv .5s ease-in both}.out[data-animation=own][data-d=window]{animation:out-shutwin .3s steps(6) both}.out[data-animation=own][data-d=vinyl]{animation:out-right .6s ease-in both}.out[data-animation=own][data-d=clapper]{transform-origin:0 100%;animation:out-fold .5s ease-in both}.out[data-animation=own][data-d=boarding]{animation:out-takeoff .8s ease-in both}.out[data-animation=own][data-d=chalk]{animation:out-erase .6s ease-in both}.out[data-animation=own][data-d=terminal]{animation:out-shut .3s steps(8) both}.out[data-animation=own][data-d=cat]{animation:out-duck .6s ease-in both}.out[data-animation=own][data-d=sakura]{animation:out-blow .7s ease-in both}.out[data-animation=own][data-d=planet]{animation:out-warp .7s ease-in both}.out[data-animation=own][data-d=balloon]{animation:out-rise 1s ease-in both}.out[data-animation=own][data-d=glass]{animation:out-soft .45s ease-in both}.out[data-animation=own][data-d=line]{animation:out-wipe .5s ease-in both}.out[data-animation=own][data-d=highway]{animation:out-pass .5s ease-in both}.out[data-animation=own][data-d=heart]{animation:out-pop .5s ease-in both}
@keyframes out-live{0%,99%{opacity:1}to{opacity:0}}@keyframes gone{to{opacity:0;transform:translateY(10px);filter:blur(5px)}}.out[data-animation=own] .live~p:not(.amount){animation:gone .3s ease-in both}
.out[data-animation=own][data-d=gold]{animation:out-live 1.25s linear both}.out[data-animation=own][data-d=mayur]{animation:out-live 1.35s linear both}.out[data-animation=own][data-d=aatish]{animation:out-live 1.4s linear both}
.out .s-diya .flame{animation:out-sink .2s both}
.coin{position:absolute;top:-70px;width:60px;height:60px;box-sizing:border-box;border:5px solid #c98a00;border-radius:50%;background:#ffcf33;color:#8a5a00;font:800 36px/50px system-ui,sans-serif;text-align:center;animation:fall var(--t) var(--d) ease-in both}
@keyframes fall{75%{opacity:1}to{opacity:0;transform:translateY(var(--fall)) rotateY(900deg) rotate(40deg)}}
/* OBS 30 and older: their browser cannot mix colours. */
@supports not (color:color-mix(in srgb,red,red)){.s-neon{background:radial-gradient(closest-side,var(--dark) 40%,#0000)}.s-postcard .note{border-right:3px solid #a9a496}.s-postcard .to>i{background:var(--dark);opacity:.35}.s-news .page{box-shadow:0 0 0 2px #0003}.cols i{background:repeating-linear-gradient(var(--dark) 0 5px,#0000 5px 14px);opacity:.3}}
/* 2000 by 1080. The alert is at the top left, in a box of its template's size (BOX). obs-voice.lua crops the scene to that box, so the controls show only in Interact. */
#menu{position:absolute;left:1000px;top:0;width:1000px;height:1080px;box-sizing:border-box;padding:28px 40px;background:#f3f5f4;color:#1b2b24;font:46px/1.3 system-ui,sans-serif}
#menu h1{flex:1;font-size:52px;line-height:1.1;margin:0}#menu .note{font-size:38px;color:#4b5a53;margin-top:18px}
.row{display:flex;align-items:center;gap:16px;margin:0 0 22px}.row>span{width:350px;flex:none}[hidden]{display:none!important}
button{font:600 48px/1.2 system-ui,sans-serif;padding:24px 34px;border:3px solid #0b6b46;border-radius:18px;background:#fff;color:#0b6b46;cursor:pointer;white-space:nowrap}
button:hover{background:#dcebe3}button.on{background:#0b6b46;color:#fff}button:focus-visible{outline:5px solid #e0a100;outline-offset:3px}
#pair p{margin-bottom:14px}#qr{width:530px;margin:0 auto 18px}#qr svg{display:block;width:100%}
.step{margin-bottom:16px}.step>span{width:220px}.tabs button{flex:1;padding-left:0;padding-right:0}.step b{flex:1;text-align:center;font-weight:700}.step small{display:block;font-size:32px;font-weight:400;color:#4b5a53}.step button{width:140px;padding:20px 0}
#preview{position:relative;width:920px;height:388px;align-items:center;background:#56646b;border-radius:18px;cursor:pointer}
#all{position:absolute;left:40px;right:40px;top:236px;padding-top:10px;bottom:80px;background:#f3f5f4;z-index:1}#q{flex:1;min-width:0;box-sizing:border-box;height:112px;padding:0 28px;border:3px solid #0b6b46;border-radius:18px;background:#fff;color:#1b2b24;font:500 44px system-ui,sans-serif}
#hits{height:600px;overflow-y:auto;display:grid;grid-template-columns:1fr 1fr;grid-auto-rows:94px;gap:14px;align-content:start;padding:3px}#hits button{padding:0 22px;white-space:nowrap;font-size:39px;text-align:left;overflow:hidden;text-overflow:ellipsis}#hits p{grid-column:1/-1;font-size:40px;color:#4b5a53}
.step button.name{flex:1;min-width:0;padding:10px 4px 12px;font-size:40px;letter-spacing:-.5px;border-color:#a9c4b6;color:#1b2b24}.step button.name small{color:#0b6b46;text-decoration:underline}
#update{position:absolute;left:0;right:0;bottom:0;height:80px;box-sizing:border-box;padding:0 40px;display:flex;align-items:center;justify-content:space-between;border-top:3px solid #d5dcd8;font-size:36px;color:#4b5a53}#update button{padding:8px 24px;font-size:36px}
#update.new{border:0;background:#ffe08a;color:#1b2b24}
</style>
<template><div class="fit"><div class="move"><div class="idle"><div class="alert"></div></div></div></div></template>
<div id="card" class="stage" aria-live="polite"></div>
<div id="menu">
    <div class="row"><h1 id="head"></h1><button id="test" hidden>Test alert</button></div>
    <div class="row tabs"><button data-tab="look" class="on">Template</button><button data-tab="voice">Voice</button><button data-tab="phone">Phone</button></div>
    <div id="look">
      <div class="row step" data-l="design"><span>Template</span></div>
      <div class="row step" data-l="theme"><span>Colour</span></div>
      <div class="row step" data-l="animation"><span>Animation</span></div>
      <div id="all" hidden><div class="row"><input id="q" type="search" placeholder="Try diwali, game, chai" aria-label="Search templates" autocomplete="off" spellcheck="false"><button id="back">Close</button></div><div id="hits"></div></div>
      <div id="preview" class="stage" role="button" tabindex="0" aria-label="Play the preview again"></div>
    </div>
    <div id="voice" hidden>
      <div id="set">
        <div class="row" data-k="voice"><span>Voice</span><button data-v="0">1</button><button data-v="1">2</button><button data-v="2">3</button><button data-v="3">4</button></div>
        <div class="row" data-k="hindi"><span>Name, amount</span><button data-v="true">Hindi</button><button data-v="false">English</button></div>
        <div class="row" data-k="readMessages"><span>Read messages</span><button data-v="true">On</button><button data-v="false">Off</button></div>
        <div class="row" data-k="obsVoice"><span>Sound from</span><button data-v="true">OBS</button><button data-v="false">PC website</button></div>
      </div>
      <p class="note" id="vstate"></p>
    </div>
    <div id="phone" hidden>
      <div id="pair"><div id="qr"></div><p></p></div>
      <div id="paired" hidden><p>OBS is connected to UPI Pay on your phone.</p><div class="row" style="margin-top:26px"><button id="forget">Disconnect phone</button></div></div>
    </div>
    <div id="update"><span></span><button></button></div>
</div>
<script>
// Runs inside OBS. The controls are used from the Interact window.
const $ = s => document.querySelector(s), wait = ms => new Promise(r => setTimeout(r, ms));
let queue = Promise.resolve();
async function get(path, body) {
  const r = await fetch(path.startsWith("/") ? path : "/api/pc/" + path, {method: body ? "POST" : "GET", headers: {"X-UPI": "1"}, body: body && JSON.stringify(body)});
  if (!r.ok) throw Error(r.status);
  return r;
}

// The look is kept on this computer. A change is used from the next alert on; the preview is never on the stream.
// [looks] The website's preview is made from this part and the style rules above (site-src/make.py).
const P = {top: '<p class="top"></p>', name: '<p class="name"></p>', amount: '<p class="amount"></p>', message: '<p class="message"></p>'};
const petals = (n, r, len, w, fill, half) => Array.from({length: n}, (_, i) => `<path fill="var(--${fill})" transform="rotate(${(i + (half ? .5 : 0)) * 360 / n})" d="M0 ${-r}Q${w} ${-r - len / 2} 0 ${-r - len}Q${-w} ${-r - len / 2} 0 ${-r}"/>`).join("");
const dots = (n, r, size, fill) => Array.from({length: n}, (_, i) => `<circle fill="var(--${fill})" r="${size}" cy="${-r}" transform="rotate(${(i + .5) * 360 / n})"/>`).join("");
document.documentElement.style.setProperty("--burst", `polygon(${Array.from({length: 36}, (_, i) => { const r = i % 2 ? 36 : [50, 45, 49][i / 2 % 3], a = i * Math.PI / 18; return `${50 + r * Math.cos(a)}% ${50 + r * Math.sin(a)}%`; }).join()})`);
const lotus = `<svg viewBox="-75 -100 150 110">${[-64, 64, -34, 34, 0].map((a, i) => `<path fill="var(--${i < 2 ? "dark" : i < 4 ? "light" : "pop"})" stroke="var(--dark)" stroke-width="3" transform="rotate(${a})" d="M0 0Q34 -46 0 -92Q-34 -46 0 0Z"/>`).join("")}</svg>`;
const reel = `<svg viewBox="-66 -66 132 132"><circle r="64" fill="var(--light)"/><circle r="38" fill="var(--dark)"/>${Array.from({length: 6}, (_, i) => `<path fill="var(--light)" transform="rotate(${i * 60})" d="M-6 -40h12v18h-12z"/>`).join("")}</svg>`;
const coin8 = `<svg viewBox="0 0 12 12" shape-rendering="crispEdges"><path fill="var(--light)" d="M4 0h4v1h2v1h1v2h1v4h-1v2h-1v1h-2v1h-4v-1h-2v-1h-1v-2h-1v-4h1v-2h1v-1h2z"/><path fill="var(--pop)" d="M4 1h4v1h2v2h1v4h-1v2h-2v1h-4v-1h-2v-2h-1v-4h1v-2h2z"/><path fill="var(--main)" d="M4 3h4v1h-2v1h2v1h-2v1h1v1h1v1h-2v-1h-1v-1h-1v-1h1v-1h-1z"/></svg>`;
// The bars of a fare meter: which of the seven are lit for each digit
const BARS = ["M14 6H46", "M54 14V44", "M54 60V90", "M14 98H46", "M6 60V90", "M6 14V44", "M14 52H46"], LIT = [63, 6, 91, 79, 102, 109, 125, 7, 127, 111];
const meter = c => /\d/.test(c) ? `<svg viewBox="0 0 60 104">${BARS.map((d, i) => `<path class="${LIT[c] >> i & 1 ? "" : "no"}" d="${d}"/>`).join("")}</svg>` : c === "." ? '<svg viewBox="0 0 12 104"><path d="M6 98v.1"/></svg>' : `<span>${c}</span>`;
const STYLE = {
  classic: P.top + P.name + P.amount + P.message,
  ticker: `<div class="lead"><div class="who">${P.top + P.name}</div>${P.amount}</div><div class="run">${P.message}</div>`,
  coin: `${P.top}<div class="disc"><svg viewBox="0 0 460 460"><path id="arc" fill="none" d="M66 230a164 164 0 0 1 328 0"/><text text-anchor="middle"><textPath href="#arc" startOffset="50%"></textPath></text></svg>${P.amount}</div>${P.name}<p class="message line"></p>`,
  chat: `<div class="face"></div><div class="say dots"><i></i><i></i><i></i></div><div class="say">${P.name + P.top + P.amount}</div><p class="message say"></p>`,
  comic: `<div class="cap">${P.top + P.name}</div><div class="boom"><i></i><i></i><i></i>${P.amount}</div>${P.message}`,
  neon: `${P.top + P.name + P.amount}<svg viewBox="0 0 520 34"><path d="M6 20q42-28 84 0t84 0t84 0t84 0t84 0t84 0"/></svg>${P.message}`,
  receipt: `<div class="slot"></div><div class="feed"><div class="paper">${P.top + P.name}<div class="total"><span>Total</span>${P.amount}</div>${P.message}</div></div>`,
  board: `${P.top}<p class="name tiles"></p><p class="amount tiles"></p>${P.message}`,
  rangoli: `<div class="flower"><svg viewBox="-310 -310 620 620"><g style="--i:3"><g class="spin">${dots(16, 292, 9, "light")}</g></g><g style="--i:2">${petals(16, 180, 122, 66, "main")}</g><g style="--i:1">${petals(16, 180, 84, 44, "pop", true)}</g><g style="--i:0"><circle r="196" fill="var(--dark)" stroke="var(--light)" stroke-width="8"/>${dots(32, 180, 4, "pop")}</g></svg><div class="in-disc">${P.top + P.name + P.amount}</div></div><p class="message line"></p>`,
  words: P.top + P.name + P.amount + P.message,
  truck: `<div class="tail">${lotus + lotus + P.top + P.name}<div class="horn"><span>HORN</span>${P.amount}<span>PLEASE</span></div>${P.message}</div><div class="bumper"><i></i><i></i></div>`,
  auto: `<div class="canopy">${P.top + P.name}</div><div class="screen">${P.amount}</div><div class="nose">${P.message}</div><div class="wheel"></div>`,
  postcard: `<div class="post"><div class="note">${P.top + P.name + P.message}</div><div class="to"><div class="stamp">${P.amount}</div><svg viewBox="-95 -95 190 190"><circle r="92"/><circle r="58"/><path id="ring" stroke="none" d="M0 68A68 68 0 1 1 .1 68"/><text text-anchor="middle"><textPath href="#ring" startOffset="50%"></textPath></text><path d="M-40 -14q13 -12 26 0t26 0t26 0M-40 4q13 -12 26 0t26 0t26 0M-40 22q13 -12 26 0t26 0t26 0"/></svg><i></i><i></i><i></i></div></div>`,
  kite: `<div class="sky"><svg viewBox="0 0 600 580"><path fill="var(--main)" d="M300 6L588 262H300z"/><path fill="var(--pop)" d="M300 6L12 262H300z"/><path fill="var(--main)" d="M12 262L300 518V262z"/><path fill="var(--pop)" d="M588 262L300 518V262z"/><path fill="var(--main)" stroke="var(--light)" stroke-width="6" stroke-linejoin="round" d="M300 480L250 574H350z"/><path fill="none" stroke="var(--light)" stroke-width="7" stroke-linejoin="round" d="M300 6L588 262L300 518L12 262zM12 262Q300 34 588 262M300 6V518"/><path fill="var(--dark)" stroke="var(--light)" stroke-width="7" stroke-linejoin="round" d="M300 74L512 262L300 450L88 262z"/></svg><div class="mid">${P.top + P.amount}</div></div>${P.name}<p class="message line"></p>`,
  arcade: `<div class="game">${P.top + P.name + P.amount + P.message}</div>`,
  cassette: `<div class="tape"><div class="label">${P.top + P.name}<div class="window">${reel + P.amount + reel}</div></div>${P.message}</div>`,
  news: `<div class="page"><div class="mast">Daily Payments</div><div></div>${P.top + P.name + P.amount + P.message}<div class="cols"><i></i><i></i><i></i></div></div>`,
  mini: `<div class="pill"><svg viewBox="0 0 72 72"><circle cx="36" cy="36" r="36" fill="var(--pop)"/><path d="M20 37l11 11l21 -23" fill="none" stroke="var(--dark)" stroke-width="8" stroke-linecap="round" stroke-linejoin="round"/></svg><div>${P.top + P.name}</div>${P.amount}</div>${P.message}`};
const rep = (n, f) => Array.from({length: n}, (_, i) => f(i)).join(""), art = (w, h, s, c = "art") => `<svg class="${c}" viewBox="0 0 ${w} ${h}">${s}</svg>`, F = c => `fill="var(--${c})"`, L = (c, w) => `fill="none" stroke="var(--${c})" stroke-width="${w}" stroke-linecap="round" stroke-linejoin="round"`, B = (c, l, w = 8) => `${F(c)} stroke="var(--${l})" stroke-width="${w}" stroke-linejoin="round"`;
const star = (x, y, r, c, more = "") => `<path ${F(c)} ${more} d="M${Array.from({length: 10}, (_, i) => { const a = i * Math.PI / 5 - Math.PI / 2, k = i % 2 ? r * .45 : r; return (x + k * Math.cos(a)).toFixed(1) + " " + (y + k * Math.sin(a)).toFixed(1); }).join("L")}Z"/>`;
const any = i => ((Math.sin(i * 12.9898) * 43758.5453) % 1 + 1) % 1; // looks random, but is the same every time
function splash(x, y, r, wide, n, c, seed) { // a smooth blot with drops around it
  const p = Array.from({length: n * 2}, (_, i) => { const a = i * Math.PI / n, k = r * (i % 2 ? .72 + .1 * any(seed + i) : .98 + .34 * any(seed + i)); return [x + k * wide * Math.cos(a), y + k * Math.sin(a)]; });
  const mid = i => { const a = p[i % p.length], b = p[(i + 1) % p.length]; return `${((a[0] + b[0]) / 2).toFixed(1)} ${((a[1] + b[1]) / 2).toFixed(1)}`; };
  return `<path ${F(c)} d="M${mid(0)}${rep(p.length, i => `Q${p[(i + 1) % p.length].map(v => v.toFixed(1)).join(" ")} ${mid(i + 1)}`)}Z"/>` + rep(9, i => { const a = any(seed + 40 + i) * 6.3, k = r * (1.12 + .3 * any(seed + 60 + i)); return `<circle ${F(c)} cx="${(x + k * wide * Math.cos(a)).toFixed(1)}" cy="${(y + k * Math.sin(a)).toFixed(1)}" r="${(5 + 11 * any(seed + 80 + i)).toFixed(1)}"/>`; });
}
const waves = '<svg viewBox="0 0 100 240"><path d="M16 88q18 32 0 64"/><path d="M44 62q36 58 0 116"/><path d="M72 36q54 84 0 168"/></svg>';
Object.assign(STYLE, {
  soundbox: `<div class="a">${waves + waves}<div class="b">${P.top + P.name + P.amount}</div></div>${P.message}`,
  shagun: `<div class="a"><svg viewBox="-200 -200 400 400">${petals(14, 104, 88, 52, "pop")}${petals(14, 108, 60, 30, "dark")}<circle r="106" ${F("pop")}/><circle r="90" ${F("dark")}/>${dots(20, 76, 6, "pop")}${petals(8, 14, 46, 26, "pop")}</svg>${P.top + P.name + P.amount}</div>${P.message}`,
  matchbox: `<div class="a"><div class="b"><div class="c">${P.top + P.name}</div><div class="d">${P.amount}</div></div><svg viewBox="0 0 118 400" preserveAspectRatio="none">${rep(8, i => `<path ${F("light")} d="M0 ${20 + i * 48}h76v15h-76z"/><ellipse ${F("main")} cx="84" cy="${27.5 + i * 48}" rx="20" ry="15"/>`)}</svg></div>${P.message}`,
  poster: `<div class="a">${P.top + P.name + P.amount}<div class="b">${rep(5, i => `<span style="--i:${i}">★</span>`)}</div>${P.message}</div>`,
  warli: `<div class="a">${art(110, 110, `<circle cx="55" cy="55" r="16"/><circle cx="55" cy="55" r="28" fill="none"/>${rep(16, i => `<path transform="rotate(${i * 22.5} 55 55)" d="M55 20V4"/>`)}`, "n")}${art(110, 150, `<path fill="none" d="M55 148V40M55 100L25 72M55 84L86 58M55 62L34 40"/>${rep(14, i => `<circle stroke="none" cx="${18 + any(i) * 76}" cy="${10 + any(i + 9) * 62}" r="8"/>`)}`, "t")}${P.top + P.name + P.amount + P.message}${art(860, 132, rep(9, i => `<g class="m"><g transform="translate(${50 + i * 95} ${i % 2 ? 8 : 0})"><circle cx="0" cy="12" r="9"/><path d="M-20 28h40L0 60zM0 54L18 86h-36z"/><path fill="none" d="M-20 28L-48 ${i % 2 ? 40 : 56}M20 28L48 ${i % 2 ? 48 : 48}M-9 86L-20 118h-8M9 86L22 114h8"/></g></g>`), "r")}</div>`,
  chaiglass: `<div class="a">${art(460, 520, `<g class="steam">${[150, 230, 310].map(x => `<path ${L("light", 13)} d="M${x} 104q-34 -26 0 -50t0 -50"/>`).join("")}</g><path fill="var(--light)" opacity=".45" d="M40 130H420L374 508Q230 528 86 508Z"/><path ${F("main")} d="M47 184H413L374 500Q230 520 86 500Z"/>${rep(7, i => `<path stroke="var(--light)" stroke-width="7" opacity=".16" d="M${92 + i * 46} 200L${122 + i * 36} 500"/>`)}<ellipse cx="230" cy="184" rx="183" ry="24" ${F("pop")}/><path ${L("light", 12)} d="M40 130H420L374 508Q230 528 86 508Z"/>`)}<div class="b">${P.amount}</div></div><div class="c">${P.top + P.name}</div><p class="message line"></p>`,
  samosa: `<div class="a">${art(620, 480, `<path ${B("pop", "dark", 12)} d="M310 12Q340 12 358 42L600 404Q624 462 564 464H56Q-4 462 20 404L262 42Q280 12 310 12Z"/><path ${L("dark", 7)} opacity=".45" d="M54 432${rep(14, () => "q18 -30 36 0")}"/><path ${L("dark", 7)} opacity=".35" d="M286 48q24 18 48 0M268 78q42 24 84 0"/><circle cx="262" cy="158" r="15" ${F("dark")}/><circle cx="358" cy="158" r="15" ${F("dark")}/><circle cx="267" cy="153" r="5" fill="#fff"/><circle cx="363" cy="153" r="5" fill="#fff"/><path ${L("dark", 8)} d="M286 176q24 30 48 0"/><ellipse cx="232" cy="186" rx="18" ry="10" fill="#e2572b" opacity=".6"/><ellipse cx="388" cy="186" rx="18" ry="10" fill="#e2572b" opacity=".6"/>`)}<div class="b">${P.amount + P.top}</div></div>${P.name}<p class="message line"></p>`,
  led: `<div class="a">${P.top + P.name + P.amount + P.message}</div>`,
  diya: `<div class="a">${art(680, 476, `<circle cx="340" cy="150" r="146" ${F("pop")} opacity=".2"/><circle cx="340" cy="150" r="104" ${F("pop")} opacity=".25"/><g class="flame"><path ${F("pop")} d="M340 6C400 100 428 160 396 214Q340 268 284 214C252 160 304 96 340 6Z"/><path ${F("light")} d="M340 96C370 150 380 180 364 212Q340 236 316 212C300 180 322 146 340 96Z"/></g><path ${B("main", "pop", 10)} d="M20 236Q340 330 660 236Q632 466 340 466Q48 466 20 236Z"/><path ${F("dark")} d="M40 242Q340 206 640 242Q340 322 40 242Z"/><path stroke="var(--light)" stroke-width="8" stroke-linecap="round" d="M340 214v36"/>${rep(13, i => { const x = 88 + i * 42; return `<circle cx="${x}" cy="${(296 - ((x - 340) / 280) ** 2 * 32 + 4).toFixed(0)}" r="7" ${F("pop")}/>`; })}`)}<div class="b">${P.amount}</div></div><div class="c">${P.top + P.name}</div><p class="message line"></p>`,
  holi: `<div class="a">${art(880, 560, splash(230, 190, 170, 1, 9, "pop", 3) + splash(660, 340, 180, 1, 9, "main", 11) + splash(640, 150, 110, 1, 8, "pop", 23) + splash(230, 400, 120, 1, 8, "main", 31) + splash(440, 280, 206, 1.42, 13, "dark", 7))}<div class="b">${P.top + P.name + P.amount}</div></div><p class="message line"></p>`,
  eid: `<div class="a">${art(640, 640, `<path ${B("dark", "pop", 11)} d="M16 628V320Q16 212 148 170Q272 126 320 12Q368 126 492 170Q624 212 624 320V628Z"/><path ${L("pop", 4)} opacity=".7" d="M40 606V324Q40 232 156 194Q276 154 320 66Q364 154 484 194Q600 232 600 324V606Z"/><path ${F("pop")} d="M346 128a58 58 0 1 0 38 86a46 46 0 1 1 -38 -86Z"/>${[[374, 168, 17], [220, 212, 10], [438, 214, 10], [268, 158, 8]].map(([x, y, r], i) => star(x, y, r, i ? "light" : "pop", 'class="tw"')).join("")}${[98, 542].map(x => `<g class="lamps"><path ${L("pop", 5)} d="M${x} 196v60"/><path ${B("main", "pop", 6)} d="M${x - 14} 256h28l16 24v44l-16 24h-28l-16 -24v-44z"/><circle cx="${x}" cy="302" r="13" ${F("pop")}/></g>`).join("")}<path ${F("main")} d="M40 606V580${rep(14, () => "q20 -34 40 0")}V606Z"/>`)}<div class="b">${P.top + P.name + P.amount}</div></div><p class="message line"></p>`,
  xmas: `<div class="a">${art(620, 660, `<path ${F("dark")} d="M268 590h84v60h-84z"/>${[[310, 262, 592, 296], [310, 154, 400, 226], [310, 62, 246, 150]].map(([x, y, b, w]) => `<path ${B("main", "light", 7)} d="M${x} ${y}L${x + w} ${b}${rep(6, () => `q${-w / 6} 34 ${-w / 3} 0`)}Z"/>`).join("")}<g class="bulbs">${[[250, 208], [320, 232], [376, 204], [196, 352], [282, 372], [360, 374], [432, 350], [270, 304], [350, 306], [310, 150]].map(([x, y], i) => `<circle cx="${x}" cy="${y}" r="13" fill="${i % 3 ? "var(--pop)" : i % 2 ? "#ff6b5e" : "var(--light)"}"/>`).join("")}</g>${star(310, 52, 48, "pop", 'stroke="var(--light)" stroke-width="6" stroke-linejoin="round"')}`)}<div class="b">${P.amount}</div></div><div class="c">${P.top + P.name}</div><p class="message line"></p>`,
  cake: `<svg viewBox="0 0 400 104">${rep(5, i => `<g transform="translate(${40 + i * 80})"><path ${F("main")} stroke="var(--light)" stroke-width="4" d="M-10 44h20v62h-20z"/><path stroke="var(--light)" stroke-width="5" d="M-10 66l20 -12M-10 88l20 -12"/><path class="flame" ${F("pop")} d="M0 2q18 24 0 38q-18 -14 0 -38z"/></g>`)}</svg><div class="b">${P.top + P.name}</div><div class="c">${P.amount}</div><div class="d"></div><p class="message line"></p>`,
  pumpkin: `<div class="a">${art(680, 550, `<path ${B("dark", "main", 6)} d="M306 118Q316 60 276 26L330 6Q376 50 372 118Z"/>${[[150, 335, 142, 176], [530, 335, 142, 176], [240, 330, 150, 200], [440, 330, 150, 200], [340, 326, 140, 210]].map(([x, y, a, b]) => `<ellipse cx="${x}" cy="${y}" rx="${a}" ry="${b}" ${B("main", "dark", 9)}/>`).join("")}<path class="glow" ${B("pop", "dark", 8)} d="M206 208L276 306H136ZM474 208L544 306H404ZM340 296L366 338H314Z"/><path ${B("dark", "pop", 7)} d="M74 358Q340 414 606 358Q580 526 340 526Q100 526 74 358Z"/><path ${F("main")} d="M168 374l46 8v26h-44zM466 382l46 -8l-2 34h-44zM312 524h56v-20h-56z"/>`)}<div class="b">${P.amount}</div></div><div class="c">${P.top + P.name}</div><p class="message line"></p>`,
  ghost: `<div class="a">${art(600, 650, `<path ${B("light", "dark", 10)} d="M36 604V280A264 264 0 0 1 564 280V604${rep(4, () => "q-33 56 -66 0t-66 0")}Z"/><path ${B("light", "dark", 10)} d="M40 330q-60 40 -26 92M560 330q60 40 26 92"/><ellipse class="eye" cx="226" cy="182" rx="27" ry="38" ${F("dark")}/><ellipse class="eye" cx="374" cy="182" rx="27" ry="38" ${F("dark")}/><circle cx="235" cy="168" r="10" fill="#fff"/><circle cx="383" cy="168" r="10" fill="#fff"/><ellipse cx="300" cy="248" rx="21" ry="26" ${F("dark")}/><ellipse cx="160" cy="236" rx="28" ry="15" ${F("main")} opacity=".4"/><ellipse cx="440" cy="236" rx="28" ry="15" ${F("main")} opacity=".4"/>`)}<div class="b">${P.top + P.name + P.amount}</div></div><p class="message line"></p>`,
  scroll: `<div class="a"></div><div class="b">${P.top + P.name + P.amount + P.message}</div><div class="a"><svg viewBox="-65 -65 130 130">${rep(12, i => `<circle ${F("main")} r="14" cy="-48" transform="rotate(${i * 30})"/>`)}<circle r="52" ${F("main")}/><circle r="40" ${L("light", 4)}/><path ${L("light", 9)} d="M-18 2l13 14l24 -28"/></svg></div>`,
});
const flower = (x, y, k, c = "pop") => `<g transform="translate(${x} ${y}) scale(${k})">${rep(5, i => `<path ${B(c, "main", 2)} transform="rotate(${i * 72})" d="M0 -4C-20 -16 -18 -40 -5 -42L0 -36L5 -42C18 -40 20 -16 0 -4Z"/>`)}<circle r="6" ${F("main")}/></g>`;
const plane = `<svg viewBox="0 0 60 60"><path ${F("pop")} d="M54 6q-6 -4 -14 4l-9 9L8 12l-5 5l19 11l-9 10l-8 -1l-4 4l10 5l5 10l4 -4l-1 -8l10 -9l11 19l5 -5l-7 -23l9 -9q8 -8 7 -11z"/></svg>`;
Object.assign(STYLE, {
  battle: `<div class="a">${P.name}<i></i></div>${P.amount}<div class="b">${P.top + P.message}</div>`,
  cyber: `<div class="a">${P.top + P.name}<div class="b">${P.amount}</div>${P.message}<i></i></div>`,
  card: `<div class="a"><div class="b">${P.name}</div><div class="c"><svg viewBox="0 0 300 300">${star(150, 156, 148, "pop", 'stroke="var(--dark)" stroke-width="9" stroke-linejoin="round"')}</svg>${P.amount}</div><div class="d">${P.top + P.message}</div></div>`,
  jersey: `<div class="a">${art(700, 680, `<path ${B("main", "dark", 9)} d="M236 28Q350 84 464 28L572 66L692 248L572 320L540 274V668H160V274L128 320L8 248L128 66Z"/><path ${F("pop")} d="M236 28Q350 84 464 28L488 36Q350 116 212 36ZM8 248L128 320L144 296L26 224ZM692 248L572 320L556 296L674 224ZM160 612H540V634H160Z"/><path ${L("dark", 6)} opacity=".35" d="M160 274Q176 200 168 150M540 274Q524 200 532 150"/>`)}<div class="b">${P.name + P.amount + P.top}</div></div><p class="message line"></p>`,
  score: `<svg viewBox="0 0 860 150">${[110, 750].map(x => `<path ${F("dark")} d="M${x - 8} 90h16v60h-16zM${x - 92} 6h184v92h-184z"/><g class="lamp">${rep(8, i => `<circle ${F(i % 3 ? "pop" : "light")} r="17" cx="${x - 66 + (i % 4) * 44}" cy="${30 + (i >> 2) * 43}"/>`)}</g>`).join("")}</svg><div class="a">${P.top}<div class="b"><div class="c">${P.name}</div><div class="d">${P.amount}</div></div>${P.message}</div>`,
  tv: `<svg viewBox="0 0 320 124"><path ${L("dark", 11)} d="M150 120L50 14M170 120L280 22"/><circle cx="50" cy="14" r="13" ${F("pop")}/><circle cx="280" cy="22" r="13" ${F("pop")}/><path ${F("dark")} d="M100 124q60 -56 120 0z"/></svg><div class="a"><div class="b">${P.top + P.name + P.amount + P.message}</div><div class="c"><i></i><i></i></div></div>`,
  window: `<div class="a"><div class="b"><span>UPI payment</span><i>–</i><i>×</i></div><div class="c"><svg viewBox="0 0 150 150"><circle cx="82" cy="82" r="62" ${F("dark")}/><circle cx="70" cy="70" r="62" ${B("pop", "dark", 7)}/><path ${L("dark", 14)} d="M40 72l22 24l40 -48"/></svg><div>${P.top + P.name + P.amount + P.message}</div></div><div class="d">OK</div></div>`,
  vinyl: `<div class="a"><div class="b"><i></i>${P.amount}</div><div class="c">${P.top + P.name}</div></div>${P.message}`,
  clapper: `<div class="a"></div><div class="a"></div><div class="b"><div class="c">${P.top + P.name}</div><div class="d">${P.amount}</div>${P.message}</div>`,
  boarding: `<div class="a"><div class="b"><div class="d">${P.top + plane}</div>${P.name + P.message}</div><div class="c"><div class="d"></div>${P.amount}<i></i></div></div>`,
  chalk: `<svg viewBox="0 0 400 90"><path ${L("main", 9)} d="M10 88L200 10L390 88"/><circle cx="200" cy="12" r="11" ${F("light")}/></svg><div class="a"><svg viewBox="0 0 108 108"><path ${L("light", 5)} d="M16 46h58v26q0 24 -29 24t-29 -24zM74 54q22 -4 20 14t-22 14M30 32q-8 -10 0 -18M46 32q-8 -10 0 -18M62 32q-8 -10 0 -18"/></svg><svg viewBox="0 0 108 108"><path ${L("light", 5)} d="M20 40q0 -24 34 -24t34 24zM16 56q9 -10 18 0t18 0t18 0t22 0M20 74h68q0 18 -16 18h-36q-16 0 -16 -18zM44 26v2M58 24v2M68 30v2"/></svg>${P.top + P.name}<div class="b"></div>${P.amount + P.message}</div>`,
  terminal: `<div class="a"><div class="b"><i></i><i></i><i></i></div><div class="c"><div class="d">$ upi --watch</div>${P.top + P.name + P.amount + P.message}</div></div>`,
  cat: `<div class="a">${art(460, 316, `<path ${B("pop", "dark", 10)} d="M62 156L48 20Q48 6 64 14L156 74Q230 52 304 74L396 14Q412 6 412 20L398 156Q428 210 410 316H50Q32 210 62 156Z"/><path ${F("main")} d="M76 118L68 44L124 82ZM384 118L392 44L336 82Z"/><g class="eye"><ellipse cx="156" cy="180" rx="19" ry="26" ${F("dark")}/><ellipse cx="304" cy="180" rx="19" ry="26" ${F("dark")}/><circle cx="163" cy="170" r="8" fill="#fff"/><circle cx="311" cy="170" r="8" fill="#fff"/></g><path ${F("main")} d="M214 208h32l-16 18z"/><path ${L("dark", 7)} d="M230 226q-2 22 -26 18M230 226q2 22 26 18M108 214l-74 -12M108 232l-72 12M352 214l74 -12M352 232l72 12"/><path ${L("dark", 8)} d="M206 66v30M230 62v40M254 66v30"/>`)}</div><div class="b"><svg viewBox="0 0 520 92">${[60, 460].map(x => `<path ${B("pop", "dark", 9)} d="M${x - 50} 6h100v36a50 44 0 0 1 -100 0z"/><path ${L("dark", 7)} d="M${x - 16} 58v24M${x + 16} 58v24"/>`).join("")}</svg>${P.top + P.name + P.amount + P.message}</div>`,
  sakura: `<div class="a"><div>${P.top + P.name + P.message}</div><div class="c">${P.amount}</div><svg viewBox="0 0 520 230"><path ${L("dark", 11)} d="M520 40Q400 30 300 74Q220 104 130 96"/><path ${L("dark", 7)} d="M400 42Q352 92 330 142M282 82Q252 56 214 50M190 100Q168 124 134 138"/>${[[130, 96, 1], [214, 48, .9], [330, 146, 1.1], [276, 84, 1.2], [392, 40, 1.1], [456, 44, .9], [136, 142, .8], [186, 104, .8]].map(([x, y, k]) => flower(x, y, k)).join("")}</svg><div class="d">${rep(6, i => `<i style="left:${8 + i * 16}%;animation-delay:${(-i * 1.7).toFixed(1)}s"></i>`)}</div></div>`,
  planet: `<div class="a">${art(820, 520, `${rep(16, i => { const x = any(i + 1) * 800 + 10, y = any(i + 20) * 490 + 10; return Math.hypot(x - 410, y - 256) < 236 ? "" : star(x, y, 7 + 9 * any(i + 40), i % 3 ? "light" : "pop", 'class="st"'); })}<g transform="rotate(-14 410 260)"><path ${L("pop", 30)} d="M44 300A372 92 0 0 1 776 300"/></g><circle cx="410" cy="256" r="224" ${B("main", "dark", 9)}/><path ${F("dark")} opacity=".28" d="M192 206Q410 270 628 206Q636 236 634 262Q410 330 186 262Q184 236 192 206ZM224 134Q410 182 596 134L570 100Q410 138 250 100Z"/><g transform="rotate(-14 410 260)"><path ${L("dark", 40)} d="M44 300A372 92 0 0 0 776 300"/><path ${L("pop", 28)} d="M44 300A372 92 0 0 0 776 300"/></g>`)}<div class="b">${P.top + P.amount}</div></div><p class="name line"></p><p class="message line"></p>`,
  balloon: `<div class="a">${art(600, 730, `<path ${B("main", "light", 9)} d="M300 10C480 10 588 136 588 272C588 420 450 490 372 580H228C150 490 12 420 12 272C12 136 120 10 300 10Z"/><path ${F("pop")} d="M300 14C392 60 430 150 430 272C430 420 372 500 340 576H260C228 500 170 420 170 272C170 150 208 60 300 14Z"/><path ${F("main")} d="M300 14C334 80 346 160 346 272C346 420 328 500 318 576H282C272 500 254 420 254 272C254 160 266 80 300 14Z"/><path ${L("light", 6)} d="M232 580L254 660M368 580L346 660"/><path ${B("dark", "light", 7)} d="M244 640h112l-10 84h-92z"/>`)}<div class="b">${P.top + P.amount}</div></div>${P.name}<p class="message line"></p>`,
  glass: `<div class="a">${P.amount}<div class="b">${P.top + P.name + P.message}</div></div>`,
  line: P.top + P.name + P.amount + P.message,
  highway: `<div class="a"><svg viewBox="0 0 150 250"><path ${L("light", 24)} d="M75 238V34M24 84L75 28L126 84"/></svg><div class="b">${P.top + P.name + P.amount}</div></div><div class="c">${P.message}</div>`,
  heart: `<div class="a">${art(680, 590, `<path ${B("main", "light", 11)} d="M340 576C70 394 12 280 12 184C12 82 94 14 184 14C252 14 312 50 340 110C368 50 428 14 496 14C586 14 668 82 668 184C668 280 610 394 340 576Z"/><path ${L("pop", 13)} opacity=".8" d="M66 190Q66 96 150 72"/>${[[52, 470, 1], [612, 480, 1.2], [118, 540, .7], [560, 552, .7]].map(([x, y, k]) => `<path class="small" ${B("pop", "dark", 5)} transform="translate(${x} ${y}) scale(${k})" d="M0 34C-40 6 -44 -28 -20 -30C-8 -30 -2 -22 0 -14C2 -22 8 -30 20 -30C44 -28 40 6 0 34Z"/>`).join("")}`)}<div class="b">${P.top + P.name + P.amount}</div></div><p class="message line"></p>`,
});
// The animated overlays. They are drawn live, frame by frame, by one shared WebGL canvas, and copied to the alert.
// Numbers are single lines (140 high), so they can be poured in gold, inlaid, or written with a sparkler.
const GLYPH = {0: [92, "M46 6C20 6 10 34 10 70S20 134 46 134S82 106 82 70S72 6 46 6Z"], 1: [58, "M10 36L40 8V134"], 2: [88, "M12 42C12 20 26 6 45 6S77 20 77 40C77 68 38 94 11 133H80"], 3: [86, "M12 28C18 14 29 6 43 6C61 6 74 18 74 36S60 66 38 66C62 66 78 79 78 99S63 134 42 134C25 134 13 125 7 109"],
  4: [96, "M64 134V8L8 98H90"], 5: [88, "M74 7H24L17 64C25 55 34 51 45 51C65 51 80 68 80 92S64 134 43 134C26 134 14 125 7 110"], 6: [90, "M66 8C36 18 10 52 10 92C10 118 24 134 45 134S80 117 80 93S65 53 46 53C28 53 12 68 10 92"], 7: [84, "M8 7H76L32 134"],
  8: [88, "M44 65C27 65 16 53 16 36S27 6 44 6S72 19 72 36S61 65 44 65C22 65 8 79 8 99S22 134 44 134S80 119 80 99S66 65 44 65Z"], 9: [90, "M24 132C54 122 80 88 80 48C80 22 66 6 45 6S10 23 10 47S25 87 44 87C62 87 78 72 80 48"], "₹": [88, "M10 7H80M10 41H80M10 7H28C50 7 60 21 60 40S46 73 24 73H12L64 134"], ".": [26, "M13 131V134"]};
const shapes = {}, ease = {out: x => 1 - (1 - x) ** 3, io: x => x < .5 ? 4 * x ** 3 : 1 - (2 - 2 * x) ** 3 / 2, back: x => 1 + 2.4 * (x - 1) ** 3 + 1.4 * (x - 1) ** 2}, span = (t, a, b) => Math.min(1, Math.max(0, (t - a) / (b - a))), mixed = (a, b, k) => a + (b - a) * k;
function shape(c) { // a number as rows of points
  if (shapes[c]) return shapes[c]; const [w, d] = GLYPH[c] ?? GLYPH[0], p = document.createElementNS("http://www.w3.org/2000/svg", "path");
  return shapes[c] = [w, d.match(/M[^M]+/g).map(s => { p.setAttribute("d", s); const l = p.getTotalLength(), n = Math.max(2, Math.ceil(l / 3)); return Array.from({length: n + 1}, (_, i) => { const q = p.getPointAtLength(l * i / n); return [q.x, q.y]; }); })];
}
const written = new Map();
function write(text) { // the whole amount: its lines, and for every spot the distance to the nearest line and where along the writing that is
  if (written.has(text)) return written.get(text);
  const pad = 60, lines = []; let x = pad; for (const c of text) { const [w, l] = shape(c); for (const s of l) lines.push(s.map(p => [p[0] + x, p[1] + pad])); x += w + 13; }
  const w = Math.ceil((x - 13 + pad) / 2), h = 130, d = new Float32Array(w * h * 2), all = lines.reduce((n, l) => n + l.length - 1, 0), path = []; for (let i = 0; i < d.length; i += 2) d[i] = 3600;
  let n = 0; for (const l of lines) for (let i = 1; i < l.length; i++, n++) { const [ax, ay] = l[i - 1], [bx, by] = l[i], ux = bx - ax, uy = by - ay, q = ux * ux + uy * uy || 1; path.push([ax - w, ay - h, n / all, i === 1]);
    for (let yy = Math.max(0, Math.floor((Math.min(ay, by) - 60) / 2)), ye = Math.min(h - 1, Math.ceil((Math.max(ay, by) + 60) / 2)); yy <= ye; yy++) for (let xx = Math.max(0, Math.floor((Math.min(ax, bx) - 60) / 2)), xe = Math.min(w - 1, Math.ceil((Math.max(ax, bx) + 60) / 2)); xx <= xe; xx++) {
      const px = xx * 2 + 1 - ax, py = yy * 2 + 1 - ay, k = Math.min(1, Math.max(0, (px * ux + py * uy) / q)), dx = px - k * ux, dy = py - k * uy, s = dx * dx + dy * dy, o = (yy * w + xx) * 2; if (s < d[o]) { d[o] = s; d[o + 1] = (n + k) / all; } } }
  for (let k = 0; k < 4; k++) for (const [step, size] of [[2, w * h * 2], [w * 2, w * h * 2]]) { for (let i = step; i < size - step; i += 2) { d[i] = d[i] * .5 + (d[i - step] + d[i + step]) * .25; } } // soft joins where two lines meet, like metal that has run together
  const r = {w: w * 2, h: h * 2, tw: w, th: h, d, path}; written.set(text, r); if (written.size > 24) written.delete(written.keys().next().value); return r;
}
const COMMON = `#version 300 es
precision highp float; uniform vec4 V; uniform vec2 S; uniform float t, sw, out_, rnd; uniform vec3 cm, cp, cd, cl; uniform sampler2D A, B; uniform vec4 ta, tb; uniform vec2 za, zb;
float h1(float n){return fract(sin(n)*43758.5453);} float h2(vec2 p){return fract(sin(dot(p,vec2(127.1,311.7)))*43758.5453);}
float noise(vec2 p){vec2 i=floor(p),f=fract(p);f=f*f*(3.-2.*f);return mix(mix(h2(i),h2(i+vec2(1,0)),f.x),mix(h2(i+vec2(0,1)),h2(i+vec2(1,1)),f.x),f.y);}
float fbm(vec2 p){float a=.5,s=0.;for(int i=0;i<4;i++){s+=a*noise(p);p=p*2.03+17.;a*=.5;}return s;}
float box(vec2 p,vec2 b,float r){vec2 q=abs(p)-b+r;return min(max(q.x,q.y),0.)+length(max(q,0.))-r;}
float smax(float a,float b,float k){float h=clamp(.5+.5*(a-b)/k,0.,1.);return mix(b,a,h)+k*h*(1.-h);}
vec2 num(sampler2D X,vec4 k,vec2 z,vec2 p){vec2 u=(p-k.xy)/k.z/z+.5,o=max(abs(u-.5)-.5,0.)*z;vec4 c=texture(X,clamp(u,0.,1.));return vec2((c.r+dot(o,o))*k.z*k.z,c.g);}
vec3 hue(vec3 c,float a){vec3 k=vec3(.57735);return max(c*cos(a)+cross(k,c)*sin(a)+k*dot(k,c)*(1.-cos(a)),0.);}
float ink(float d){return clamp(.5-d*V.x,0.,1.);}
`;
let gpu;
function GPU() {
  if (gpu !== undefined) return gpu; const c = document.createElement("canvas"), gl = c.getContext("webgl2", {antialias: false, alpha: true, premultipliedAlpha: true}); if (!gl) return gpu = null;
  c.width = c.height = 2000; c.addEventListener("webglcontextlost", () => { gpu = undefined; }); gl.getExtension("OES_texture_float_linear"); const quad = gl.createBuffer(); gl.bindBuffer(gl.ARRAY_BUFFER, quad); gl.bufferData(gl.ARRAY_BUFFER, new Float32Array([-1, -1, 1, -1, -1, 1, 1, 1]), gl.STATIC_DRAW);
  const progs = {}, texs = new Map(), many = gl.createBuffer(), full = "#version 300 es\nin vec2 q;void main(){gl_Position=vec4(q,0,1);}";
  function prog(name, fs, vs = full) { if (progs[name]) return progs[name]; const p = gl.createProgram(); for (const [k, s] of [[gl.VERTEX_SHADER, vs], [gl.FRAGMENT_SHADER, fs]]) { const x = gl.createShader(k); gl.shaderSource(x, s); gl.compileShader(x); if (!gl.getShaderParameter(x, gl.COMPILE_STATUS)) throw Error(name + ": " + gl.getShaderInfoLog(x)); gl.attachShader(p, x); }
    gl.bindAttribLocation(p, 0, "q"); gl.linkProgram(p); if (!gl.getProgramParameter(p, gl.LINK_STATUS)) throw Error(name + ": " + gl.getProgramInfoLog(p)); const u = {}; for (let i = gl.getProgramParameter(p, gl.ACTIVE_UNIFORMS); i--;) { const {name: n, type} = gl.getActiveUniform(p, i), k = n.replace("[0]", ""); u[k] = [gl.getUniformLocation(p, n), type]; } return progs[name] = {p, u}; }
  function tex(key, make) { if (texs.has(key)) return texs.get(key); const x = gl.createTexture(), v = make(); gl.bindTexture(gl.TEXTURE_2D, x); if (v.d) gl.texImage2D(gl.TEXTURE_2D, 0, gl.RG16F, v.tw, v.th, 0, gl.RG, gl.FLOAT, v.d); else { gl.pixelStorei(gl.UNPACK_PREMULTIPLY_ALPHA_WEBGL, true); gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, gl.RGBA, gl.UNSIGNED_BYTE, v); gl.pixelStorei(gl.UNPACK_PREMULTIPLY_ALPHA_WEBGL, false); }
    for (const [k, o] of [[gl.TEXTURE_MIN_FILTER, gl.LINEAR], [gl.TEXTURE_MAG_FILTER, gl.LINEAR], [gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE], [gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE]]) gl.texParameteri(gl.TEXTURE_2D, k, o); texs.set(key, x); if (texs.size > 30) { const old = texs.keys().next().value; gl.deleteTexture(texs.get(old)); texs.delete(old); } return x; }
  function set(g, vals) { gl.useProgram(g.p); let slot = 0; for (const [k, v] of Object.entries(vals)) { const u = g.u[k]; if (!u) continue; const [l, ty] = u; if (ty === gl.SAMPLER_2D) { gl.activeTexture(gl.TEXTURE0 + slot); gl.bindTexture(gl.TEXTURE_2D, v); gl.uniform1i(l, slot++); } else if (ty === gl.FLOAT) typeof v === "number" ? gl.uniform1f(l, v) : gl.uniform1fv(l, v); else if (ty === gl.FLOAT_VEC2) gl.uniform2fv(l, v); else if (ty === gl.FLOAT_VEC3) gl.uniform3fv(l, v); else gl.uniform4fv(l, v); } }
  const at = (i, n, size, off, step) => { gl.enableVertexAttribArray(i); gl.vertexAttribPointer(i, size, gl.FLOAT, false, step, off); gl.vertexAttribDivisor(i, n); };
  return gpu = {c, gl, tex, begin(w, h, q) { gl.viewport(0, 2000 - Math.round(h * q), Math.round(w * q), Math.round(h * q)); gl.enable(gl.SCISSOR_TEST); gl.scissor(0, 2000 - Math.round(h * q), Math.round(w * q), Math.round(h * q)); gl.clearColor(0, 0, 0, 0); gl.clear(gl.COLOR_BUFFER_BIT); gl.enable(gl.BLEND); gl.blendFunc(gl.ONE, gl.ONE_MINUS_SRC_ALPHA); },
    paint(name, fs, vals) { set(prog(name, COMMON + fs), vals); gl.bindBuffer(gl.ARRAY_BUFFER, quad); at(0, 0, 2, 0, 0); for (const i of [1, 2, 3]) gl.disableVertexAttribArray(i); gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4); },
    copies(name, vs, fs, vals, data, n, add) { // many small pieces in one go: 12 numbers for each
      if (!n) return; set(prog(name, fs, vs), vals); gl.bindBuffer(gl.ARRAY_BUFFER, quad); at(0, 0, 2, 0, 0); gl.bindBuffer(gl.ARRAY_BUFFER, many); gl.bufferData(gl.ARRAY_BUFFER, data.subarray(0, n * 12), gl.DYNAMIC_DRAW); for (const i of [1, 2, 3]) at(i, 1, 4, (i - 1) * 16, 48);
      if (add) gl.blendFunc(gl.ONE, gl.ONE); gl.drawArraysInstanced(gl.TRIANGLE_STRIP, 0, 4, n); if (add) gl.blendFunc(gl.ONE, gl.ONE_MINUS_SRC_ALPHA); }};
}
const SHOW = {}, warm = () => { if (!SHOW[look.design]) return; const a = document.createElement("div"); a.innerHTML = STYLE[look.design]; const l = live(a, {amount: "1234567890.5"}, null), g = soft && GPU()?.gl; if (!g) return;
  let ms = 1e3; for (let i = 0; i < 3; i++) { const from = performance.now(); l.t += .1; l.draw(); g.readPixels(0, 0, 1, 1, g.RGBA, g.UNSIGNED_BYTE, new Uint8Array(4)); ms = Math.min(ms, performance.now() - from); } if (ms > 60) soft = 0; else if (ms > 25) soft = Math.min(soft, .6);
}; // gets the picture ready, so the first alert doesn't stutter, and measures how fast this computer is
 let soft = 1; // 1: full picture, less: a slow computer gets a softer picture instead of a jerky one
const rgb = s => { const m = s.trim().match(/^#(..)(..)(..)$/) ?? s.trim().match(/^#(.)(.)(.)$/)?.map(x => x + x); return m ? [1, 2, 3].map(i => parseInt(m[i].slice(-2), 16) / 255) : [1, 1, 1]; };
function live(a, e, own) { // runs one animated overlay inside the alert a
  const show = SHOW[look.design], [w, h] = show.size, c = a.querySelector("canvas"), g = c.getContext("2d"), cash = x => "₹" + x.amount.replace(/\.00$/, "");
  const s = {t: own ? 0 : show.rest, sw: -1, out: -1, now: cash(e), next: "", bare: !e.message, bare2: false, last: 0, on: true, speed: 1, n: 0, q: 0, theme: null, col: null, seed: any(cash(e).length + (e.name?.length ?? 0) * 7) * 100, rest: show.rest};
  const colours = () => { const v = getComputedStyle(a); return ["main", "pop", "dark", "light"].map(k => rgb(v.getPropertyValue("--" + k))); };
  s.draw = () => { // one frame, exactly as it looks at this moment
    const G = soft && GPU(); if (!G) { a.classList.add("flat"); return; }
    if (s.theme !== a.dataset.theme) { s.theme = a.dataset.theme; s.aim = colours(); s.col ??= s.aim; }
    s.fading = false; s.col = s.col.map((x, i) => x.map((v, j) => { const k = s.aim[i][j] - v; if (Math.abs(k) > .004) { s.fading = true; return v + k * .16; } return s.aim[i][j]; }));
    if (!s.q || !s.n) s.q = Math.min(2, Math.max(.5, Math.ceil(c.getBoundingClientRect().width / w * devicePixelRatio * 4) / 4 || 1)); const q = s.q * soft, W = Math.round(w * q), H = Math.round(h * q); if (c.width !== W || c.height !== H) { c.width = W; c.height = H; }
    const [cm, cp, cd, cl] = s.col, place = (text, bare) => { const f = write(text); return [f, show.number(f.w - 120, bare)]; }, [fa, ka] = place(s.now, s.bare), [fb, kb] = s.next ? place(s.next, s.bare2) : [fa, ka];
    const u = {V: [q, 2000, w, h], S: [w, h], t: s.t, sw: s.sw, out_: s.out, rnd: s.seed, cm, cp, cd, cl, A: G.tex("n" + s.now, () => fa), B: G.tex("n" + (s.next || s.now), () => fb), ta: ka, tb: kb, za: [fa.w, fa.h], zb: [fb.w, fb.h]};
    try { G.begin(w, h, q); show.draw(G, u, s, s.sw >= show.turn ? fb : fa, s.sw >= show.turn ? kb : ka); } catch (x) { console.error(x); soft = 0; a.classList.add("flat"); return; } g.clearRect(0, 0, W, H); g.drawImage(G.c, 0, 0, W, H, 0, 0, W, H); s.n++;
  };
  let used = 0; const tick = now => { if (!c.isConnected || a.live !== s) return; const d = Math.min(.1, (now - (s.last || now)) / 1000); s.last = now;
    if (s.on) { s.t += d; if (s.sw >= 0) { s.sw += d; if (s.sw > show.swap) { s.now = s.next; s.bare = s.bare2; s.next = ""; s.sw = -1; } } if (s.out >= 0) s.out += d * s.speed; }
    if (d && ++s.frames > 6) { used += d; if (s.frames === 18) { if (used / 12 > .045) { if (soft > .5) soft *= .6; else if (used / 12 > .08) { soft = 0; a.classList.add("flat"); return; } } s.frames = 6; used = 0; } }
    if (s.on || s.fading || s.theme !== a.dataset.theme || !s.n) s.draw(); requestAnimationFrame(tick); };
  s.frames = 0; s.pause = () => { s.on = false; }; s.play = () => { s.on = true; }; s.turn = x => { if (s.next) { s.now = s.next; s.bare = s.bare2; } s.next = cash(x); s.bare2 = !x.message; s.sw = 0; }; s.leave = v => { s.speed = v; s.out = 0; };
  a.live = s; if (own === null) { s.on = false; s.draw(); } else requestAnimationFrame(tick); return s;
}
// Liquid gold: a drop falls, spreads into a frame, and the amount rises out of it.
SHOW.gold = {size: [1000, 620], rest: 3.2, swap: 1.5, turn: .6, number: (w, bare) => { const k = Math.min(bare ? 1.36 : 1.24, 770 / w); return [500, bare ? 352 : 311, k, Math.max(9.5, 12.8 * k)]; }, draw(G, u, s) {
  const t = s.t, o = Math.max(0, s.out), gone = s.out >= 0, drops = [], drop = (x, y, r, sx = 1, sy = 1) => drops.push(x, y, Math.max(.01, r), sx / sy);
  // the drop that starts it, thrown droplets, and drips from the lower edge
  const f = span(t, 0, .42); if (f < 1) { const y = -90 + 393 * f * f; drop(500, y, 46, 1 - .3 * f, 1 + .55 * f); drop(500, y - 70 - 60 * f, 20 * (1 - f * .5), 1 - .3 * f, 1 + .7 * f); }
  for (let i = 0; i < 9; i++) { const k = span(t, .42, .95 + any(i) * .25); if (k > 0 && k < 1) { const a = i * 2.4 + any(i + 9) * .8, e = ease.out(k); drop(500 + Math.cos(a) * 445 * e, 303 + Math.sin(a) * 215 * e - Math.sin(k * 3.14) * 40, (15 + 9 * any(i + 5)) * (1 - .35 * k)); } }
  if (t > 1.9 && !gone) for (let i = 0; i < 2; i++) { const T = t - 2.1 - i * 2.3, n = Math.floor(T / 4.6), k = T - n * 4.6; if (n >= 0) { const x = 150 + 700 * any(n * 3 + i + 1), g = span(k, 0, 1.3), fall = Math.max(0, k - 1.3); drop(x, 527 + 16 * ease.out(g) + 900 * fall * fall, 13 * ease.out(g) * (1 - span(fall, .25, .42) * .6), 1, 1 + .5 * g + 2 * fall); } }
  while (drops.length < 56) drops.push(0, -999, .01, 1);
  // m: how far the metal has become the number. Between two amounts it melts into a pool and rises again
  let m = ease.io(span(t, .78, 1.55)); if (s.sw >= 0) m = s.sw < .6 ? 1 - ease.io(span(s.sw, 0, .56)) : ease.io(span(s.sw, .64, 1.35));
  let open = ease.back(span(t, .4, 1.12)), fall = 0; if (gone) { m *= 1 - ease.io(span(o, 0, .5)); open *= 1 - ease.io(span(o, .22, .8)); fall = span(o, .8, 1.2); } // it gathers into one drop again and falls
  G.paint("gold", GOLD, {...u, D: drops, m, open, pulse: s.sw >= 0 ? s.sw : t > .42 && t < 1.9 ? t - .42 : -1, fall, wide: s.sw >= .6 ? u.zb[0] * u.tb[2] - 120 * u.tb[2] : u.za[0] * u.ta[2] - 120 * u.ta[2], pick: s.sw >= .6 ? 1 : 0});
}};
const GOLD = `uniform vec4 D[14]; uniform float m, open, pulse, fall, wide, pick; out vec4 o;
vec2 half_(){return mix(vec2(26,20),vec2(452,226),min(open,1.045));}
float ring(vec2 p,out float along){vec2 c=p-vec2(500,300);float d=box(c,half_(),mix(20.,64.,clamp(open,0.,1.)));along=atan(c.y*1.9,c.x);float thin=mix(30.,7.,smoothstep(0.,1.,open));
  float w=thin+1.8*sin(along*3.+t*1.1)+1.2*sin(along*7.-t*1.7)+7.*exp(-pow(abs(sin((along-t*.55)*.5)),2.)*26.)+5.*exp(-pow(abs(sin((along+2.2-t*.4)*.5)),2.)*40.);
  if(pulse>=0.){float k=abs(sin(along*.5+1.57))*3.14;w+=7.*exp(-pow((k-pulse*3.4)*1.6,2.))*smoothstep(1.6,.9,pulse);}
  return w*w-d*d;}
float field(vec2 p){p.y-=fall*fall*560.;p.y=mix(p.y,303.+(p.y-303.)/(1.+fall*1.1),step(.001,fall));
  float along,f=ring(p,along);f=mix(-9e4,f,smoothstep(.004,.05,open));
  // the pool grows wide and flat, then the number stands up out of it
  float a=smoothstep(0.,.42,m),up=smoothstep(.26,1.,m);up=up+.10*sin(up*6.283)*(1.-up);vec2 c=p-vec2(500,mix(303.,ta.y,a));vec2 z=vec2(p.x,ta.y+(p.y-ta.y)/max(up,.07));
  float r=mix(ta.w*ta.w-num(A,ta,za,z).x,tb.w*tb.w-num(B,tb,zb,z).x,pick);r=mix(-3000.,r,smoothstep(.2,.45,m));
  float here=smoothstep(0.,.12,open)*step(.0001,open)+step(.001,fall),w=1.+.05*sin(t*8.);vec2 e=c/vec2(mix(1.22,wide/128.,a)*w,mix(.8,.2,a)/w);float bl=4096.*min(here,1.)*(1.-smoothstep(.3,.56,m))-dot(e,e)-step(.56,m)*9e4;
  f=smax(f,smax(bl,r,mix(260.,1.,smoothstep(.7,1.,m))),mix(1.,300.,step(m,.02)));
  for(int i=0;i<14;i++){vec4 d=D[i];if(d.z<.1)continue;vec2 v=p-d.xy;v.x/=sqrt(d.w);v.y*=sqrt(d.w);f=smax(f,d.z*d.z-dot(v,v),420.);}
  return f;}
vec3 ramp(float v){vec3 k0=cp*vec3(.17,.09,.05)+cd*.10,k1=cp*vec3(.80,.64,.50),k3=mix(cp,vec3(1.,.97,.86),.72);vec3 c=mix(k0,k1,smoothstep(0.,.34,v));c=mix(c,cp*1.03,smoothstep(.3,.6,v));c=mix(c,k3,smoothstep(.58,.92,v));return mix(c,vec3(1.),smoothstep(.95,1.25,v));}
float studio(vec3 r){float y=-r.y,a=r.x/(abs(r.z)+.55);float turn_=t*.22;
  float v=.10+.34*smoothstep(-1.,-.05,y);v=mix(v,.05,smoothstep(-.02,.05,y)*smoothstep(.34,.06,y)); // the dark line of the horizon
  v+=.42*smoothstep(.12,.45,y);
  v+=1.05*smoothstep(.10,.0,abs(y-.62-.05*sin(turn_*2.)))*smoothstep(1.5,.2,abs(a-.25*sin(turn_)));
  v+=.75*smoothstep(.16,.02,abs(a-.95*sin(turn_*1.7)))*smoothstep(-.25,.35,y);
  v+=.55*smoothstep(.09,.0,abs(y+.42))*smoothstep(1.2,.1,abs(a+.4*cos(turn_*1.3)));
  return v;}
void main(){vec2 p=vec2(gl_FragCoord.x,V.y-gl_FragCoord.y)/V.x;float e=1.2;float f=field(p);
  vec2 g=vec2(field(p+vec2(e,0))-field(p-vec2(e,0)),field(p+vec2(0,e))-field(p-vec2(0,e)))/(2.*e);
  vec4 c=vec4(0);
  // the dark lacquer inside the frame, with a soft light and the gold mirrored in it
  vec2 pp=p;float d=box(pp-vec2(500,300),half_(),mix(20.,64.,clamp(open,0.,1.)));float inside=smoothstep(.8,-.8,d)*smoothstep(.02,.12,open);
  if(inside>0.){vec2 u=(pp-vec2(500,300))/vec2(452,226);vec3 k=cd*(.62+.5*smoothstep(1.1,-1.,u.y));k+=cp*.05*smoothstep(1.2,.0,length(u*vec2(.8,1.2)));k+=mix(cp,vec3(1),.5)*.055*smoothstep(.22,.0,abs(u.x*.8+u.y*.45-.75*sin(t*.33)))*smoothstep(1.,-.6,u.y);
    float base=ta.y+70.*ta.z+ta.w+7.;vec2 mp=vec2(pp.x+1.5*sin(pp.y*.18+t*1.6),2.*base-pp.y);if(pp.y>base){float mf=mix(ta.w*ta.w-num(A,ta,za,mp).x,tb.w*tb.w-num(B,tb,zb,mp).x,pick);mf=mix(-900.,mf,smoothstep(.6,1.,m));k+=cp*.20*smoothstep(-160.,260.,mf)*exp(-(pp.y-base)*.03);}
    float glow=exp(min(f,0.)/2600.);k+=cp*glow*.15;c=vec4(k,1.)*inside*(.97);}
  float gl=length(g)+1e-3,edge=clamp(f/gl*V.x+.5,0.,1.);
  if(f>-200.&&edge>0.){float z=sqrt(max(f,0.));vec3 n=normalize(vec3(-g*.5,z*.92+.6));n.xy+=.05*(vec2(noise(p*.035+t*.35),noise(p*.035+40.-t*.3))-.5);n=normalize(n);
    vec3 r=reflect(vec3(0,0,-1),n);r.x+=(p.x-500.)*.00042;r.y+=(p.y-300.)*.0006;float v=studio(r);vec3 k=ramp(v);float fr=pow(1.-max(n.z,0.),3.);k=mix(k,k*.55+cp*.12,fr*.7);k+=vec3(1.,.95,.8)*pow(max(dot(n,normalize(vec3(-.45,-.62,.64))),0.),70.)*.9;
    c=mix(c,vec4(k,1.),edge);}
  o=c;}
`;
// Dancing peacock: the bird looks up from behind an enamel plate, opens its fan, and the amount is inlaid in gold.
// As with a real one, the loose barbs shiver while the eyes on the feathers stay still.
const PLUMES = [[17, 452, 62, 2], [17, 470, 47, 0], [16, 404, 43, 0], [15, 340, 39, 0], [14, 280, 35, 0], [12, 222, 31, 0], [13, 172, 25, 1], [11, 136, 23, 1], [9, 102, 21, 1]].flatMap(([n, len, wide, kind], row) => Array.from({length: n}, (_, i) => ({g: (i / (n - 1) * 2 - 1) * (kind === 2 ? .9 : kind === 1 ? .9 : row % 2 ? 1 : .97), len: len + 10 * any(i + row * 31), wide, kind, row, seed: any(i * 3 + row * 17)})).sort((a, b) => Math.abs(b.g) - Math.abs(a.g)));
const plumes = new Float32Array(PLUMES.length * 12);
SHOW.mayur = {size: [1000, 920], rest: 3.4, swap: 1.8, turn: .7, words: [64, 76], number: (w, bare) => { const k = Math.min(bare ? .96 : .8, 740 / w); return [500, bare ? 776 : 742, k, Math.max(6.4, 8.8 * k / .8)]; }, draw(G, u, s) {
  const t = s.t, o = Math.max(0, s.out), sw = s.sw, plate = ease.out(span(t, 0, .6)) * (1 - ease.io(span(o, .68, 1.24)));
  const rise = ease.out(span(t, .3, .95)) * (1 - ease.io(span(o, .5, .95))), bow = sw >= 0 ? Math.sin(Math.PI * span(sw, .05, 1.15)) : 0, nod = Math.sin(Math.PI * span(t, 1.75, 2.35)) * .5, shake = Math.max(bow, sw >= 0 ? 1 - span(sw, 1.2, 1.8) : 0, span(t, .7, 1.2) * (1 - span(t, 1.8, 2.6)), Math.max(0, Math.sin(t * 1.15 - 1.2)) ** 6 * .8);
  const sweep = ((t - .9) % 4.2) / 1.5 * 4.4 - 2.2;
  PLUMES.forEach((f, i) => { const late = Math.abs(f.g) * .2 + (f.kind === 2 ? .09 : f.row * .02); let open = ease.back(span(t, .62 + late, 1.42 + late)) * (1 - ease.io(span(o, (f.kind === 2 ? 0 : .06) + (.2 - Math.abs(f.g) * .2), .56 + (.2 - Math.abs(f.g) * .2)))); if (sw >= 0) open *= 1 - .8 * ease.io(span(sw, .02, .5)) * (1 - ease.back(span(sw, .62 + late, 1.35 + late)));
    const a = f.g * 1.66 * open + Math.sin(t * .8 + f.g * 2.2) * .018 + Math.sin(t * 46 + f.seed * 6) * .0035 * shake, up = ease.out(span(t, .42, 1)) * (1 - ease.io(span(o, .5, .95)));
    plumes.set([500, 612 + 24 * (1 - up), a, f.len * (1 + .2 * Math.cos(a) ** 2) * (.55 + .45 * up) * up, f.wide * (.5 + .5 * Math.min(1, open + .3)), f.kind, f.row, f.seed, shake, Math.exp(-((a - sweep) ** 2) * 5), f.g, open], i * 12); });
  if (rise > .01) G.copies("plume", PLUMEV, COMMON + PLUME, u, plumes, PLUMES.length);
  const hx = 516 + 9 * Math.sin(t * .9) + 26 * bow, hy = 296 + 6 * Math.sin(t * 1.35) + 520 * (1 - rise) + 74 * bow + 16 * nod, P = [[486, 720], [628, 560 + 40 * bow], [404 - 26 * bow, 436 + 30 * bow], [hx, hy]].map(p => [p[0], Math.max(p[1], p[1] + (1 - rise) * 260)]), neck = [];
  for (let i = 0; i < 14; i++) { const k = i / 13, m = 1 - k, b = [m * m * m, 3 * m * m * k, 3 * m * k * k, k * k * k]; neck.push(b.reduce((n, v, j) => n + v * P[j][0], 0), b.reduce((n, v, j) => n + v * P[j][1], 0), 23 + 66 * (1 - k) ** 1.5, k); }
  const inlay = sw >= 0 ? sw < .7 ? 1 - ease.io(span(sw, 0, .5)) : ease.io(span(sw, .74, 1.55)) : ease.io(span(t, 1.05, 1.95)) * (1 - ease.io(span(o, 0, .45)));
  G.paint("mayur", MAYUR, {...u, N: neck, plate, inlay, pick: sw >= .7 ? 1 : 0, wink: Math.max(0, 1 - Math.abs((t + 1.2) % 3.7 - .1) / .09), tilt: .16 * bow + .1 * nod + .03 * Math.sin(t * 1.1), crest: Math.sin(t * 2.1) * .035 + Math.sin(t * 40) * .02 * shake});
}};
const PLUMEV = `#version 300 es
in vec2 q; layout(location=1) in vec4 a; layout(location=2) in vec4 b; layout(location=3) in vec4 c; uniform vec2 S; out vec2 l; flat out vec4 fb, fc; flat out vec2 fl;
void main(){float W=b.x*1.45;l=vec2(q.x*W,(q.y*.5+.5)*(a.w+14.));float s=sin(a.z),o=cos(a.z);vec2 p=a.xy+vec2(l.x*o+l.y*s,l.x*s-l.y*o);fb=b;fc=c;fl=vec2(a.w,a.z);gl_Position=vec4(p.x/S.x*2.-1.,1.-p.y/S.y*2.,0,1);}`;
const PLUME = `in vec2 l; flat in vec4 fb, fc; flat in vec2 fl; out vec4 o;
void main(){float L=fl.x,W=fb.x,x=l.x,y=l.y,side=abs(x),k=fb.y,row=fb.z,seed=fb.w,shake=fc.x,hot=fc.y,th=fl.y;
  float ir=.42*sin(th*2.6+t*.55+row*.7);vec3 green=hue(cm,-1.05+ir*.7)*1.12+cp*.10,gold=mix(cp,hue(cp,-.35),.35+ir*.5);vec4 c=vec4(0);
  if(k>1.5){float v=y/L,w=W*sqrt(max(0.,sin(3.1416*min(pow(v,1.25),1.))))*1.1;float a=smoothstep(w,w-5.,side)*step(.02,v);float st=.7+.3*sin((y-side*1.2)*1.1+seed*9.);c=vec4((cd*(.35+.5*v)+green*.16*st*v),1.)*a*.97;o=c*smoothstep(.12,.62,fc.w);return;}
  if(k>.5){float d=y>L-W?length(vec2(x,(y-L+W)*.92))-W:side-W*(.55+.45*y/L);float a=smoothstep(.8,-.8,d);float st=.75+.25*sin((y-side*.9)*1.5+seed*8.);vec3 g=mix(cd*.8+green*.12,green*.95,smoothstep(-W*.95,-2.,d));g=mix(g,gold*1.15,smoothstep(-5.5,-3.,d)*.85);g*=st*(.75+.6*hot);c=vec4(g,1.)*a;c.rgb*=1.-.55*smoothstep(L*.75,L*.3,y);o=c;return;}
  // loose barbs on both sides of the stem
  float jig=side*.05*shake*sin(t*61.+y*.31+seed*40.),s=y-side*1.3+jig,q=s/4.3+1.4*noise(vec2(s*.16,seed*90.)),id=floor(q),r1=h1(id+seed*331.+step(0.,x)*57.);
  float env=mix(6.,W*.92,smoothstep(.12,.8,s/L))*(.62+.55*r1),strand=smoothstep(.52,.18,abs(fract(q)-.5)),a=strand*smoothstep(env,env*.6,side)*smoothstep(0.,40.,s)*(1.-smoothstep(L-W*1.2,L-W*.7,y));
  vec3 bc=mix(green*.62,gold*.80,.16+.45*r1*smoothstep(.2,1.,side/max(env,1.)))*(.45+.62*y/L);c=vec4(bc,1.)*a;
  float stem=smoothstep(2.3,.9,side)*step(y,L-W);c=mix(c,vec4(mix(cl,gold,.55)*.8,1.),stem);
  // the eye
  vec2 e=vec2(x,y-(L-W));float E=W*.74,Rp=length(e*vec2(1.,e.y>0.?.95:.78)),R=Rp/E,an=atan(e.x,e.y),aw=an+.06*sin(Rp*.16+seed*9.)+.035*shake*sin(t*57.+Rp*.2),f=smoothstep(.25,.75,.5+.5*sin(aw*40.+4.*noise(vec2(an*5.+seed*20.,seed))));
  float far=W*(.96+.36*noise(vec2(floor(aw*6.4)*1.7,seed*50.+3.))),fr=smoothstep(far,far-W*.24,Rp)*(.35+.65*f)*smoothstep(-L,-L*.02,e.y+W*.2*0.);vec3 fc_=mix(green*.95,gold*.95,.25+.55*smoothstep(E,far,Rp))*(.62+.5*f)*(.85+.5*hot);c=mix(c,vec4(fc_,1.),fr*smoothstep(E*.7,E*.95,Rp));
  float in_=smoothstep(1.03,.97,R);
  if(in_>0.){float streak=.8+.2*sin(an*74.+seed*30.),sh=.5*sin(th*3.+t*.8+R*3.);vec3 copper=mix(cp*.52,hue(cp,-.55)*.62,.5+.5*sin(th*2.+t*.6))*(.62+.55*R)*(.82+.25*streak);vec3 g=green*(.9+.4*f);g=mix(g,copper*.75,smoothstep(.985,.95,R));g=mix(g,mix(green,cp,.35)*1.25*streak,smoothstep(.925,.895,R));g=mix(g,copper,smoothstep(.83,.79,R));
    vec2 z=e/E;float R2=length((z-vec2(0,.03))*vec2(1.,1.06));g=mix(g,hue(cm,-.5+sh)*1.55+.05,smoothstep(.60,.55,R2));
    float notch=.36*(1.-.42*exp(-pow((3.1416-abs(an))/.42,2.)));g=mix(g,mix(cd,hue(cm,.75),.45)*.85,smoothstep(notch+.03,notch-.01,length((z-vec2(0,.06))*vec2(1.,1.05))));
    g*=.80+.55*hot;g+=cl*.30*hot*smoothstep(.6,.1,length(z-vec2(-.18,.24)));
    c.rgb*=1.-.45*smoothstep(1.35,1.,R);c=mix(c,vec4(g,1.),in_);}
  c.rgb*=mix(.70,1.04,smoothstep(1.,5.,row))*(1.+.10*sin(th*2.));o=c;}`;
const MAYUR = `uniform vec4 N[14]; uniform float plate, inlay, pick, wink, tilt, crest; out vec4 o;
vec3 metal(float v){vec3 c=mix(cp*vec3(.34,.22,.14),cp*vec3(.86,.72,.58),smoothstep(0.,.45,v));c=mix(c,mix(cp,vec3(1.,.97,.88),.75),smoothstep(.45,1.,v));return c;}
void over(inout vec4 c,vec3 k,float a){c=mix(c,vec4(k,1.),a);}
void main(){vec2 p=vec2(gl_FragCoord.x,V.y-gl_FragCoord.y)/V.x;vec4 c=vec4(0);
  vec2 H=N[13].xy;
  if(abs(p.x-500.)<150.&&p.y>H.y-130.&&p.y<724.){ // the bird
    float sn=sin(tilt),cs=cos(tilt);vec2 h=p-H;h=vec2(h.x*cs+h.y*sn,h.y*cs-h.x*sn);
    for(int i=0;i<9;i++){float a=(float(i)-4.4)*.185-.16+crest*(1.+.3*float(i));vec2 d=vec2(sin(a),-cos(a)),b=vec2(-6,-20),z=h-b;float len=66.-abs(float(i)-4.)*2.2,u=clamp(dot(z,d),0.,len);over(c,mix(cd,cm,.5),ink(length(z-d*u)-1.25));vec2 y=z-d*(len+5.);float s=dot(y,d),w=dot(y,vec2(-d.y,d.x));float tip=length(vec2(w*(1.5-.5*s/9.),s))-8.6;over(c,mix(hue(cm,-.35)*1.35,cp,.55*smoothstep(3.,-7.,s)),ink(tip));over(c,cd,ink(tip+5.6)*.75);}
    float d=1e4,al=0.,sd=0.,ra=1.;for(int i=0;i<13;i++){vec4 A_=N[i],B_=N[i+1];vec2 v=B_.xy-A_.xy,w=p-A_.xy;float k=clamp(dot(w,v)/dot(v,v),0.,1.),r=mix(A_.z,B_.z,k);vec2 y=w-v*k;float e=length(y)-r;if(e<d){d=e;al=mix(A_.w,B_.w,k);sd=dot(y,normalize(vec2(-v.y,v.x)))/r;ra=r;}}
    float hd=length(h*vec2(.86,1.05)-vec2(2,0))-28.;float body=min(d,hd);float cover=ink(body);
    if(cover>0.){float n=hd<d?clamp(-h.x/34.,-1.,1.):sd;float z=sqrt(max(0.,1.-n*n));vec2 sc=vec2(asin(clamp(sd,-1.,1.))*ra/9.,al*46.);float rw=floor(sc.y);vec2 g=vec2(fract(sc.x+.5*mod(rw,2.))-.5,fract(sc.y));float tile=length(vec2(g.x,g.y-.1)*vec2(1.,.8));float edge=smoothstep(.62,.40,tile);
      vec3 k=hue(cm,-.62*al*al+.7*n+.25*sin(t*.7+al*5.))*(.30+.95*z);k*=mix(1.,.72+.42*edge,smoothstep(.1,.35,z)*step(hd<d?1.:0.,.5));k+=hue(cm,-.8)*.75*pow(max(0.,dot(normalize(vec2(n,z)),normalize(vec2(.62,.6)))),14.)*(.7+.5*edge);k+=cl*.20*pow(max(0.,z*.8+n*.55),40.);
      k*=mix(.42,1.,smoothstep(600.,470.,p.y));over(c,k,cover);}
    vec2 b=h-vec2(27,3);float cv=b.x*b.x*.0042;float bk=max(max(-(b.y-cv+9.*(1.-b.x/36.)),b.y-cv-7.*(1.-b.x/36.)),max(-b.x-6.,b.x-36.));over(c,mix(mix(cd,vec3(.45,.42,.38),.55),cl*.75,smoothstep(3.,-8.,b.y-cv)),ink(bk));over(c,cd*.5,ink(abs(b.y-cv-.5)-.7)*step(-4.,b.x)*step(b.x,30.)*.8);
    float up=length((h-vec2(8,-13))*vec2(.50,1.35)+vec2(0,.010*pow(h.x-8.,2.)))-6.2;over(c,cl,ink(up));float lo=length((h-vec2(8,9))*vec2(.55,1.2)-vec2(0,.013*pow(h.x-8.,2.)))-6.6;over(c,cl,ink(lo));
    float band=length((h-vec2(10,-2))*vec2(.36,1.5))-7.2;over(c,cd*.55,ink(band));vec2 y=h-vec2(8,-2.5);y.y/=max(.08,1.-wink);over(c,mix(cp*.55,cd,.25),ink(length(y)-6.));over(c,vec3(.02),ink(length(y)-4.1));over(c,vec3(1),ink(length(y-vec2(-1.5,-1.7))-1.3)*(1.-wink));}
  // the enamel plate
  float w=446.*plate,hh=mix(9.,166.,smoothstep(.35,1.,plate));vec2 z=p-vec2(500,730);vec2 b=vec2(w,hh);float cr=min(34.,hh*.6);float d=box(z,b,3.);d=smax(d,cr-length(abs(z)-b),7.);
  if(plate>.002){c.rgb*=1.-.55*exp(-max(d,0.)/16.)*step(0.,d);
    if(d<2.){vec2 E=vec2(1.4,0);float dx=smax(box(z+E.xy,b,3.),cr-length(abs(z+E.xy)-b),7.)-smax(box(z-E.xy,b,3.),cr-length(abs(z-E.xy)-b),7.),dy=smax(box(z+E.yx,b,3.),cr-length(abs(z+E.yx)-b),7.)-smax(box(z-E.yx,b,3.),cr-length(abs(z-E.yx)-b),7.);vec2 n=vec2(dx,dy)/2.8;
      vec2 u=z/vec2(446,166);vec3 k=mix(cd*.92+cm*.16,cd*.62,smoothstep(-1.,.9,u.y));
      vec2 sc=vec2(z.x/46.,z.y/23.+t*.0);float rw=floor(sc.y);vec2 g=vec2(fract(sc.x+.5*mod(rw,2.))-.5,fract(sc.y)-1.);float rr=length(g*vec2(1.,.52));k+=hue(cm,-.6+.5*sin(t*.5+z.x*.006))*(.09*smoothstep(.03,.0,abs(rr-.49))+.07*smoothstep(.17,.13,rr)+.03*smoothstep(.36,.0,rr))*smoothstep(.15,1.,length(u*vec2(.95,.8)));
      k+=mix(cm,vec3(1),.35)*.12*smoothstep(.16,.0,abs(u.x+u.y*.25-(mod(t*.42,3.4)-1.7)));
      float rim=smoothstep(-10.5,-9.2,d),pf=(d+5.)/5.;vec2 rn=n*pf;float v=.42-.62*rn.y-.25*rn.x+.45*smoothstep(.12,.0,abs(fract(z.x/900.+z.y/900.-t*.16)-.5));k=mix(k,metal(v),rim);k=mix(k,metal(.55-.4*n.y),smoothstep(1.3,.6,abs(d+18.))*.9);
      vec2 e=vec2(.9,0);vec2 na=num(A,ta,za,p),nb=num(B,tb,zb,p),q=mix(na,nb,pick);float th=mix(ta.w,tb.w,pick),dist=sqrt(max(q.x,0.)),on=smoothstep(inlay*1.03,inlay*1.03-.012,q.y+.0001);
      float gx=mix(num(A,ta,za,p+e.xy).x-num(A,ta,za,p-e.xy).x,num(B,tb,zb,p+e.xy).x-num(B,tb,zb,p-e.xy).x,pick),gy=mix(num(A,ta,za,p+e.yx).x-num(A,ta,za,p-e.yx).x,num(B,tb,zb,p+e.yx).x-num(B,tb,zb,p-e.yx).x,pick);vec2 gn=vec2(gx,gy)/(3.6*th);
      k*=1.-.5*on*smoothstep(th+9.,th,dist);float gv=.60-.50*gn.y-.22*gn.x+.34*smoothstep(.055,.0,abs(fract(p.x/900.+p.y/1500.-t*.2)-.5));k=mix(k,metal(gv),ink(dist-th)*on);k+=cp*.10*on*exp(-max(dist-th,0.)/11.);
      float head=exp(-pow((q.y-inlay)*60.,2.))*step(.001,inlay)*step(inlay,.999);k+=cl*1.2*head*exp(-dist/7.);
      over(c,k,ink(d));}}
  o=c;}
`;
// Fireworks: a rocket bursts, its light opens a night sky over a palace, and a sparkler writes the amount.
const sparks = new Float32Array(2600 * 12); let sparkN = 0;
const spark = (x, y, dx, dy, w, b, c) => { if (sparkN < 2600 && b > .01) sparks.set([x, y, dx, dy, w, b, 0, 0, c[0], c[1], c[2], 1], sparkN++ * 12); };
const turned = (c, a) => { const k = .57735, s = Math.sin(a), o = Math.cos(a), d = (c[0] + c[1] + c[2]) * k * k * (1 - o), x = [k * (c[2] - c[1]), k * (c[0] - c[2]), k * (c[1] - c[0])]; return c.map((v, i) => Math.max(0, v * o + x[i] * s + d)); };
const lit = (c, k = .35) => { const m = Math.max(...c, .01); return c.map(v => v / m * (1 - k) + k); };
// kind 0: round, 1: two rings, 2: golden willow, 3: crackling
function burst(age, x, y, size, n, c, c2, kind, seed) {
  const life = kind === 2 ? 2.3 : 1.6; if (age < 0 || age > life) return 0; const drag = kind === 2 ? 1.7 : 2.6, fall = kind === 2 ? 95 : 62, at = a => [(1 - Math.exp(-drag * a)) / (1 - Math.exp(-drag * 1.2)), fall * a * a];
  const [r1, g1] = at(age), back = Math.max(0, age - (kind === 2 ? .34 : .13)), [r0, g0] = at(back), fade = (1 - age / life) ** 1.4;
  for (let i = 0; i < n; i++) { const z = 1 - 2 * (i + .5) / n, a = i * 2.39996 + seed, f = Math.sqrt(1 - z * z), k = kind === 1 ? (i % 2 ? .55 : 1) : .86 + .28 * any(i + seed * 7), vx = Math.cos(a) * (kind === 1 ? 1 : f) * k * size, vy = Math.sin(a) * (kind === 1 ? .92 : f) * k * size;
    let b = fade * (.75 + .6 * any(i * 5 + seed)); if (age > life * .45) b *= .35 + .9 * any(Math.floor(age * 22) * 3.1 + i); if (kind === 3 && age > .55) b *= any(Math.floor(age * 30) + i * 7.7) > .6 ? 2.6 : .1;
    const X = x + vx * r1, Y = y + vy * r1 + g1; spark(X, Y, x + vx * r0 - X, y + vy * r0 + g0 - Y, kind === 2 ? 1.9 : 2.5, b, kind === 1 && i % 2 ? c2 : age < .16 ? c.map(v => v * .4 + .6) : c); }
  return Math.exp(-age * 3.2) * Math.min(1, age * 30);
}
const PLACES = [[150, 170, 165], [850, 160, 175], [905, 395, 125], [95, 400, 120], [250, 96, 135], [765, 92, 140]];
SHOW.aatish = {size: [1000, 720], rest: 3.55, swap: 1.75, turn: .6, words: [72, 78], number: (w, bare) => { const k = Math.min(1.16, 750 / w); return [500, bare ? 342 : 318, k, Math.max(5, 6.4 * k)]; }, draw(G, u, s, f, k) {
  const t = s.t, o = Math.max(0, s.out), sw = s.sw, [cm, cp, , cl] = s.col, tones = [lit(cp, .2), lit(cm, .25), lit(turned(cm, .55), .25), lit(turned(cm, -.6), .25), lit(cl, .5)], L = [], C = [], flash = (x, y, b, c) => { if (b > .01 && L.length < 24) { L.push(x, y, 0, 0); C.push(c[0], c[1], c[2], b); } };
  u.hush = sw >= 0 ? Math.max(1 - span(sw, 0, .3), span(sw, .5, .8)) : span(t, .8, 1.25) * (1 - span(o, 0, .25)); sparkN = 0; const rocket = (a, x, y0, y1) => { if (a <= 0 || a >= 1) return; const e = 1 - (1 - a) ** 1.7, y = y0 + (y1 - y0) * e; spark(x, y, 0, 90 * (1 - a) + 20, 8, 2.2, [1, .95, .8]); for (let i = 0; i < 90; i++) { const g = i / 90, yy = y + g * 300 * (1.15 - a), q = any(i * 3 + Math.floor(t * 40)); spark(x + (q - .5) * 46 * g + Math.sin(yy * .05) * 3, yy, 0, 14, 2.4, (1 - g) * 1.9 * any(i + Math.floor(t * 50)), i % 3 ? tones[0] : tones[4]); } };
  rocket(span(t, 0, .5), 500, 760, 318); flash(500, 318, burst(t - .5, 500, 318, 400, 230, tones[0], tones[4], 0, 1) * 1.6, tones[0]); burst(t - .56, 500, 318, 250, 90, tones[1], tones[4], 0, 4);
  if (sw >= 0) { rocket(span(sw, .05, .6), 500, 640, 318); flash(500, 318, burst(sw - .6, 500, 318, 380, 170, tones[1], tones[0], 0, 7), tones[1]); }
  for (let n = Math.max(0, Math.floor((t - 1.35 - 2.4) / .8)); n <= (t - 1.35) / .8; n++) { if (s.out >= 0 && 1.35 + n * .8 > t - o) continue; const [x, y, r] = PLACES[(n * 5 + Math.floor(n / 6)) % 6], c = tones[n % 4], T = t - 1.35 - n * .8, X = x + 40 * (any(n + 3) - .5), Y = y + 36 * (any(n + 8) - .5); flash(X, Y, burst(T, X, Y, r, 84, c, tones[(n + 1) % 5], n % 4 === 1 ? 2 : n % 4 === 2 ? 1 : n % 4 === 3 ? 3 : 0, n), c); }
  if (s.out >= 0) for (let i = 0; i < 4; i++) { const [x, y, r] = PLACES[i], T = o - .05 - i * .1; flash(x, y, burst(T, x, y, r * 1.15, 80, tones[i], tones[4], i % 2 ? 0 : 2, i + 20), tones[i]); }
  const sky = ease.out(span(t, .5, 1.15)) * (1 - ease.io(span(o, .62, 1.12))), lamps = span(t, .85, 1.7); while (L.length < 24) { L.push(0, 0, 0, 0); C.push(0, 0, 0, 0); }
  const iris = sky * 640; G.paint("night", NIGHT, {...u, L, C, iris, lamps, P: G.tex("palace", palace)});
  G.copies("spark", SPARKV, SPARK, u, sparks, sparkN, true); sparkN = 0;
  let done = sw >= 0 ? sw < .6 ? 1 : ease.io(span(sw, .66, 1.6)) : ease.io(span(t, .85, 1.95)), burn = sw >= 0 && sw < .6 ? 1 - span(sw, 0, .22) : s.out >= 0 ? 1 - span(o, .02, .24) : 1;
  const [from, to] = sw >= 0 ? [sw - .66, .94] : [t - .85, 1.1], P = f.path, at = g => P[Math.min(P.length - 1, Math.max(0, Math.floor(g * P.length)))], place = q => [k[0] + q[0] * k[2], k[1] + q[1] * k[2]];
  if (from > 0 && from < to + .7) for (let i = 0; i < 300; i++) { const e = i / 300 * to, a = from - e; if (a < 0 || a > .62) continue; const [x, y] = place(at(ease.io(e / to))), h = any(i * 7.3) * 6.283, v = 60 + 210 * any(i * 3.1), g = 1 - Math.exp(-3 * a), X = x + Math.cos(h) * v * g / 2, Y = y + Math.sin(h) * v * g / 2 + 210 * a * a; spark(X, Y, -Math.cos(h) * 13 * (1 - a), -Math.sin(h) * 13 * (1 - a) - 60 * a * .12, 1.5, (1 - a / .62) * 1.8, i % 3 ? tones[0] : tones[4]); }
  if (from > 0 && from < to) { const [x, y] = place(at(done)); for (let i = 0; i < 26; i++) { const h = any(i + Math.floor(t * 60) * 1.7) * 6.283, r = 14 + 44 * any(i * 2.2 + Math.floor(t * 60)); spark(x + Math.cos(h) * r, y + Math.sin(h) * r, -Math.cos(h) * r * .7, -Math.sin(h) * r * .7, 1.4, 1.5, tones[4]); } spark(x, y, 0, .1, 20, 1.6, tones[4]); }
  if (done >= 1 && burn === 1) for (let i = 0; i < 46; i++) { const T = t * 1.15 + any(i) * 9, n = Math.floor(T), a = T - n; const [x, y] = place(at(any(n * 13.7 + i * 5.1))); spark(x + (any(n + i * 3) - .5) * 30 * a, y + 46 * a * a, 0, -5 * a - 1, 1.5, (1 - a) * 1.5 * (.5 + any(i + Math.floor(t * 24))), i % 2 ? tones[0] : tones[4]); }
  const dead = sw >= 0 && sw < 1.1 ? sw : s.out >= 0 ? o : -1; if (dead > 0) { const old = sw >= 0 ? write(s.now) : f, z = sw >= 0 ? SHOW.aatish.number(old.w - 120, s.bare) : k; for (let i = 0; i < 520; i++) { const q = old.path[Math.floor(i / 520 * old.path.length)], a = dead - .02 - .1 * any(i), l = .6 + .5 * any(i * 2.7); if (a < 0 || a > l) continue; const h = any(i * 9.1) * 6.283, v = 130 * any(i * 4.4), g = 1 - Math.exp(-2.6 * a), X = z[0] + q[0] * z[2] + Math.cos(h) * v * g, Y = z[1] + q[1] * z[2] + Math.sin(h) * v * g * .7 + 330 * a * a; spark(X, Y, -Math.cos(h) * 6, -5 - 34 * a, 1.8, (1 - a / l) * 1.7, i % 4 ? tones[0] : tones[4]); } }
  if (s.out > .95) spark(500, 318, 0, .1, 26 * (1 - span(o, .95, 1.35)) + .1, 1.8 * (1 - span(o, 1, 1.35)), tones[4]);
  G.paint("script", SCRIPT, {...u, done, burn, iris, pick: sw >= .6 ? 1 : 0}); G.copies("spark", SPARKV, SPARK, u, sparks, sparkN, true);
}};
function palace() { // red: walls, green: windows, blue: strings of lamps
  const c = document.createElement("canvas"); c.width = 1840; c.height = 320; const g = c.getContext("2d"), wall = [], win = []; g.fillStyle = "#000"; g.fillRect(0, 0, 1840, 320); g.scale(2, 2); const Y = 160;
  const add = (l, f) => { const p = new Path2D(); f(p); l.push(p); }, block = (x, w, h) => add(wall, p => p.rect(x - w / 2, Y - h, w, h));
  const dome = (x, y, r) => add(wall, p => { p.moveTo(x - r * .82, y); p.bezierCurveTo(x - r * 1.35, y - r * .7, x - r * .55, y - r * 1.25, x, y - r * 1.75); p.bezierCurveTo(x + r * .55, y - r * 1.25, x + r * 1.35, y - r * .7, x + r * .82, y); p.closePath(); p.rect(x - .8, y - r * 2.35, 1.6, r * .7); p.moveTo(x + 2, y - r * 2); p.arc(x, y - r * 2, 2, 0, 7); });
  const arch = (x, y, w, h) => add(win, p => { p.moveTo(x - w / 2, y); p.lineTo(x - w / 2, y - h * .55); p.quadraticCurveTo(x - w / 2, y - h * .85, x, y - h); p.quadraticCurveTo(x + w / 2, y - h * .85, x + w / 2, y - h * .55); p.lineTo(x + w / 2, y); p.closePath(); });
  const kiosk = (x, h, r) => { block(x - r * .62, 2.4, h + r * 1.1); block(x + r * .62, 2.4, h + r * 1.1); add(wall, p => p.rect(x - r, Y - h - r * 1.1 - 2.5, r * 2, 3)); dome(x, Y - h - r * 1.1 - 2, r * .82); };
  block(460, 900, 30); for (const m of [-1, 1]) { block(460 + m * 130, 150, 46); block(460 + m * 236, 44, 74); dome(460 + m * 236, Y - 74, 19); block(460 + m * 330, 130, 38); block(460 + m * 420, 36, 58); dome(460 + m * 420, Y - 58, 14); for (const x of [84, 128, 172]) kiosk(460 + m * x, 46, 9); for (const x of [290, 330, 370]) kiosk(460 + m * x, 38, 7); for (let i = 0; i < 8; i++) arch(460 + m * (66 + i * 18.2), Y - 8, 10, 25); for (let i = 0; i < 7; i++) arch(460 + m * (276 + i * 18), Y - 6, 9, 20); arch(460 + m * 236, Y - 10, 20, 30); arch(460 + m * 236, Y - 50, 9, 15); arch(460 + m * 420, Y - 8, 15, 26); arch(460 + m * 420, Y - 40, 7, 11); }
  block(460, 104, 66); block(460, 58, 76); dome(460, Y - 76, 27); for (const m of [-1, 1]) kiosk(460 + m * 42, 66, 8); arch(460, Y - 8, 34, 46); for (const m of [-1, 1]) { arch(460 + m * 33, Y - 8, 15, 32); arch(460 + m * 33, Y - 45, 9, 15); } arch(460, Y - 57, 10, 14);
  g.fillStyle = "#f00"; for (const p of wall) g.fill(p); g.globalCompositeOperation = "lighter"; g.fillStyle = "#0f0"; for (const p of win) g.fill(p); g.strokeStyle = g.shadowColor = "#00f"; g.lineCap = "round"; g.lineWidth = 1.5; g.setLineDash([0, 4.6]); for (const b of [0, 9]) { g.shadowBlur = b; for (const p of wall) g.stroke(p); g.setLineDash([0, 4.6]); } return c;
}
const WORDS = `float words(vec2 p){return (smoothstep(52.,72.,p.y)*smoothstep(210.,190.,p.y)+smoothstep(396.,410.,p.y)*smoothstep(506.,490.,p.y))*smoothstep(440.,385.,abs(p.x-500.));}`; // where the words are: what flies behind them is dimmed
const SPARKV = `#version 300 es
in vec2 q; layout(location=1) in vec4 a; layout(location=2) in vec4 b; layout(location=3) in vec4 c; uniform vec2 S; out vec2 l, at; flat out vec3 k; flat out vec2 z;
void main(){float n=length(a.zw),w=b.x*3.2;vec2 d=n>.2?a.zw/n:vec2(0,1),s=vec2(-d.y,d.x);l=vec2(q.x*w,mix(-w,n+w,q.y*.5+.5));vec2 p=a.xy+s*l.x+d*l.y;k=c.rgb*b.y;at=p;z=vec2(n,b.x);gl_Position=vec4(p.x/S.x*2.-1.,1.-p.y/S.y*2.,0,1);}`;
const SPARK = `#version 300 es
precision highp float; in vec2 l, at; flat in vec3 k; flat in vec2 z; uniform float hush; out vec4 o;
${WORDS}
void main(){float y=clamp(l.y,0.,z.x),d=length(vec2(l.x,l.y-y))/z.y,tail=1.-.85*y/max(z.x,1.);float g=(exp(-d*d*2.2)+.10*exp(-d*.9)*smoothstep(3.2,1.6,d))*tail;vec3 c=k*g+vec3(1.)*max(0.,g*max(k.r,max(k.g,k.b))-.75)*.8;c=min(c,1.)*(1.-.92*hush*words(at));o=vec4(c,max(c.r,max(c.g,c.b)));}`;
const NIGHT = `${WORDS}
uniform float hush; uniform vec4 L[6], C[6]; uniform float iris, lamps; uniform sampler2D P; out vec4 o;
vec3 town(vec2 p,float soft){vec2 u=vec2((p.x-40.)/920.,(p.y-468.)/160.);if(u.y<0.||u.y>1.)return vec3(0);return texture(P,u).rgb;}
void main(){vec2 p=vec2(gl_FragCoord.x,V.y-gl_FragCoord.y)/V.x,m=p-vec2(500,360);float d=box(m,vec2(460,314),48.),r=length(p-vec2(500,318)),in_=ink(d)*smoothstep(iris,iris-14.,r+10.*noise(p*.03+t));if(iris<1.||in_<=0.){o=vec4(0);return;}
  float v=clamp((p.y-46.)/582.,0.,1.);vec3 k=mix(cd*.62,mix(cd,cm,.36),pow(v,2.1));vec3 li=vec3(0);float calm=1.-.62*smoothstep(1.,.55,length((p-vec2(500,300))/vec2(430,250)));for(int i=0;i<6;i++)li+=C[i].rgb*C[i].w*(.55*exp(-length(p-L[i].xy)/85.)+.22*exp(-length(p-L[i].xy)/260.));
  vec2 g=p/19.;vec2 id=floor(g);float h=h2(id);if(h>.84){vec2 q=fract(g)-.5-.55*(vec2(h2(id+3.),h2(id+7.))-.5);k+=cl*(.35+.65*pow(.5+.5*sin(t*(1.+3.*h2(id+9.))+h*60.),2.))*exp(-dot(q,q)*190.)*(1.-v*.8)*(1.-.9*hush*words(p));}
  float sm=fbm(p*vec2(.006,.009)+vec2(t*.035,-t*.02));k+=li*(.32+1.1*sm*sm)*calm*(1.-.5*hush*words(p));k+=mix(cd,cm,.5)*.16*sm*v;
  float water=smoothstep(627.,629.,p.y);vec2 q=p;if(p.y>628.){float y=p.y-628.;q=vec2(p.x+(1.2+y*.13)*sin(y*.75-t*2.6+p.x*.02)+2.*sin(p.x*.05+t),628.-y*2.6);k=mix(cd*.55,mix(cd,cm,.3),exp(-y*.05))+li*.55*(.5+.5*sin(y*1.4+sin(p.x*.06+t)*2.-t*3.));}
  vec3 T=town(q,0.);float on=smoothstep(0.,.10,lamps*1.12-abs(p.x-500.)/460.),dim=mix(1.,.62,water);vec3 wall=cd*.34+mix(cd,cm,.5)*.22*smoothstep(500.,628.,q.y)+li*.16+cp*.10*on;k=mix(k,wall,T.r*mix(1.,.75,water));
  float tw=.8+.2*sin(t*5.+floor(p.x/4.6)*1.9);k+=T.g*on*dim*mix(cp,vec3(1.,.8,.5),.25)*.72*(.75+.25*h2(floor(vec2(p.x/18.,1.))));k+=T.b*on*dim*tw*mix(cp,cl,.45)*1.05;k+=cp*.10*on*exp(-abs(p.y-606.)/46.)*(1.-water);
  k=mix(k,mix(cp,cl,.3)*.95,smoothstep(1.4,.5,abs(d+2.4))*.75);float ring=smoothstep(26.,0.,abs(iris-r-6.))*step(iris,630.);k+=mix(cp,cl,.5)*ring*.9;o=vec4(min(k,1.),1.)*in_;}`;
const SCRIPT = `uniform float done, burn, iris, pick; out vec4 o;
void main(){vec2 p=vec2(gl_FragCoord.x,V.y-gl_FragCoord.y)/V.x;if(abs(p.y-318.)>190.||burn<=0.){o=vec4(0);return;}vec2 q=pick>.5?num(B,tb,zb,p):num(A,ta,za,p);float w=pick>.5?tb.w:ta.w,d=sqrt(max(q.x,0.)),on=smoothstep(done*1.02,done*1.02-.01,q.y);
  float fl=noise(vec2(q.y*160.,t*9.)),age=clamp((done*1.02-q.y)*9.,0.,1.),ww=w*(.92+.16*fl);float core=ink(d-ww),in2=smoothstep(ww,ww*.25,d);vec3 edge=mix(cp,cl,.12),k=mix(edge,mix(cl,vec3(1),.6),max(in2*.85,1.-age));k*=.94+.12*fl;
  float run=exp(-pow((fract(q.y-t*.22)-.5)*22.,2.));k+=vec3(1)*run*.35*in2;float glow=(.62*exp(-max(d-ww,0.)/8.)+.24*smoothstep(.97,1.,done)*smoothstep(68.,36.,d)*exp(-max(d-ww,0.)/30.))*(.85+.3*fl);vec3 G=mix(cp,cm,.18)*glow;vec4 c=vec4(G,max(G.r,max(G.g,G.b)));c=mix(c,vec4(min(k,1.),1.),core);o=c*on*burn;}`;
for (const k in SHOW) STYLE[k] = `<canvas class="live" aria-hidden="true"></canvas>${P.top}${P.name}${P.amount}${P.message}`;
const LOOKS = {
  design: {gold: "Liquid gold", mayur: "Dancing peacock", aatish: "Fireworks",
    classic: "Classic card", ticker: "News banner", coin: "Gold coin", chat: "Chat", comic: "Comic", neon: "Neon sign", receipt: "Receipt", board: "Railway board", rangoli: "Rangoli", words: "Big words",
    truck: "Painted truck", auto: "Auto rickshaw", postcard: "Postcard", kite: "Kite", arcade: "Arcade game", cassette: "Cassette", news: "Newspaper", mini: "Small bar",
    soundbox: "Payment speaker", shagun: "Shagun envelope", matchbox: "Matchbox", poster: "Film poster", warli: "Warli art", chaiglass: "Glass of chai", samosa: "Samosa", led: "LED sign", diya: "Diya", holi: "Holi colours", eid: "Eid moon", xmas: "Christmas tree", cake: "Birthday cake", pumpkin: "Pumpkin", ghost: "Ghost", scroll: "Quest scroll", battle: "Game battle", cyber: "Cyberpunk", card: "Trading card", jersey: "Cricket jersey", score: "Scoreboard", tv: "Old TV", window: "Old computer", vinyl: "Vinyl record", clapper: "Clapperboard", boarding: "Boarding pass", chalk: "Chalkboard", terminal: "Terminal", cat: "Cat", sakura: "Cherry blossom", planet: "Planet", balloon: "Hot-air balloon", glass: "Glass", line: "Thin lines", highway: "Highway sign", heart: "Heart"},
  theme: {original: "Original", green: "Green", marigold: "Marigold", pink: "Pink", blue: "Blue", purple: "Purple", red: "Red", peacock: "Peacock", chai: "Chai", lime: "Lime", gold: "Gold", black: "Black", tricolour: "Tricolour"},
  animation: {own: "Built-in", drop: "Drop", pop: "Pop", flip: "Flip", swing: "Swing", spin: "Spin", coins: "Coin rain"}};
// The size of each template on the stream. A longer message is made smaller, so the box never changes for a template.
const BOX = {gold: [1000, 640], mayur: [1000, 920], aatish: [1000, 720],
  classic: [680, 366], ticker: [1000, 234], coin: [640, 610], chat: [740, 380], comic: [840, 590], neon: [800, 584], receipt: [680, 545], board: [860, 460], rangoli: [660, 720], words: [880, 560],
  truck: [880, 536], auto: [700, 512], postcard: [880, 472], kite: [660, 692], arcade: [860, 524], cassette: [820, 532], news: [820, 640], mini: [620, 200],
  soundbox: [826, 552], shagun: [886, 490], matchbox: [846, 513], poster: [686, 694], warli: [906, 563], chaiglass: [706, 697], samosa: [706, 690], led: [906, 565], diya: [786, 688], holi: [906, 632], eid: [726, 739], xmas: [726, 841], cake: [826, 606], pumpkin: [766, 774], ghost: [726, 741], scroll: [846, 547], battle: [906, 533], cyber: [926, 497], card: [586, 630], jersey: [746, 767], score: [906, 509], tv: [906, 654], window: [846, 533], vinyl: [926, 580], clapper: [866, 698], boarding: [946, 404], chalk: [866, 550], terminal: [906, 557], cat: [766, 721], sakura: [906, 450], planet: [866, 683], balloon: [726, 862], glass: [926, 330], line: [1000, 402], highway: [866, 546], heart: [820, 700]};
let look = {theme: "original", design: "classic", animation: "own"}, changed = 0, saved = 0, busy = false, unsaved = false;
for (const s of document.querySelectorAll(".stage")) s.append($("template").content.cloneNode(true));
const letters = t => [...new Intl.Segmenter("hi", {granularity: "grapheme"}).segment(t)].map(x => x.segment);
function split(p, parts, tag) { p.replaceChildren(...parts.flatMap((t, i) => { const b = document.createElement(tag); b.textContent = t; b.style.setProperty("--i", i); return tag === "span" ? [b, " "] : [b]; })); }
function squares(p, text, size, scale, room) { // draws the text very small and shows it enlarged, so any language looks like an old game
  const c = document.createElement("canvas"), g = c.getContext("2d", {willReadFrequently: true}), font = `bold ${size}px Verdana,"Kohinoor Devanagari","Nirmala UI",sans-serif`;
  g.font = font; const m = g.measureText(text), up = Math.ceil(m.actualBoundingBoxAscent) + 1;
  c.width = Math.ceil(m.width) + 2; c.height = up + Math.ceil(m.actualBoundingBoxDescent) + 1;
  g.font = font; g.fillStyle = getComputedStyle(p).color; g.fillText(text, 1, up);
  const d = g.getImageData(0, 0, c.width, c.height); for (let i = 3; i < d.data.length; i += 4) d.data[i] = d.data[i] > 105 ? 255 : 0; g.putImageData(d, 0, 0);
  const by = Math.max(1, Math.min(scale, Math.floor(room / c.width * 2) / 2)); c.style.width = c.width * by + "px"; c.style.height = c.height * by + "px";
  p.replaceChildren(c); p.setAttribute("aria-label", text);
}
// For search: the kinds a template belongs to | other words people may type
const FIND = {gold: "Animated overlays,Simple|liquid molten metal luxury rich premium wedding सोना", mayur: "Animated overlays,India,Nature|mor bird feather dance national मोर", aatish: "Animated overlays,India,Festivals|diwali new year night sparkler palace crackers patakha rocket आतिशबाज़ी पटाखे",
  classic: "Simple|card box plain", ticker: "Screens|breaking tv bottom lower third strip", coin: "Games and sport|gold money rupee spin", chat: "Screens|message bubble phone sms text", comic: "Retro|pow boom cartoon superhero burst", neon: "Retro|light glow night bar tube", receipt: "Paper|bill printer shop total", board: "Retro,India|train station flap split airport", rangoli: "India,Festivals|flower mandala diwali pongal kolam रंगोली", words: "Simple|text bold letters outline",
  truck: "India|horn ok please lorry ट्रक", auto: "India|tuk tuk taxi meter yellow ऑटो", postcard: "Paper|letter mail stamp travel", kite: "India,Festivals,Nature|patang sankranti uttarayan sky पतंग", arcade: "Games and sport,Retro|pixel 8-bit coin", cassette: "Retro|tape music 80s 90s", news: "Paper,Retro|headline press daily", mini: "Simple|pill minimal tiny",
  soundbox: "India,Screens|sound box shop machine", shagun: "India,Festivals,Paper|lifafa wedding gift shaadi शगुन", matchbox: "India,Retro|matches vintage label fire", poster: "India,Retro|movie bollywood cinema hero", warli: "India|tribal folk painting dance", chaiglass: "India,Food|tea cutting drink hot चाय", samosa: "India,Food,Cute|snack street face समोसा", led: "Screens|dots matrix bus display lights",
  diya: "India,Festivals|diwali deepavali lamp light दीया दिवाली", holi: "India,Festivals|colors splash paint होली", eid: "Festivals|ramadan lantern mubarak night ईद", xmas: "Festivals,Nature|winter star santa", cake: "Festivals,Food|candles party anniversary", pumpkin: "Festivals|halloween spooky scary", ghost: "Cute,Festivals|halloween spooky boo", scroll: "Games and sport,Paper|fantasy medieval rpg seal", battle: "Games and sport,Retro|rpg fight hp dialog", cyber: "Games and sport,Screens|glitch future sci-fi",
  card: "Games and sport|collect star rare", jersey: "Games and sport,India|shirt team player blue", score: "Games and sport|cricket stadium floodlight ground", tv: "Retro,Screens|television crt antenna", window: "Retro,Screens|pc 95 error dialog", vinyl: "Retro|music lp disc sleeve", clapper: "Retro|film movie director scene action", boarding: "Paper|flight ticket travel plane airport", chalk: "Food|blackboard cafe menu school", terminal: "Screens|code hacker command",
  cat: "Cute|kitten animal billi", sakura: "Nature|japan anime flower spring sakura", planet: "Nature|space saturn stars galaxy", balloon: "Nature,Cute|sky travel", glass: "Simple,Screens|transparent clear modern minimal", line: "Simple|elegant wedding minimal", highway: "India|road street arrow green", heart: "Cute|love valentine pink"};
const KINDS = ["Animated overlays", "India", "Festivals", "Games and sport", "Retro", "Screens", "Paper", "Food", "Cute", "Nature", "Simple"];
function find(text, kind) { // the templates that have every typed word
  const words = text.toLowerCase().split(/[\s,]+/).filter(Boolean);
  return Object.keys(LOOKS.design).filter(k => { const [kinds, more] = FIND[k].split("|"); return (!kind || kinds.split(",").includes(kind)) && words.every(w => `${LOOKS.design[k]} ${kinds} ${more}`.toLowerCase().split(/[\s,]+/).some(x => x.startsWith(w) || w.length > 3 && w.startsWith(x) && x.length > 3)); });
}
function squeeze(a, show) { for (const [c, high] of [["name", show.words?.[0] ?? 74], ["message", show.words?.[1] ?? 92]]) { const p = a.querySelector("." + c); p.style.fontSize = ""; for (let s = parseFloat(getComputedStyle(p).fontSize); p.scrollHeight > high && s > 18; ) p.style.fontSize = --s + "px"; } }
function fill(stage, e) {
  const a = stage.querySelector(".alert"), q = c => a.querySelector(c);
  const name = e.name || "Customer", amount = "₹" + e.amount.replace(/\.00$/, "");
  a.className = `alert s-${look.design}${e.test ? " test" : ""}${/[\u0900-\u0dff]/.test(name) ? " tall" : ""}${e.message ? "" : " bare"}`; a.dataset.theme = look.theme; a.innerHTML = STYLE[look.design]; // names and messages only go in as text
  a.style.cssText = `--n:${amount.length};--m:${letters(name).length}`;
  q(".top").textContent = e.test ? "TEST. No money received" : {chat: "Payment received", neon: "Payment from", mini: ""}[look.design] ?? "Payment received from";
  q(".name").textContent = name; q(".amount").textContent = amount; q(".message").textContent = e.message;
  if (SHOW[look.design]) { squeeze(a, SHOW[look.design]); live(a, e, look.animation === "none" ? null : look.animation === "own"); }
  if (look.design === "coin") q("textPath").textContent = e.test ? "Test, not real money" : "Payment received";
  if (look.design === "postcard") q("textPath").textContent = e.test ? "TEST, NOT REAL MONEY" : "PAYMENT RECEIVED";
  if (look.design === "auto" || look.design === "score") { q(".amount").innerHTML = [...amount].map(meter).join(""); q(".amount").setAttribute("aria-label", amount); }
  if (look.design === "arcade") { a.classList.contains("tall") ? squares(q(".name"), name, 24, 3.5, 740) : squares(q(".name"), name, 13, 7, 740); squares(q(".amount"), amount, 13, 13, 500); q(".amount").insertAdjacentHTML("afterbegin", coin8); q(".amount").insertAdjacentHTML("beforeend", coin8); }
  if (look.design === "led") for (const c of ["name", "amount"]) { const p = q("." + c), big = c === "amount"; squares(p, big ? amount : name, a.classList.contains("tall") && !big ? 20 : 13, big ? 13 : 7, 770); const k = parseFloat(p.firstChild.style.height) / p.firstChild.height; if (k > 3) p.firstChild.style.webkitMask = `radial-gradient(circle closest-side,#000 86%,#0000) 0 0/${k}px ${k}px`; }
  if (look.design === "chat") q(".face").textContent = letters(name)[0];
  if (look.design === "board") { split(q(".name"), letters(name).map(c => c === " " ? "\u00a0" : c), "b"); split(q(".amount"), letters(amount), "b"); }
  if (look.design === "words" && e.message) split(q(".message"), e.message.split(/\s+/), "span");
  const over = look.design === "ticker" ? q(".message").offsetWidth - q(".run").clientWidth : 0; // a long message scrolls once
  if (over > 0) q(".message").animate([{transform: "none"}, {transform: `translateX(${-over - 10}px)`}], {delay: 2200, duration: Math.min(7000, over * 6), fill: "forwards"});
}
function coins(stage) {
  for (const c of stage.querySelectorAll(".coin")) c.remove();
  if (look.animation === "coins") for (let i = 0; i < 28; i++) {
    const c = document.createElement("i"); c.className = "coin"; c.textContent = "₹"; c.style.left = Math.random() * (stage.clientWidth - 60) + "px";
    c.style.cssText += `;--t:${1.4 + Math.random()}s;--d:${Math.random() * 1.6}s;--fall:${stage.clientHeight}px`; c.onanimationend = () => c.remove(); stage.prepend(c);
  }
}
function enter(stage, e) { // a template arrives
  const move = stage.querySelector(".move"); for (const a of move.getAnimations()) a.cancel();
  move.dataset.d = look.design; fill(stage, e); coins(stage);
  move.className = "move"; move.dataset.animation = look.animation; void move.offsetWidth; move.classList.add("in"); if (look.animation === "own") move.classList.add("own");
}
async function swap(stage, e, fit) { // the next payment is already waiting: the words change and the template stays
  const a = stage.querySelector(".alert"), show = a.live && !a.classList.contains("flat") && SHOW[look.design], words = () => [...stage.querySelectorAll(".top,.name,.amount,.message")], play = (p, k, o) => p.animate(k, {easing: "ease-in-out", ...o});
  if (show) a.live.turn(e);
  await Promise.all(words().map((p, i) => play(p, {opacity: [1, 0], translate: ["0 0", "0 -30px"]}, {duration: 240, delay: i * 40, fill: "forwards"}).finished));
  stage.querySelector(".move").classList.remove("own");
  if (show) { // the picture goes on, only the words are new
    const q = c => a.querySelector(c); a.classList.toggle("tall", /[\u0900-\u0dff]/.test(e.name)); a.classList.toggle("test", !!e.test); a.classList.toggle("bare", !e.message);
    q(".top").textContent = e.test ? "TEST. No money received" : "Payment received from"; q(".name").textContent = e.name || "Customer"; q(".amount").textContent = "₹" + e.amount.replace(/\.00$/, ""); q(".message").textContent = e.message; squeeze(a, show);
    words().forEach((p, i) => p.classList.contains("amount") || p.animate([{opacity: 0, transform: "translateY(18px)", filter: "blur(6px)"}, {}], {duration: 520, delay: show.turn * 1000 - 100 + i * 90, fill: "backwards", easing: "cubic-bezier(.2,.7,.2,1)"})); for (const p of words()) for (const x of p.getAnimations()) if (x.effect.getComputedTiming().fill === "forwards") x.cancel();
    return;
  }
  fill(stage, e); fit(); coins(stage);
  words().forEach((p, i) => play(p, {opacity: [0, 1], translate: ["0 30px", "0 0"]}, {duration: 340, delay: i * 70, fill: "backwards"}));
}
async function leave(stage, speed = 1) { // a template goes out in its own way
  const m = stage.querySelector(".move"); if (!m.classList.contains("in")) return;
  const a = stage.querySelector(".alert"); if (m.dataset.animation === "own") a.live?.leave(speed);
  m.classList.replace("in", "out"); const all = m.getAnimations().filter(a => a.animationName?.startsWith("out-")); for (const a of all) a.playbackRate = speed;
  await Promise.race([Promise.allSettled(all.map(a => a.finished)), wait(1900)]); if (m.classList.contains("out")) { m.classList.remove("out"); a.live?.pause(); }
}
// [/looks]
let turns = 0;
async function preview(change) { // with a new template, the old one leaves first
  const p = $("#preview"), fit = p.querySelector(".fit"), n = ++turns;
  if (change === true) { await leave(p, 2); if (n !== turns) return; }
  fit.style.transform = ""; enter(p, {name: "Rahul", amount: "500", message: "Chai bahut badhiya thi! 😂"});
  fit.style.transform = `scale(${Math.min(1, (p.clientHeight - 24) / fit.offsetHeight, (p.clientWidth - 10) / fit.offsetWidth)})`;
}
function save() { // not while an alert is on the stream, because its box would change under it
  if (busy) { unsaved = true; return; }
  unsaved = false; saved = Date.now();
  get("/local/look", {...look, w: BOX[look.design][0], h: BOX[look.design][1]}).catch(() => { $("#head").textContent = "Not saved"; });
}
function names() { for (const r of document.querySelectorAll("[data-l]")) { const o = LOOKS[r.dataset.l], k = Object.keys(o), v = look[r.dataset.l]; r.querySelector("b,.name").innerHTML = `${o[v]}<small>${r.dataset.l === "design" ? `Search all ${k.length}` : `${k.indexOf(v) + 1} of ${k.length}`}</small>`; } }
function use(l) { for (const k in LOOKS) if (Object.hasOwn(LOOKS[k], l?.[k])) look[k] = l[k]; names(); setTimeout(warm, 50); }
for (const r of document.querySelectorAll("[data-l]")) {
  const k = r.dataset.l, turn = (sign, by, label) => { const b = document.createElement("button"); b.textContent = sign; b.setAttribute("aria-label", label + " " + k); b.onclick = () => {
    const all = Object.keys(LOOKS[k]); look[k] = all[(all.indexOf(look[k]) + by + all.length) % all.length]; changed = Date.now(); names(); preview(k === "design"); save(); }; return b; };
  const mid = document.createElement(k === "design" ? "button" : "b"); if (k === "design") { mid.className = "name"; mid.onclick = () => search(true); }
  r.append(turn("‹", -1, "Previous"), mid, turn("›", 1, "Next"));
}
function search(on) { $("#all").hidden = !on; if (on) { $("#q").value = ""; hits(); $("#q").focus(); } }
function hits() {
  const list = find($("#q").value);
  $("#hits").replaceChildren(...list.map(k => { const b = document.createElement("button"); b.textContent = LOOKS.design[k]; b.classList.toggle("on", k === look.design); b.onclick = () => { look.design = k; changed = Date.now(); names(); search(false); preview(true); save(); }; return b; }));
  if (!list.length) { const p = document.createElement("p"); p.textContent = "No template found. Try India, festival, game or cute."; $("#hits").append(p); }
  $("#hits").scrollTop = 0;
}
$("#q").oninput = hits; $("#q").onkeydown = e => { if (e.key === "Enter") $("#hits button")?.click(); if (e.key === "Escape") search(false); }; $("#back").onclick = () => search(false);
names();
$("#preview").onclick = preview; $("#preview").onkeydown = e => { if (e.key === "Enter" || e.key === " ") preview(); };
function tab(name) {
  for (const o of document.querySelectorAll("[data-tab]")) { o.classList.toggle("on", o.dataset.tab === name); $("#" + o.dataset.tab).hidden = o.dataset.tab !== name; }
  search(false); if (name === "look") preview();
}
let picked = false; // until a page is picked, show the QR code if a phone is needed, otherwise the templates
for (const b of document.querySelectorAll("[data-tab]")) b.onclick = () => { picked = true; tab(b.dataset.tab); };
preview();

async function draw() {
  let here = {}, s = null;
  try { here = await (await get("/local/state")).json(); if (here.look && !unsaved && Date.now() - changed > 3000) { use(here.look); if ([here.look.w, here.look.h].join() !== BOX[look.design].join()) save(); } if (here.connected) s = await (await get("state")).json(); } catch {}
  $("#pair").hidden = !here.qr; $("#paired").hidden = $("#set").hidden = $("#test").hidden = !s;
  const want = here.qr ? "phone" : "look"; if (!picked && here.voice && $("#" + want).hidden) tab(want);
  $("#head").textContent = s ? "Phone connected" : here.known ? "Open UPI Pay" : here.qr ? "Connect your phone" : "Starting";
  $("#pair p").textContent = here.known ? "OBS can't find your phone. Open UPI Pay on it, or scan this code to pair again." : "In UPI Pay, tap Scan OBS code and point the camera here. Use the same Wi-Fi.";
  if (here.qr && $("#qr").dataset.now !== here.qr) { $("#qr").innerHTML = here.qr; $("#qr").dataset.now = here.qr; }
  $("#vstate").textContent = here.note || "Waiting for the voice program.";
  if (s) for (const b of document.querySelectorAll("[data-v]")) { const on = String(s[b.parentNode.dataset.k]) === b.dataset.v; b.classList.toggle("on", on); b.setAttribute("aria-pressed", on); }
}
// Keep the controls fresh while they are in use or the phone is not connected; otherwise leave the phone alone.
let used = 0, next = 0;
addEventListener("mousemove", () => { if (Date.now() - used > 5000) next = 0; used = Date.now(); });
(async () => { for (;;) { if (Date.now() >= next) { await draw(); next = Date.now() + (Date.now() - used < 60000 || $("#paired").hidden ? 1500 : 60000); } await wait(300); } })();
for (const b of document.querySelectorAll("[data-v]")) b.onclick = () => get("set", {name: b.parentNode.dataset.k, value: b.dataset.v}).then(draw, draw);
$("#test").onclick = () => get("voice", {}).catch(() => { $("#head").textContent = "Test failed. Try again"; });
$("#forget").onclick = () => get("/local/forget", {}).then(draw, draw);

// Asks the website for the newest version number, when OBS starts and once a day. Nothing is sent.
const VERSION = "6.5", SITE = "https://hmshukmr.github.io/upi-alerts/";
function strip(text, label, act, fresh = false) {
  $("#update span").textContent = text; $("#update").classList.toggle("new", fresh);
  const b = $("#update button"); b.hidden = !label; b.textContent = label; b.onclick = act;
}
const same = text => strip(text, "Check for updates", () => { same("Checking..."); check(true); });
async function check(pressed) {
  try {
    const there = (await (await fetch(SITE + "version.json", {cache: "no-store"})).json()).overlay;
    if (!/^\d{1,5}(\.\d{1,5}){1,3}$/.test(there)) throw Error("not a version file"); // such as a Wi-Fi login page
    const a = there.split("."), b = VERSION.split("."), by = [0, 1, 2, 3].map(i => (a[i] || 0) - (b[i] || 0)).find(n => n) || 0;
    if (by > 0) strip(`Version ${there} is available`, "Get the update", () => get("/local/site", {}).then(() => strip("Save it over the old file, then reload the script", "", null, true), () => {}), true);
    else if (pressed) same("You have the newest version");
  } catch { if (pressed) same("Could not check. Is the internet on?"); }
}
same(`Version ${VERSION}`); check(); setInterval(() => check(), 86400000);

let ctx;
async function clip(id, line) {
  ctx ||= new AudioContext();
  return ctx.decodeAudioData(await (await get(`audio/${id}/${line}`)).arrayBuffer());
}
async function speak(clips) {
  if (ctx?.state !== "running") return; // an ordinary browser blocks sound here; OBS allows it
  let pause = 0; // 1.5 seconds between the amount and the message, counted from the end of the amount
  for (const c of clips) try {
    const [sound] = await Promise.all([c, wait(pause)]); pause = 1500;
    const src = ctx.createBufferSource(); src.buffer = sound; src.connect(ctx.destination);
    await Promise.race([new Promise(done => { src.onended = done; src.start(); }), wait(src.buffer.duration * 1000 + 2000)]);
  } catch {}
}
let waiting = 0, up = ""; // payments still to come, and the look of the alert that is on the stream now
async function off() { await leave($("#card")); up = ""; busy = false; if (unsaved) save(); }
async function show(e, voice) {
  waiting--;
  const clips = []; // the next line is made while this one plays
  for (let i = 0, last = Promise.resolve(); voice && i < e.lines; i++) { clips[i] = last = last.catch(() => {}).then(() => clip(e.id, i)); last.catch(() => {}); }
  if (clips.length) await Promise.race([clips[0].catch(() => {}), wait(7000)]); // show the card as the voice starts
  if (!unsaved && Date.now() - changed > 3000) try { use((await (await get("/local/state")).json()).look); } catch {}
  const same = up === JSON.stringify(look); if (up && !same) await off();
  if (unsaved) save();
  await wait(Math.max(0, saved + 900 - Date.now())); // OBS needs a moment to change the box
  busy = true;
  const stage = $("#card"), fit = stage.querySelector(".fit"), [w, h] = BOX[look.design];
  const size = () => { fit.style.transform = ""; fit.style.transform = `scale(${Math.min(1, (w - 16) / fit.offsetWidth, (h - 16) / fit.offsetHeight)})`; };
  stage.style.width = w + "px"; stage.style.height = h + "px";
  if (same) await swap(stage, e, size); else { fit.style.transform = ""; enter(stage, e); size(); }
  up = JSON.stringify(look);
  await Promise.all([wait(8000 + Math.min(4000, e.message.length * 50)), Promise.race([speak(clips), wait(60000)])]);
  if (!waiting || unsaved) await off(); // with another payment waiting, it takes over
}
(async () => {
  let epoch = "new", last = 0;
  for (;;) try {
    const d = await (await get(`events/${epoch}/${last}`)).json();
    if (epoch !== "new" && epoch !== "restarted" && d.epoch !== epoch) { epoch = "restarted"; continue; }
    epoch = d.epoch; last = d.last;
    for (const e of d.events) { waiting++; queue = queue.then(() => show(e, d.obsVoice)).catch(off); }
  } catch { await wait(3000); }
})();
</script>
</html>
]==],
} -- build.py puts the other files here for sharing; without them, they are next to this script
local dir = FILES and obs.os_get_config_path_ptr("UPI Alerts") .. "/" or script_path()
local function read(name) return obs.os_file_exists(dir .. name) and obs.os_quick_read_utf8_file(dir .. name) or nil end
local function write(name, text) return obs.os_quick_write_utf8_file(dir .. name, text, #text, false) end

function script_description()
	return "<b>UPI payment alerts</b><br>Shows and speaks each payment that the UPI Pay app on your phone confirms.<br><br>"
		.. "The first time, this downloads what it needs. After about a minute, a window opens where you connect your phone. "
		.. "On Macs with an Apple chip it then also downloads a more natural voice (1.8 GB)."
end

local function is_alert(source)
	if obs.obs_source_get_unversioned_id(source) ~= "browser_source" then return false end
	local settings = obs.obs_source_get_settings(source)
	local mine = obs.obs_data_get_string(settings, "url"):find("http://127.0.0.1:8020", 1, true) ~= nil
	obs.obs_data_release(settings)
	return mine
end

-- The page is 2000 by 1080: the alert at the top left, the controls on the right. Only the alert's box is shown.
local PAGE_W, PAGE_H = 2000, 1080
local function moved(p, old, new, canvas) -- a box near an edge stays at that edge when its size changes
	local middle = p + old / 2
	if middle < canvas / 3 then return p end
	if middle > canvas * 2 / 3 then return p + old - new end
	return p + (old - new) / 2
end

local function fit(item, w, h, canvas_w, canvas_h)
	local crop, pos, scale = obs.obs_sceneitem_crop(), obs.vec2(), obs.vec2()
	obs.obs_sceneitem_get_crop(item, crop)
	local old_w, old_h = PAGE_W - crop.left - crop.right, PAGE_H - crop.top - crop.bottom
	if old_w == w and old_h == h and crop.left == 0 and crop.top == 0 then return end
	obs.obs_sceneitem_get_pos(item, pos)
	obs.obs_sceneitem_get_scale(item, scale)
	crop.left, crop.top, crop.right, crop.bottom = 0, 0, PAGE_W - w, PAGE_H - h
	obs.obs_sceneitem_defer_update_begin(item)
	obs.obs_sceneitem_set_crop(item, crop)
	if obs.obs_sceneitem_get_alignment(item) == 5 and obs.obs_sceneitem_get_rot(item) == 0 and obs.obs_sceneitem_get_bounds_type(item) == obs.OBS_BOUNDS_NONE then
		pos.x, pos.y = moved(pos.x, old_w * scale.x, w * scale.x, canvas_w), moved(pos.y, old_h * scale.y, h * scale.y, canvas_h)
		obs.obs_sceneitem_set_pos(item, pos)
	end
	obs.obs_sceneitem_defer_update_end(item)
end

local last
local function follow_template() -- the page saves the size of the chosen template in look.json
	local text = read("look.json")
	if not text then return end
	local w, h = tonumber(text:match('"w": (%d+)')), tonumber(text:match('"h": (%d+)'))
	if not w or not h or w < 100 or h < 100 or w > 1000 or h > 1000 or last == w .. "x" .. h then return end
	local scenes = obs.obs_frontend_get_scenes()
	if not scenes then return end
	for _, scene in ipairs(scenes) do
		local items = obs.obs_scene_enum_items(obs.obs_scene_from_source(scene))
		for _, item in ipairs(items or {}) do
			if is_alert(obs.obs_sceneitem_get_source(item)) then
				fit(item, w, h, obs.obs_source_get_width(scene), obs.obs_source_get_height(scene))
				last = w .. "x" .. h
			end
		end
		obs.sceneitem_list_release(items)
	end
	obs.source_list_release(scenes)
end

local function each_alert(what)
	local sources = obs.obs_enum_sources()
	local found = false
	for _, s in ipairs(sources or {}) do
		if is_alert(s) then found = true; what(s) end
	end
	obs.source_list_release(sources)
	return found
end

local function add_alert() -- to the scene that is open now, at the top centre
	local current = obs.obs_frontend_get_current_scene()
	if not current then return false end
	local scene, source = obs.obs_scene_from_source(current), nil
	each_alert(function(s) source = source or obs.obs_source_get_ref(s) end)
	if not source then
		local settings = obs.obs_data_create()
		obs.obs_data_set_string(settings, "url", URL)
		obs.obs_data_set_int(settings, "width", PAGE_W)
		obs.obs_data_set_int(settings, "height", PAGE_H)
		obs.obs_data_set_bool(settings, "reroute_audio", true)
		source = obs.obs_source_create("browser_source", NAME, settings, nil)
		obs.obs_data_release(settings)
		if source then obs.obs_source_set_monitoring_type(source, obs.OBS_MONITORING_TYPE_MONITOR_AND_OUTPUT) end -- so you hear it too
	end
	if source and not obs.obs_scene_find_source(scene, obs.obs_source_get_name(source)) then
		local item, crop, pos, scale = obs.obs_scene_add(scene, source), obs.obs_sceneitem_crop(), obs.vec2(), obs.vec2()
		local size = obs.obs_source_get_height(current) / 1080
		crop.left, crop.top, crop.right, crop.bottom = 0, 0, PAGE_W - 680, PAGE_H - 366 -- the classic template; follow_template changes it
		pos.x, pos.y, scale.x, scale.y = (obs.obs_source_get_width(current) - 680 * size) / 2, 40 * size, size, size
		obs.obs_sceneitem_set_crop(item, crop)
		obs.obs_sceneitem_set_scale(item, scale)
		obs.obs_sceneitem_set_pos(item, pos)
		last = nil
	end
	if source then obs.obs_source_release(source) end
	obs.obs_source_release(current)
	return source ~= nil
end

local just_added, added = false, false -- "added" is remembered for each scene collection, so a deleted alert stays deleted
local function open_controls()
	local opened = false
	each_alert(function(s) if not opened then opened = true; obs.obs_frontend_open_source_interaction(s) end end)
	return opened
end
local function open_controls_once() obs.remove_current_callback(); open_controls() end

local function when_ready() -- the alert page may have loaded before the voice program was up
	local why = read("failed")
	if why then
		obs.timer_remove(when_ready)
		obs.script_log(obs.LOG_WARNING, "UPI alerts could not start: " .. why .. ". Then press the reload button in Tools, Scripts.")
		return
	end
	if not read("ready") then return end
	obs.timer_remove(when_ready)
	each_alert(function(s)
		local all = obs.obs_source_properties(s)
		obs.obs_property_button_clicked(obs.obs_properties_get(all, "refreshnocache"), s)
		obs.obs_properties_destroy(all)
	end)
	if just_added then just_added = false; obs.timer_add(open_controls_once, 2000) end
end

local function select_alert() -- so OBS shows the Interact button straight away
	obs.remove_current_callback()
	local current = obs.obs_frontend_get_current_scene()
	if not current then return end
	local item = obs.obs_scene_find_source(obs.obs_scene_from_source(current), NAME)
	if item then obs.obs_sceneitem_select(item, true) end
	obs.obs_source_release(current)
end

function script_properties()
	local props = obs.obs_properties_create()
	obs.obs_properties_add_button(props, "controls", "Connect phone, choose template and voice", function() if not open_controls() then add_alert() end end)
	obs.obs_properties_add_button(props, "add", "Add the alert to this scene", function() add_alert() end)
	return props
end

local function start()
	obs.os_mkdirs(dir)
	for name, text in pairs(FILES or {}) do write(name, name:match("%.cmd$") and text:gsub("\n", "\r\n") or text) end
	for _, old in ipairs({"ready", "failed"}) do obs.os_unlink(dir .. old) end
	local token = os.time() .. math.random(100000, 999999)
	write("run.txt", token) -- the helper stops when this changes, or when OBS is gone
	if WINDOWS then
		local ffi = require("ffi")
		ffi.cdef("unsigned int WinExec(const char *, unsigned int); unsigned long GetCurrentProcessId(void);")
		local folder = FILES and "%APPDATA%\\UPI Alerts\\" or dir:gsub("/", "\\")
		ffi.C.WinExec('cmd.exe /c ""' .. folder .. 'start.cmd" ' .. token .. " " .. tonumber(ffi.C.GetCurrentProcessId()) .. '"', 0) -- 0: no window
	else
		os.execute("cd '" .. dir:gsub("'", "'\\''") .. "' && { nohup /bin/sh start.sh " .. token .. " $PPID > voice.log 2>&1 & }") -- the shell's parent is OBS
	end
end

function script_load(settings)
	added = obs.obs_data_get_bool(settings, "added")
	obs.obs_frontend_add_event_callback(function(event)
		if event == obs.OBS_FRONTEND_EVENT_FINISHED_LOADING or event == obs.OBS_FRONTEND_EVENT_SCENE_COLLECTION_CHANGED then last = nil; obs.timer_add(select_alert, 1000) end
	end)
	start()
	if FILES and not added then -- here and not in a timer: OBS can only start its browser from its main thread
		just_added = each_alert(function() end) or add_alert()
		added = just_added
	end
	obs.timer_add(when_ready, 300)
	obs.timer_add(follow_template, 250)
end

function script_save(settings) obs.obs_data_set_bool(settings, "added", added) end
function script_unload() write("run.txt", "stop") end
