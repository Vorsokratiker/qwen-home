#!/bin/bash
# Sets up Qwen Code on a Linux computer and connects it to the model on the laptop.
#   bash install-linux.sh
# Run it as your normal user; it asks for the sudo password when it installs or connects Tailscale.
# It can be run again at any time: finished steps are skipped.
set -euo pipefail
# Fill in these two lines for your own network:
SERVER=https://headscale.example.com                   # Headscale, the private network's server
MODEL_HOST=laptop.tailnet.example MODEL_IP=100.64.0.1 MODEL_PORT=8080   # the computer with the model: name and address in the network
QWEN_VERSION=${QWEN_VERSION:-0.30.6}                   # the version tested with this model
BIN=$HOME/.local/bin

step() { printf '\n== %s\n' "$*"; }
stop() { printf '\nSTOPPED: %s\n' "$*" >&2; exit 1; }
case "$SERVER $MODEL_HOST" in *example*) stop "Please fill in SERVER, MODEL_HOST and MODEL_IP at the top of this script first." ;; esac
[ "$(id -u)" != 0 ] || stop "Please run this as your normal user, not as root."
[ "$(uname -s)" = Linux ] || stop "This script is for Linux. On Windows use install-windows.ps1."
for c in curl tar xz sha256sum; do command -v $c >/dev/null || stop "'$c' is missing. Install it with your package manager and run this again."; done

step "1/4 Private network (Tailscale)"
if ! command -v tailscale >/dev/null; then
  T=$(mktemp); curl -fsSL https://tailscale.com/install.sh -o "$T"; sh "$T"; rm -f "$T"
fi
command -v systemctl >/dev/null && ! systemctl is-active -q tailscaled && sudo systemctl enable --now tailscaled
state() { tailscale status --json 2>/dev/null | grep -oE '"BackendState": *"[^"]*"' | cut -d'"' -f4 || true; }
for _ in 1 2 3 4 5; do S=$(state); [ -n "$S" ] && [ "$S" != NoState ] && break; sleep 1; done
if [ "$S" = Running ]; then
  tailscale debug prefs 2>/dev/null | grep -qF "\"$SERVER\"" || stop "This computer is already in another Tailscale network. Log out there first (sudo tailscale logout), then run this again."
  echo "Already connected."
else
  echo "Paste the one-time key from the Headscale server (it stays invisible) and press Enter:"
  read -rs KEY </dev/tty; KEY=$(printf %s "$KEY" | tr -d '[:space:]')
  [ ${#KEY} -ge 30 ] || stop "That is not a complete key."
  K=$(mktemp); trap 'rm -f "$K"' EXIT; printf %s "$KEY" >"$K"; unset KEY
  sudo tailscale up --login-server "$SERVER" --auth-key "file:$K" || stop "The server did not accept the key. Keys work once and for one hour: make a new one."
  rm -f "$K"; echo "Connected."
fi

step "2/4 Node.js"
export PATH="$BIN:$PATH"
if command -v node >/dev/null && command -v npm >/dev/null && [ "$(node -p 'process.versions.node.split(".")[0]')" -ge 22 ]; then
  echo "Found $(node --version)."
else
  case "$(uname -m)" in x86_64) A=x64 ;; aarch64) A=arm64 ;; *) stop "No Node.js download for $(uname -m)." ;; esac
  U=https://nodejs.org/dist/latest-v22.x; W=$(mktemp -d)
  curl -fsSL $U/SHASUMS256.txt -o "$W/sums"
  F=$(grep -oE "node-v[0-9.]+-linux-$A\.tar\.xz" "$W/sums" | head -1); [ -n "$F" ] || stop "Node.js download not found."
  echo "Downloading $F"; curl -fL --progress-bar "$U/$F" -o "$W/$F"
  (cd "$W" && grep " $F\$" sums | sha256sum -c --quiet) || stop "The Node.js download is damaged."
  mkdir -p "$HOME/.local/opt/node22" "$BIN"; tar -xJf "$W/$F" -C "$HOME/.local/opt/node22" --strip-components=1; rm -rf "$W"
  for x in node npm npx; do ln -sf "$HOME/.local/opt/node22/bin/$x" "$BIN/$x"; done
  echo "Installed $(node --version) in ~/.local/opt/node22."
fi

