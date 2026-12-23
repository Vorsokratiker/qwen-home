# qwen-home

Your own AI assistant at home: a Qwen4 model on your own computer with [llama.cpp](https://github.com/ggml-org/llama.cpp),
reachable from your phone through Signal and from any browser through a login-protected chat page, with a private memory for
documents, your calendar and a web search. No cloud AI is involved.

- **Model computer ("the laptop")**: `qwen-server` runs llama.cpp's `llama-server` with a Qwen4 model as a system service on
  `127.0.0.1:8080`, shared only inside a private network. Also there: the web search tool, `qwen-local` (Qwen Code in a folder).
- **Always-on server** (a small VPS or a Raspberry Pi-class machine): Headscale for the private network, the Signal bridge with
  the memory, the chat page behind a login with two factors (Caddy + Authelia), and the encrypted memory backup.
- **Other devices**: join the private network and use the model with Qwen Code (`new-device/`).

It was built on a MacBook Air M3 (16 GB) running Fedora Asahi with a home-made GPU driver; the figures below come from that
machine (Qwen4-35B-A3B at 2.6 bits per weight, about 23 tokens/s). Its host profile, with the GPU-specific settings, is
`files/qwen-host-g15` in [m3-air-fedora-asahi](https://github.com/Vorsokratiker/m3-air-fedora-asahi); any computer that runs
llama-server with enough memory works the same way.

## How it fits together

```mermaid
flowchart LR
  subgraph you["Phone or any PC, no tailnet needed"]
    sig["Signal app"]
    web["Browser"]
  end
  subgraph dev["Qwen Code device, in the tailnet"]
    qc["Qwen Code"]
    ts["Tailscale"]
  end
  sigsrv["Signal servers"]
  subgraph server["Always-on server, public IP"]
    caddy["Caddy (HTTPS)"]
    auth["Authelia: login + 2nd factor"]
    bridge["signal-cli + signal-bridge"]
    mem["memory-tool"]
    db[("memory (SQLite)")]
    hs["Headscale + relay"]
  end
  subgraph laptop["Model computer, behind CGNAT"]
    llama["qwen-server: llama-server + Qwen4, port 8080"]
    search["search-tool, port 8090"]
    pull["qwen-memory-pull: backup copies"]
  end
  webnet["Web: search, pages"]

  sig <-->|"Note to Self"| sigsrv
  bridge -->|"fetches and sends, outgoing only"| sigsrv
  bridge -->|"prompt (tailnet)"| llama
  bridge --> db
  web -->|"HTTPS"| caddy
  caddy -->|"every request: logged in?"| auth
  caddy -->|"chat page and prompts (tailnet)"| llama
  caddy -->|"/memory-tool"| mem
  server -->|"web search for Signal and chat page (tailnet)"| search
  mem --> db
  search --> webnet
  qc --> ts
  ts -->|"prompt (tailnet)"| llama
  ts -.->|"joins the tailnet, outgoing"| hs
  pull -.->|"encrypted copies over SSH"| db
  llama -.->|"joins the tailnet, outgoing"| hs
```

"Tailnet" is the private network (WireGuard through Tailscale, coordinated by your Headscale): every device connects
outwards, and the relay on the server carries the traffic when two devices cannot reach each other directly. The server, the model
computer and every device with Qwen Code are in it; a phone with Signal or a browser on the chat page does not need it.

A question from Signal: you write in your "Note to Self" chat → Signal's servers → signal-cli on the server, which keeps an
outgoing connection open → `signal-bridge` adds your conversation and asks the model on the laptop through the tailnet → the model
may call tools (search your memory, read the calendar, search the web), which the bridge runs and hands back → the answer goes back
into the same chat, starting with a robot face.

A question from the chat page: the browser opens `https://your-name/` → Caddy asks Authelia whether you are logged in (password and
second factor) → Caddy forwards the page and every prompt to the model on the laptop through the tailnet. The page itself calls the
tools (`/memory-tool` on the server with your login name, `/search-tool` on the laptop) through the same door.

### Works behind CGNAT

Many internet connections (mobile, many fibre and cable lines) give the home no public IPv4 address of its own (carrier-grade NAT):
nothing from outside can open a connection to it, and port forwarding is impossible. This setup needs none: the laptop, the Signal
bridge and your devices only open connections outwards, and the one public door is the small server. With a public address of
your own you could put Caddy and Authelia on the model computer instead, but the server still pays off: the Signal bridge and the
memory stay reachable while the laptop is off or asleep ("not running right now"), the laptop itself is never exposed to the
internet, and it keeps working when the laptop moves to another network.

## Install with the scripts

Two scripts set everything up and keep it up to date; the sections below describe the parts.

- `install/install-server.sh` on the always-on server (Ubuntu 24.04 or newer): Headscale, Caddy, the login portal with the chat
  page, the Signal bridge, the memory and calendar tool, chat page logins and the encrypted memory backup. It also switches on a
  firewall (ufw) that lets in only SSH, 80 and 443, 3478/udp and 41641/udp (Headscale, Tailscale) and the private network. Rules of your
  own stay, and when another program on the server is open to the outside it names it instead of cutting it off. `FIREWALL=no` in
  the settings leaves the firewall alone. A firewall of your hosting provider needs the same ports.
- `install/install-laptop.sh` on the model computer (Fedora or Ubuntu, with llama.cpp built and a Qwen4 model downloaded):
  `qwen-server`, the chat template, the web search tool, the lid lock, `qwen-local`, joining the network and fetching the memory
  backups. `HOST_PROFILE=` names a folder with what only this machine needs (see "Host profile").

Each reads its settings from `/etc/qwen-install/server.conf` or `laptop.conf`; the first run copies the example
(`install/*.conf.example`) there and stops so you can fill it in. Add `--check` to see what would change without changing anything.
Running a script again is the update: it writes only the files whose content differs, keeps the old copies in
`/var/backups/qwen-install/DATE` and restarts only what changed. The laptop script never restarts the running model (it says when to).
The server script makes its own secrets in `/etc/qwen-install/secrets` (an existing setup's are taken over) and asks for the first
chat page password; your logins, memories, calendars and `/etc/qwen-signal.conf` are created once and then left alone.

Order for a new setup: server script, then the laptop script (it asks for a key from `add-device` on the server), then the server
script once more (it puts the laptop's network address into the access rules and the chat page), then `signal-link` on the server.

By hand instead: the unit files here name the user `user` (home `/home/user`); put in yours.

## The parts

- `qwen-server` + `qwen-server.service`: the model as a system service (`/usr/local/libexec/qwen-server`, unit in
  `/etc/systemd/system`). It listens on `127.0.0.1:8080` with a 32768-token context. Settings go into `/etc/qwen-server.conf`
  (`MODEL=`, `LLAMA_SERVER=`, `CTX=` and more; the full list is at the head of `qwen-server`). `SLOTS=` is the number of
  conversations the server keeps at the same time (default 1). Two were measured: the memory was at its limit and reading a prompt
  took about 20 % longer, so it stays at 1. To reach it from your other devices: `tailscale serve --bg --tcp 8080 tcp://127.0.0.1:8080`
  (kept across restarts; tailnet only; the laptop script does this).
- Host profile: `qwen-server` first reads every `/etc/qwen-server.d/*.sh`. A profile sets what only one machine needs: where its
  llama.cpp build is (`LLAMA_SERVER`), driver variables, defaults such as `MODEL` or `FA` (flash attention), and `HOST_ARGS` (more
  llama-server options). Settings in `/etc/qwen-server.conf` win. A profile folder for `install-laptop.sh` holds `qwen-server.sh`,
  optionally `qwen-server.service.d/*.conf` (unit additions such as a memory limit or when to start) and `bin/*` (extra commands).
- `qwen-local`: starts the model (if `qwen-server.service` is not running) and Qwen Code in the current folder; a model it started
  stops on exit. Install it in `/usr/local/bin` and `qwen-state.py` as `/usr/local/libexec/qwen-state`; `qwen-settings.json` is
  Qwen Code's `~/.qwen/settings.json`. It starts the same `qwen-server` in a scope of your login (`llama-gpu.scope`);
  `LOCAL_MEMORY_MAX=` (settings or host profile) limits its memory.
- Keep `--ctx-checkpoints` at 4 (`CKPT=`): one request creates up to three, and with two the one at the start of the user's
  message is dropped, which the saved state needs.
- Pictures: set `MMPROJ=` in `/etc/qwen-server.conf` to the model's vision file and `"modalities": { "image": true }` in Qwen Code's
  settings. `tools/quant-mmproj.py mmproj-BF16.gguf OUT.gguf Q4_0` makes the file small (903 -> 284 MB; 8-bit: 490 MB) by padding the
  encoder's hidden layer with zeros so that all of it can be quantised (needs llama.cpp's `gguf` Python package or `GGUF_PY=`).
  Pictures are scaled to 768 tokens (about 0.8 megapixels, `IMAGE_TOKENS=`); reading one took 12 to 15 s on the M3. Four test pictures
  gave the same facts with 4-bit, 8-bit and the original; at 512 tokens the model invented an arrow in a diagram, and single small
  digits can be misread at any size. In a 25,000-token conversation with three pictures the 4-bit file needed 14.15 GiB on the M3.
- `new-device/`: guide and scripts that connect another computer (Linux, Windows) to the model over a private Headscale network and set
  up Qwen Code there. Fill in your own server and laptop first; see `new-device/HOWTO.md`.
- `qwen4-template.jinja`: the model's chat template with one change, used by `qwen-server` when installed as
  `/usr/local/share/qwen-server/qwen4-template.jinja`. The original stops with an error when a request turns thinking off while
  `reasoning_effort` is set, which is what Qwen Code's `/compress` does ("Could not compress chat history, due to an API error").
  In the copy, thinking off wins.
- Thinking limit: `qwen-server` lets the model think for at most 3000 tokens per answer (`THINK_BUDGET=` in `/etc/qwen-server.conf`,
  `-1` = no limit). Without it a hard task used the whole answer length on thinking, and Qwen Code showed "thought for 4m" and no answer.
- Repetition breaker: `qwen-server` starts llama-server with DRY sampling (`DRY=` in `/etc/qwen-server.conf`, `0` = off), which stops
  word loops such as "proportional proportional ..." that appeared deep in a long conversation.
- `signal-bridge` + `signal-cli-wrapper` + `qwen-signal-remote.service` or `qwen-signal.service`: talk to the model from the phone in
  Signal's "Note to Self" chat. [signal-cli](https://github.com/AsamK/signal-cli) is linked to your Signal account as an additional
  device (like Signal Desktop); the bridge takes what you write to yourself, asks the server and posts the answer (it starts with a robot
  face) into the same chat. The phone needs no VPN: both sides only connect outwards to Signal. Messages to and from other people are
  ignored. Run only one of the two bridges below, or every message gets two answers.
  - On a computer that is always on (what I use, and what `install-server.sh` sets up; saves the laptop 250 to 320 MB):
    `qwen-signal-remote.service` + `signal-link`. The bridge answers "not running right now" while the model is off. Install Java 21 or
    newer and signal-cli 0.14.11 (on x86-64 it brings its own native library) with its command at `/usr/local/libexec/signal-cli`,
    `signal-bridge` as `/usr/local/libexec/signal-bridge`, the unit in `/etc/systemd/system` and `signal-link` in `/usr/local/sbin`, and
    create a system user `signal-bridge` with the home folder `/var/lib/signal-bridge`. The unit reads `/etc/qwen-signal.conf`
    (`EnvironmentFile=`): `QWEN_URL=` and `SEARCH_URL=` with the laptop's tailnet address, `SIGNAL_ADMIN=` (below) and any other setting
    from the head of `signal-bridge`. `signal-link` shows the QR code and starts the unit. That computer receives and decrypts all
    messages of the Signal account, so choose one you trust.
  - Or on the laptop: `qwen-signal.service`, started and stopped with the model. Unpack signal-cli 0.14.11 (needs Java 21 or newer) into
    `~/signal/` (another folder: `SIGNAL_CLI_DIR=`). On ARM its package has no build of Signal's native library: put `libsignal_jni.so`
    for the same libsignal version (0.108.8) into `~/signal/native/`, either built from [Signal's source](https://github.com/signalapp/libsignal) or
    from the community builds at [exquo/signal-libs-build](https://github.com/exquo/signal-libs-build) (a third party; this library
    handles your Signal keys). Install `signal-cli-wrapper` as `/usr/local/libexec/signal-cli` (on x86-64 a link to signal-cli's own command is enough), `signal-bridge` as
    `/usr/local/libexec/signal-bridge` and the unit in `/etc/systemd/system`. Link once: `/usr/local/libexec/signal-cli link -n "laptop
    model"` prints a link code; show it as a QR code (`qrencode -t UTF8 '<code>'`) and scan it on the phone under Settings, Linked
    devices. The code is valid for a few minutes only. To start the bridge together with the model, add `qwen-signal.service` to
    `Wants=` in `qwen-server.service`; without a linked account the unit does not start. This unit reads no settings file: for
    `SIGNAL_ADMIN=` and the other settings add `EnvironmentFile=/etc/qwen-signal.conf` or `Environment=` lines in a drop-in
    (`systemctl edit qwen-signal`).
  - For attachments the bridge needs `pdftotext`, `tesseract` with German and English data and, for pictures, Python's PIL (Fedora:
    `dnf install poppler-utils tesseract tesseract-langpack-deu tesseract-langpack-eng python3-pillow`; Ubuntu: `poppler-utils
    tesseract-ocr tesseract-ocr-deu tesseract-ocr-eng python3-pil`).
  - In the chat: `/new` starts a new conversation, `/status` says whether the model is reachable. Attached text files and PDFs are
    given to the model as text. Pictures are scaled down and shown to the model when its server has a vision file; without one it gets
    only the text in them (tesseract, with reading errors). Ask for a file ("as an SVG file") and the answer comes with the file attached; text formats only.
  - Memory: send a photo or a file with "save" (or "keep", "speichern", "merken" ...) and the bridge stores what is in it in an SQLite
    database next to it (`~/.local/share/qwen-signal/users/SIGNAL-ID/memory/memory.db` of the bridge's user; on the server
    `/var/lib/signal-bridge/...`). The model reads the document and stores its text and the important values (customer numbers, dates,
    amounts); `tesseract`/`pdftotext` read it as well, so a search still finds what the model misread. The picture or file itself is kept
    only when you ask for it ("mit Foto", "das Foto auch speichern", "keep the photo"); otherwise only the information from it is saved.
    Later questions ("what is my customer number at ...?") make the model search the memory first, and it can send a kept original
    back. The bridge confirms every saved entry itself ("Saved as entry 17: ..."); a picture without such a word gets "(Not saved)". With the model off, a "save" message is still stored with the automatically
    read text. The model cannot delete; `/memory` lists the entries, `/forget N` deletes one (the encrypted backup copies made
    before still hold it until newer ones replace them: 14 on the server, 90 on the laptop). The database holds personal documents
    in clear text: keep that computer's disk safe.
  - The model's name: `IDENTITY="..."` in `/etc/qwen-server.conf` on the laptop (which model, whose laptop). The chat template adds
    it to every request, from the chat page, Signal and Qwen Code, so it stops inventing names. Change it after a model swap.
  - Several people: set `SIGNAL_ADMIN=` in the bridge's settings (`/etc/qwen-signal.conf`, see above) to your Signal ID (`/status` shows it). Then you, and only you, can write
    `/adduser` or ask the model to add someone: the bridge sends a QR code for the new person to scan (needs `qrencode`), no restart
    needed. Or run `signal-link` on that computer once per person. Each linked Signal account has its own conversation, memory and calendars, kept
    apart by its Signal ID (`/status` shows it); everybody writes in their own Note to Self. A message whose account is not certain is
    ignored. Tell the person first: that computer decrypts all messages of their account, its administrator can read their memory,
    and the backups of all memories open with the one private key.
  - Backup of the memory: `qwen-memory-backup` (in `/usr/local/sbin`, + `.service`, `.timer`, every 6 hours) on the bridge's computer writes an encrypted copy
    (database through SQLite's backup, plus the originals) to `/var/backups/qwen-memory`, only when something changed, the last 14.
    It encrypts with [age](https://age-encryption.org) for the public key in `/etc/qwen-memory-backup.pub`; the private key stays on
    the laptop (`age-keygen -o ~/.config/qwen-memory/backup-key.txt`, then `age-keygen -y` for the public one), so the copies are
    useless to anyone without it. `/etc/qwen-memory-backup.conf`: `READER=` the login that may fetch them. On the laptop
    `qwen-memory-pull` (in `/usr/local/bin`, + `.service` with your login in `User=`, `.timer`, hourly while it is on) fetches them over SSH
    (`/etc/qwen-memory-pull.conf`: `FROM=login@server`) into `~/backups/qwen-memory` and keeps 90. `qwen-memory-pull restore`
    decrypts the newest into `~/qwen-memory-restore` and checks the database. Keep a second copy of the private key somewhere safe
    (a password manager, a USB stick): without it the copies cannot be opened.
  - Calendar (read only): put the calendar's secret iCal address (Google Calendar in a browser: Settings, the calendar under
    "Settings for my calendars", "Integrate calendar", "Secret address in iCal format", ending in `/private-…/basic.ics`) into
    `/etc/qwen-calendar.d/SIGNAL-ID.conf` (one per line, a name before it is optional; `chown root:signal-bridge`, `chmod 640`: the address
    gives anyone read access; for the bridge on the laptop use your login's group) and install `python3-icalendar` and `python3-recurring-ical-events`. The model then answers
    "what do I have on Friday?" with the tool `calendar`; it cannot add or change appointments. The "public URL" (`…/embed?src=…`)
    does not work.
  - Creating appointments (optional): make a Google Cloud project, enable the Google Calendar API, create a service account with a JSON
    key, share the calendar with the account's address ("Make changes to events") and put the key into
    `/etc/qwen-calendar.d/SIGNAL-ID.key.json` (same owner and mode; needs `python3-cryptography`). No consent screen or publishing is
    needed. The model only proposes; the bridge shows the appointment and creates it after a plain "ja" or "yes", anything else drops
    it. Changing and deleting are not built in, although the shared permission would allow them.
  - A new conversation starts without reading the instructions again (10 s): the bridge saves the model's state after them once, made
    with a neutral question, and loads it back in 0.4 s. The files (`signal-*.slot`, about 310 MB each, one per set of tools) lie in the
    model server's `--slot-save-path` and can be deleted at any time.
  - Good to know: apart from the web search, the memory and the calendar it is plain chat. The server keeps one conversation (`SLOTS=1`),
    so a question from Signal pushes a Qwen Code conversation out of the server's cache (full re-read afterwards). Signal unlinks a device that fetches no messages for about a month.
    signal-cli keeps the account's keys in `~/.local/share/signal-cli`.
  - Web search: while `qwen-search.service` (below) runs, the model can search and read pages for a question. Only the question and the
    answer stay in the conversation, not the pages. `/status` in the chat shows whether the search is running. `read_page` opens only
    addresses from that question's search results or from your own messages: a web page can tell the model to fetch an address
    with your data in it, and such an address is in neither. The model therefore has to search before it reads; a page could
    still make it choose between a few listed results, which gives away very little.
- `search-tool` + `qwen-search.service`: web search for the server's chat page, a small MCP server on `127.0.0.1:8090/search-tool` (about 20 MB,
  Python standard library only). Tools: `web_search` (DuckDuckGo, Bing if that fails) and `read_page`. It contacts public addresses only:
  private ranges, localhost, the tailnet and the machine's own IPv6 networks are refused, also after redirects. The unit blocks the private
  ranges a second time, hides `/home` and limits the memory. Queries are not logged. It has no login of its own: put it behind a reverse
  proxy with one, on the same host name as the chat page, and set that origin in `SEARCH_TOOL_ORIGINS` (the laptop script writes a
  drop-in for it from `PORTAL_DOMAIN=`); without it the chat page gets a 403.
  - Install `search-tool` as `/usr/local/libexec/search-tool` and the unit in `/etc/systemd/system`; `qwen-server.service` starts it.
  - In the chat page (once per browser): Settings, General, "Enable MCP"; then under MCP "Add New Server" with the address of `/search-tool`.
- `memory-tool` + `qwen-memory-web.service`: the Signal bridge's memory and calendar for the chat page, an MCP server like `search-tool`
  on `127.0.0.1:8095/memory-tool` of the computer that runs the bridge (install as `/usr/local/libexec/memory-tool`). Tools: `search_memory`, `save_memory`, `list_memory`, `calendar`
  and `create_appointment` (deleting entries and sending originals stay in Signal). An appointment is only proposed: the
  model gets a link to a confirmation page, and only its button (a same-origin POST by the same login, once, within an hour)
  creates it; an image the model puts into its answer can only fetch the page. It loads the bridge itself as a module,
  so a search finds exactly what it finds in Signal. Who asks comes from the proxy's login in `Remote-User` (the proxy must remove a
  `Remote-User` sent by the browser and set it from the login, e.g. Caddy `forward_auth ... copy_headers Remote-User`);
  `/etc/qwen-memory-web.conf` (root:signal-bridge 640) maps login names to Signal IDs, `webname = <Signal ID>` per line. Logins not
  listed get nothing. Set the chat page's origin in `MEMORY_TOOL_ORIGINS` (drop-in). In the chat page add `/memory-tool` as a second
  MCP server. Pictures attached in the chat page are not kept, only what the model writes. The chat page shows no images from
  other sites (Content-Security-Policy `img-src 'self' data: blob:` in Caddy): the address of such an image could carry your data
  out. On the chat page `read_page` is not limited to known addresses as it is in Signal; the browser calls the tools there.
  The administrator's login (mapped to `SIGNAL_ADMIN`) also gets `add_user`: "add a user" in the chat page creates a chat page
  login (the person sets the password with "reset password" and then a second factor) with its own empty memory. memory-tool only
  drops a request into `/var/lib/qwen-web-adduser/requests` (signal-bridge 700; `results` root:signal-bridge 750); `web-adduser.path`
  starts `web-adduser.service`, which runs `/usr/local/libexec/web-adduser` as root (install both units in `/etc/systemd/system`, enable the
  `.path` unit). It checks name, email and display name, adds the user to Authelia's user file (Authelia needs
  `authentication_backend.file.watch: true`, so nobody is logged out) and the memory mapping. In Signal, /adduser stays the QR code.
- `speech-tool` + `qwen-speech.service`: speech mode for the chat page and voice messages in Signal, German only (`SPEECH=yes` in `server.conf`; off by default).
  "Speech: on" at the top of the page shows a microphone: tap, speak, tap again. [whisper.cpp](https://github.com/ggml-org/whisper.cpp)
  (small, 8-bit) writes it down on the server, the page sends it as your question, and [Piper](https://github.com/OHF-Voice/piper1-gpl)
  reads the answer aloud sentence by sentence, without code blocks and thinking. "Voice:" next to
  it switches between Thorsten and Kerstin. No cloud service is involved; recordings are
  deleted at once and nothing is logged. Measured on 2 vCPUs (Skylake): a 2 s question takes 3 s, 7 s take 7 s, 18 s take 18 s, a spoken
  sentence 0.4 s; 520 MB of memory with both voices loaded, 1 GB while also writing down. Whisper always works on 30 s of sound (15 s of computing); `speech-tool`
  shortens this window to the recording. AVX-512 instead of AVX2 made only 1 to 4 % difference with the 8-bit and 5-bit models.
  - In Signal: record a voice message (at most a minute) in Note to Self. The bridge shows what it understood and treats it like typed
    text, so saving, the calendar and "ja" work by voice too; the answer comes as text and as a voice message. `/voice kerstin`,
    `/voice thorsten` or `/voice off` (text only) sets how, for each person. Typed questions get text only. The recording is deleted
    as soon as it is written down. The bridge reaches the service at `SPEECH_URL` (default `http://127.0.0.1:8096/bridge`).
- Swap: `SWAP_MB=1024` in `server.conf` makes a swap file when the server has none, so that a memory peak does not end a program.
- `qwen-lid-lock.service`: started and stopped with `qwen-server.service`; while the server runs, closing the lid does not put the
  laptop to sleep. Install it in `/etc/systemd/system` too. With the lid closed the laptop cools worse, so the model slows down sooner.
- `qwen-state.py`: keeps the model state after Qwen Code's instructions in `~/.cache/qwen-local` (private folder; the files also hold the first
  question and answer). llama-server stores its context checkpoints with the state, and one lies at the start of the user's message. The state is
  written after the first request that did not fit the saved one, separately for chats and one-shot calls (their instructions differ), and is
  renewed with a new model or llama.cpp build.

Measured 2026-12-19, reading time of the first request, started in another folder than the one the state was saved from:

| | Qwen4-35B before | with the saved state | Qwen2.5-1.5B before | with the saved state |
|---|---|---|---|---|
| chat | 57.6 s (8741 tokens) | 4.5 s (523 tokens) | 16.6 s | 1.4 s |
| one-shot (`-p`) | 32.0 s (5221 tokens) | 3.9 s (523 tokens) | 8.3 s | 0.9 s |

A greedy 350-token answer of Qwen4-35B is identical with and without the loaded state. The files take about 0.9 GB in total, loading takes 0.2 to 0.4 s.
