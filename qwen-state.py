#!/usr/bin/env python3
"""qwen-state.py load|keep: keep the model state after Qwen Code's instructions on the SSD, so the first answer does not read them again.

load: put the saved state into the freshly started server (prints one line).
keep: wait for the first request; if the saved state did not help it, save the state when the request ends.
The server stores its context checkpoints in the same file; one lies at the start of the user's message, so every later
request with the same instructions continues from there.  The file also holds the first question and answer: folder is private.
"""
import hashlib, json, os, pathlib, signal, sys, time, urllib.request
URL = os.environ.get("QWEN_STATE_URL", "http://127.0.0.1:8080")
DIR = pathlib.Path(os.environ.get("QWEN_STATE_DIR", pathlib.Path.home() / ".cache/qwen-local"))
MIN = int(os.environ.get("QWEN_STATE_MIN", "2500"))          # tokens; shorter requests (titles ...) are ignored
KIND = os.environ.get("QWEN_STATE_KIND", "chat")            # chat or oneshot: Qwen Code sends different instructions
# the model file and the llama-server binary; qwen-local passes both (from /etc/qwen-server.conf and the host profile)
MODEL = os.environ.get("MODEL", "")
SERVER = os.environ.get("LLAMA_SERVER", "")

def name():
    # a new model or a new llama.cpp build starts with a new state
    h = hashlib.sha256(MODEL.encode())
    b = pathlib.Path(SERVER).parent
    for f in [pathlib.Path(MODEL), *sorted({p.resolve() for p in [pathlib.Path(SERVER), *b.glob("lib*.so*")] if p.exists()})]:
        s = f.stat(); h.update(f"{f.name} {s.st_size} {s.st_mtime_ns}".encode())
    return f"{h.hexdigest()[:16]}.{KIND}.state"

def call(path, body=None, timeout=3600):
    r = urllib.request.Request(URL + path, None if body is None else json.dumps(body).encode(), {"Content-Type": "application/json"})
    with urllib.request.urlopen(r, timeout=timeout) as a: return json.load(a)

def load():
    f = DIR / name()
    if not f.exists():
        print("First start with this version: the first answer takes about a minute, later ones start faster."); return
    try:
        r = call("/slots/0?action=restore", {"filename": f.name}, 60)
        print(f"Instructions loaded from the SSD ({r['n_restored']} tokens, {r['timings']['restore_ms'] / 1000:.1f} s).")
    except Exception as e:
        f.unlink(missing_ok=True); print(f"The saved instructions could not be used ({e}), they are read again.")

def keep():
    while True:
        s = call("/slots", timeout=600)[0]
        if s["is_processing"]:
            t = s.get("n_prompt_tokens_cache", 0)
            if t >= MIN: return                              # the saved state fits
            if t + s.get("n_prompt_tokens_processed", 0) >= MIN: break
        time.sleep(0.5)
    # Qwen Code may exit right after the answer: finish the running save then, for 10 seconds at most
    signal.signal(signal.SIGTERM, lambda *a: signal.alarm(10))
    n = name(); tmp = n + ".new"
    call("/slots/0?action=save", {"filename": tmp})          # the server does this as soon as the request has ended
    for f in DIR.glob("*.state"):
        if f.name.split(".")[0] != n.split(".")[0]: f.unlink()
    os.replace(DIR / tmp, DIR / n)

if __name__ == "__main__":
    os.umask(0o077); DIR.mkdir(parents=True, exist_ok=True); DIR.chmod(0o700)
    if sys.argv[1] == "load":
        for f in DIR.glob("*.new"): f.unlink()
        load()
    else:
        try: keep()
        except OSError: pass                                 # the server was stopped