step "3/4 Qwen Code"
npm install -g --no-fund --no-audit --prefix "$HOME/.local" "@qwen-code/qwen-code@$QWEN_VERSION"
[ -x "$BIN/qwen" ] || stop "Qwen Code was not installed."
for f in "$HOME/.bashrc" "$HOME/.profile" "$HOME/.zshrc"; do
  [ -e "$f" ] && ! grep -qF '.local/bin' "$f" && printf '\n# Qwen Code\nexport PATH="$HOME/.local/bin:$PATH"\n' >>"$f"
done

step "4/4 Connection to the model"
ok() { curl -fs -m 8 "http://$1:$MODEL_PORT/health" 2>/dev/null | grep -q '"ok"'; }
HOST=$MODEL_HOST UP=no
if ok $MODEL_HOST; then UP=yes; elif ok $MODEL_IP; then UP=yes HOST=$MODEL_IP
elif ! getent hosts $MODEL_HOST >/dev/null; then HOST=$MODEL_IP; fi     # the name does not work here: use the address
M=$(mktemp --suffix=.cjs); cat >"$M" <<'JS'
// Adds the laptop's model to ~/.qwen/settings.json and selects it; everything else in an existing file stays.
const fs = require('fs'), os = require('os'), path = require('path');
const base = process.argv[2], dir = path.join(os.homedir(), '.qwen'), file = path.join(dir, 'settings.json');
let s = {};
if (fs.existsSync(file)) {
  const raw = fs.readFileSync(file, 'utf8').replace(/^\uFEFF/, '');
  try { s = raw.trim() ? JSON.parse(raw) : {}; } catch (e) { console.error('Cannot read ' + file + ' (' + e.message + '). Nothing changed.'); process.exit(1); }
  const backup = file + '.backup-' + new Date().toISOString().slice(0, 19).replace(/[:T]/g, '-');
  fs.copyFileSync(file, backup); console.log('Old settings saved as ' + backup);
}
const id = 'qwen4-35b-local';
const model = { id, name: 'Qwen4-35B on the laptop', envKey: 'LLAMA_API_KEY', baseUrl: base + '/v1',
  generationConfig: { timeout: 1800000, streamIdleTimeoutMs: 1800000, maxRetries: 0, contextWindowSize: 32768, modalities: { image: true },
    samplingParams: { temperature: 1.0, top_p: 0.95, top_k: 20, max_tokens: 12000 },
    extra_body: { chat_template_kwargs: { reasoning_effort: 'low' } } } };
const sub = (o, k) => (o[k] && typeof o[k] === 'object' && !Array.isArray(o[k]) ? o[k] : (o[k] = {}));
const dflt = (o, v) => { for (const k in v) if (!(k in o)) o[k] = v[k]; };
dflt(sub(s, 'env'), { LLAMA_API_KEY: 'local', QWEN_USAGE_STATISTICS_ENABLED: '0', QWEN_TELEMETRY_ENABLED: '0' });
const providers = sub(s, 'modelProviders');
providers.openai = (Array.isArray(providers.openai) ? providers.openai : []).filter((m) => m.id !== id).concat(model);
sub(sub(s, 'security'), 'auth').selectedType = 'openai';
Object.assign(sub(s, 'model'), { name: id, skipNextSpeakerCheck: true, reasoningEffort: 'low' });
dflt(sub(s, 'privacy'), { usageStatisticsEnabled: false });
dflt(sub(s, 'telemetry'), { enabled: false });
dflt(sub(s, 'general'), { enableAutoUpdate: false });
dflt(sub(s, 'tools'), { approvalMode: 'default' });
dflt(sub(s, 'memory'), { enableManagedAutoMemory: false, enableManagedAutoDream: false });
dflt(sub(s, 'ui'), { enableFollowupSuggestions: false });
dflt(sub(s, 'skills'), { listing: 'names' });
dflt(sub(s, 'experimental'), { emitToolUseSummaries: false, artifact: false, cron: false, generatedUi: false });
dflt(s, { $version: 4 });
fs.mkdirSync(dir, { recursive: true });
fs.writeFileSync(file, JSON.stringify(s, null, 2) + '\n', { mode: 0o600 });
console.log('Settings written: ' + file);
JS
node "$M" "http://$HOST:$MODEL_PORT"; rm -f "$M"
mkdir -p "$HOME/qwen-work"

echo
if [ $UP = yes ]; then echo "Done. The model answers."
else echo "Done, but the model does not answer right now. The laptop must be on and in text mode (model mode)."; fi
echo "Start: open a NEW terminal, then:  cd ~/qwen-work && qwen"
