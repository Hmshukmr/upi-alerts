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
.nose:not(:has(.message:not(:empty))){height:44px}.wheel{position:absolute;left:50%;bottom:0;width:92px;height:60px;margin-left:-46px;border-radius:0 0 26px 26px;background:var(--dark);z-index:-1}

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

/* A test must never look like money. */
.alert.test .top{width:max-content;max-width:none;margin:0 auto 6px;padding:3px 16px;box-sizing:border-box;border:2px solid #fff;border-radius:8px;background:#a92116;color:#fff;text-shadow:none}
.s-ticker.test .top,.s-chat.test .top,.s-comic.test .top,.s-receipt.test .top,.s-board.test .top{margin-left:0}
.s-postcard.test .top,.s-mini.test .top{margin-left:0}.s-rangoli.test .top,.s-kite.test .top{font-size:22px;padding:3px 10px}.s-mini.test .top{margin-bottom:2px;font-size:19px;padding:1px 10px}

/* Colours for any style. Without one, a style keeps its own. */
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

/* Built-in animations: each style arrives in its own way. */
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
.own:has(.s-classic){animation:drop .7s cubic-bezier(.2,.8,.3,1) both}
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
.own .s-truck{animation:drive 1.1s ease-out both}.own .bumper i{animation:blink .7s 1s 6 steps(1)}
.own .s-auto{animation:ride 1s ease-out both,idle .16s 1s 14}.own .s-auto .amount path:not(.no){animation:lamps .6s .8s both}
.own .post{animation:post .8s cubic-bezier(.2,.7,.3,1) both}.own .to>svg{animation:cancel .35s 1s both}
.own .sky{animation:rise 1.4s ease-out both,sway 2.4s 1.4s ease-in-out infinite alternate}.own .s-kite .name{animation:unroll .4s 1.1s ease-out both}.own .s-kite .message{animation:pop .4s 1.4s both}
.own .game{animation:boot .5s steps(6) both}.own .s-arcade .amount svg{animation:hop .5s .7s 6 steps(3)}.own .s-arcade .amount svg:last-child{animation-delay:.95s}
.own .tape{animation:insert .8s ease-out both}.window svg{animation:turn 5s linear infinite}
.own .page{animation:press .9s cubic-bezier(.2,.7,.3,1) both}
.own .pill{animation:open .5s .1s cubic-bezier(.2,.8,.2,1) both}.own .s-mini .message{animation:pop .35s .6s both}

/* Animations for any style */
@keyframes flip{from{opacity:0;transform:perspective(1600px) rotateX(-90deg)}40%{opacity:1}65%{transform:perspective(1600px) rotateX(14deg)}}
@keyframes swing{from{opacity:0;transform:rotate(var(--sw))}15%{opacity:1}30%{transform:rotate(calc(var(--sw)*-.85))}50%{transform:rotate(calc(var(--sw)*.55))}70%{transform:rotate(calc(var(--sw)*-.3))}}
@keyframes spin{from{opacity:0;transform:scale(0) rotate(-540deg)}}
@keyframes leave{to{opacity:0;transform:scale(.9)}}
.move{--sw:1.6deg}.move:has(.s-ticker){--sw:.5deg}
.in[data-animation=drop]{animation:drop .7s cubic-bezier(.2,.8,.3,1) both}
.in[data-animation=pop],.in[data-animation=coins]{animation:pop .5s ease-out both}
.in[data-animation=flip]{animation:flip .8s ease-out both;transform-origin:top}
.in[data-animation=swing]{animation:swing 1.6s ease-in-out both;transform-origin:top}
.in[data-animation=spin]{animation:spin .8s cubic-bezier(.2,.8,.3,1) both}
.move.out{animation:leave .4s ease-in both}.move.out:has(.s-ticker){animation:wipe .45s ease-in reverse both}
.coin{position:absolute;top:-70px;width:60px;height:60px;box-sizing:border-box;border:5px solid #c98a00;border-radius:50%;background:#ffcf33;color:#8a5a00;font:800 36px/50px system-ui,sans-serif;text-align:center;animation:fall var(--t) var(--d) ease-in both}
@keyframes fall{75%{opacity:1}to{opacity:0;transform:translateY(var(--fall)) rotateY(900deg) rotate(40deg)}}
/* OBS 30 and older: their browser cannot mix colours. */
@supports not (color:color-mix(in srgb,red,red)){.s-neon{background:radial-gradient(closest-side,var(--dark) 40%,#0000)}.s-postcard .note{border-right:3px solid #a9a496}.s-postcard .to>i{background:var(--dark);opacity:.35}.s-news .page{box-shadow:0 0 0 2px #0003}.cols i{background:repeating-linear-gradient(var(--dark) 0 5px,#0000 5px 14px);opacity:.3}}
/* 2000 by 1080. The alert is at the top left, in a box of its style's size (BOX). obs-voice.lua crops the scene to that box, so the controls show only in Interact. */
#menu{position:absolute;left:1000px;top:0;width:1000px;height:1080px;box-sizing:border-box;padding:28px 40px;background:#f3f5f4;color:#1b2b24;font:46px/1.3 system-ui,sans-serif}
#menu h1{flex:1;font-size:52px;line-height:1.1;margin:0}#menu .note{font-size:38px;color:#4b5a53;margin-top:18px}
.row{display:flex;align-items:center;gap:16px;margin:0 0 22px}.row>span{width:350px;flex:none}[hidden]{display:none!important}
button{font:600 48px/1.2 system-ui,sans-serif;padding:24px 34px;border:3px solid #0b6b46;border-radius:18px;background:#fff;color:#0b6b46;cursor:pointer;white-space:nowrap}
button:hover{background:#dcebe3}button.on{background:#0b6b46;color:#fff}button:focus-visible{outline:5px solid #e0a100;outline-offset:3px}
#pair p{margin-bottom:14px}#qr{width:530px;margin:0 auto 18px}#qr svg{display:block;width:100%}
.step{margin-bottom:16px}.step>span{width:220px}.tabs button{flex:1;padding-left:0;padding-right:0}.step b{flex:1;text-align:center;font-weight:700}.step small{display:block;font-size:32px;font-weight:400;color:#4b5a53}.step button{width:140px;padding:20px 0}
#preview{position:relative;width:920px;height:388px;align-items:center;background:#56646b;border-radius:18px;cursor:pointer}
#update{position:absolute;left:0;right:0;bottom:0;height:80px;box-sizing:border-box;padding:0 40px;display:flex;align-items:center;justify-content:space-between;border-top:3px solid #d5dcd8;font-size:36px;color:#4b5a53}#update button{padding:8px 24px;font-size:36px}
#update.new{border:0;background:#ffe08a;color:#1b2b24}
</style>
<template><div class="fit"><div class="move"><div class="alert"></div></div></div></template>
<div id="card" class="stage" aria-live="polite"></div>
<div id="menu">
    <div class="row"><h1 id="head"></h1><button id="test" hidden>Test alert</button></div>
    <div class="row tabs"><button data-tab="look" class="on">Alert style</button><button data-tab="voice">Voice</button><button data-tab="phone">Phone</button></div>
    <div id="look">
      <div class="row step" data-l="design"><span>Style</span></div>
      <div class="row step" data-l="theme"><span>Colour</span></div>
      <div class="row step" data-l="animation"><span>Animation</span></div>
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
const LOOKS = {
  design: {classic: "Classic card", ticker: "News banner", coin: "Gold coin", chat: "Chat", comic: "Comic", neon: "Neon sign", receipt: "Receipt", board: "Railway board", rangoli: "Rangoli", words: "Big words",
    truck: "Painted truck", auto: "Auto rickshaw", postcard: "Postcard", kite: "Kite", arcade: "Arcade game", cassette: "Cassette", news: "Newspaper", mini: "Small bar"},
  theme: {original: "Original", green: "Green", marigold: "Marigold", pink: "Pink", blue: "Blue", purple: "Purple", red: "Red", peacock: "Peacock", chai: "Chai", lime: "Lime", gold: "Gold", black: "Black", tricolour: "Tricolour"},
  animation: {own: "Built-in", drop: "Drop", pop: "Pop", flip: "Flip", swing: "Swing", spin: "Spin", coins: "Coin rain"}};
// The size of each style on the stream. A longer message is made smaller, so the box never changes for a style.
const BOX = {classic: [680, 366], ticker: [1000, 234], coin: [640, 610], chat: [740, 380], comic: [840, 590], neon: [800, 584], receipt: [680, 545], board: [860, 460], rangoli: [660, 720], words: [880, 560],
  truck: [880, 536], auto: [700, 512], postcard: [880, 472], kite: [660, 692], arcade: [860, 524], cassette: [820, 532], news: [820, 640], mini: [620, 200]};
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
function enter(stage, e) {
  const move = stage.querySelector(".move"), a = stage.querySelector(".alert"), q = c => a.querySelector(c);
  const name = e.name || "Customer", amount = "₹" + e.amount.replace(/\.00$/, "");
  a.className = `alert s-${look.design}${e.test ? " test" : ""}${/[\u0900-\u0dff]/.test(name) ? " tall" : ""}`; a.dataset.theme = look.theme; a.innerHTML = STYLE[look.design]; // names and messages only go in as text
  a.style.cssText = `--n:${amount.length};--m:${letters(name).length}`;
  q(".top").textContent = e.test ? "TEST. No money received" : {chat: "Payment received", neon: "Payment from", mini: ""}[look.design] ?? "Payment received from";
  q(".name").textContent = name; q(".amount").textContent = amount; q(".message").textContent = e.message;
  if (look.design === "coin") q("textPath").textContent = e.test ? "Test, not real money" : "Payment received";
  if (look.design === "postcard") q("textPath").textContent = e.test ? "TEST, NOT REAL MONEY" : "PAYMENT RECEIVED";
  if (look.design === "auto") { q(".amount").innerHTML = [...amount].map(meter).join(""); q(".amount").setAttribute("aria-label", amount); }
  if (look.design === "arcade") { a.classList.contains("tall") ? squares(q(".name"), name, 24, 3.5, 740) : squares(q(".name"), name, 13, 7, 740); squares(q(".amount"), amount, 13, 13, 500); q(".amount").insertAdjacentHTML("afterbegin", coin8); q(".amount").insertAdjacentHTML("beforeend", coin8); }
  if (look.design === "chat") q(".face").textContent = letters(name)[0];
  if (look.design === "board") { split(q(".name"), letters(name).map(c => c === " " ? "\u00a0" : c), "b"); split(q(".amount"), letters(amount), "b"); }
  if (look.design === "words" && e.message) split(q(".message"), e.message.split(/\s+/), "span");
  for (const c of stage.querySelectorAll(".coin")) c.remove();
  move.className = "move"; move.dataset.animation = look.animation; void move.offsetWidth; move.classList.add("in"); if (look.animation === "own") move.classList.add("own");
  const over = look.design === "ticker" ? q(".message").offsetWidth - q(".run").clientWidth : 0; // a long message scrolls once
  if (over > 0) q(".message").animate([{transform: "none"}, {transform: `translateX(${-over - 10}px)`}], {delay: 2200, duration: Math.min(7000, over * 6), fill: "forwards"});
  if (look.animation === "coins") for (let i = 0; i < 28; i++) {
    const c = document.createElement("i"); c.className = "coin"; c.textContent = "₹"; c.style.left = Math.random() * (stage.clientWidth - 60) + "px";
    c.style.cssText += `;--t:${1.4 + Math.random()}s;--d:${Math.random() * 1.6}s;--fall:${stage.clientHeight}px`; c.onanimationend = () => c.remove(); stage.prepend(c);
  }
}
function leave(stage) { const m = stage.querySelector(".move"); m.classList.replace("in", "out"); return wait(480).then(() => m.classList.remove("out")); }
// [/looks]
function preview() {
  const p = $("#preview"), fit = p.querySelector(".fit"); fit.style.transform = "";
  enter(p, {name: "Rahul", amount: "500", message: "Chai bahut badhiya thi! 😂"});
  fit.style.transform = `scale(${Math.min(1, (p.clientHeight - 24) / fit.offsetHeight, (p.clientWidth - 10) / fit.offsetWidth)})`;
}
function save() { // not while an alert is on the stream, because its box would change under it
  if (busy) { unsaved = true; return; }
  unsaved = false; saved = Date.now();
  get("/local/look", {...look, w: BOX[look.design][0], h: BOX[look.design][1]}).catch(() => { $("#head").textContent = "Not saved"; });
}
function names() { for (const r of document.querySelectorAll("[data-l]")) { const o = LOOKS[r.dataset.l], k = Object.keys(o), v = look[r.dataset.l]; r.querySelector("b").innerHTML = `${o[v]}<small>${k.indexOf(v) + 1} of ${k.length}</small>`; } }
function use(l) { for (const k in LOOKS) if (Object.hasOwn(LOOKS[k], l?.[k])) look[k] = l[k]; names(); }
for (const r of document.querySelectorAll("[data-l]")) {
  const k = r.dataset.l, turn = (sign, by, label) => { const b = document.createElement("button"); b.textContent = sign; b.setAttribute("aria-label", label + " " + k); b.onclick = () => {
    const all = Object.keys(LOOKS[k]); look[k] = all[(all.indexOf(look[k]) + by + all.length) % all.length]; changed = Date.now(); names(); preview(); save(); }; return b; };
  r.append(turn("‹", -1, "Previous"), document.createElement("b"), turn("›", 1, "Next"));
}
names();
$("#preview").onclick = preview; $("#preview").onkeydown = e => { if (e.key === "Enter" || e.key === " ") preview(); };
function tab(name) {
  for (const o of document.querySelectorAll("[data-tab]")) { o.classList.toggle("on", o.dataset.tab === name); $("#" + o.dataset.tab).hidden = o.dataset.tab !== name; }
  if (name === "look") preview();
}
let picked = false; // until a page is picked, show the QR code if a phone is needed, otherwise the alert style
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
const VERSION = "6.3", SITE = "https://hmshukmr.github.io/upi-alerts/";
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
async function show(e, voice) {
  const clips = []; // the next line is made while this one plays
  for (let i = 0, last = Promise.resolve(); voice && i < e.lines; i++) { clips[i] = last = last.catch(() => {}).then(() => clip(e.id, i)); last.catch(() => {}); }
  if (clips.length) await Promise.race([clips[0].catch(() => {}), wait(7000)]); // show the card as the voice starts
  if (!unsaved && Date.now() - changed > 3000) try { use((await (await get("/local/state")).json()).look); } catch {}
  if (unsaved) save();
  await wait(Math.max(0, saved + 900 - Date.now())); // OBS needs a moment to change the box
  busy = true;
  const stage = $("#card"), fit = stage.querySelector(".fit"), [w, h] = BOX[look.design];
  stage.style.width = w + "px"; stage.style.height = h + "px"; enter(stage, e);
  fit.style.transform = `scale(${Math.min(1, (w - 16) / fit.offsetWidth, (h - 16) / fit.offsetHeight)})`;
  await Promise.all([wait(8000 + Math.min(4000, e.message.length * 50)), Promise.race([speak(clips), wait(60000)])]);
  await leave(stage); busy = false; if (unsaved) save();
}
(async () => {
  let epoch = "new", last = 0;
  for (;;) try {
    const d = await (await get(`events/${epoch}/${last}`)).json();
    if (epoch !== "new" && epoch !== "restarted" && d.epoch !== epoch) { epoch = "restarted"; continue; }
    epoch = d.epoch; last = d.last;
    for (const e of d.events) queue = queue.then(() => show(e, d.obsVoice)).catch(() => {});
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
local function follow_style() -- the page saves the size of the chosen style in look.json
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
		crop.left, crop.top, crop.right, crop.bottom = 0, 0, PAGE_W - 680, PAGE_H - 366 -- the classic style; follow_style changes it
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
	obs.obs_properties_add_button(props, "controls", "Connect phone, choose style and voice", function() if not open_controls() then add_alert() end end)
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
	obs.timer_add(follow_style, 250)
end

function script_save(settings) obs.obs_data_set_bool(settings, "added", added) end
function script_unload() write("run.txt", "stop") end
