# Sets up Qwen Code on a Windows 10/11 computer and connects it to the model on the laptop.
#   powershell -ExecutionPolicy Bypass -File .\install-windows.ps1
# Run it in a normal PowerShell window. Windows asks for permission when it installs Tailscale and Node.js.
# It can be run again at any time: finished steps are skipped.
param([string]$QwenVersion = '0.30.6')                 # the version tested with this model
$ErrorActionPreference = 'Stop'
# Fill in these two lines for your own network:
$Server = 'https://headscale.example.com'              # Headscale, the private network's server
$ModelHost = 'laptop.tailnet.example'; $ModelIp = '100.64.0.1'; $ModelPort = 8080   # the computer with the model: name and address in the network

function Step($t) { Write-Host "`n== $t" -ForegroundColor Cyan }
function Stop-Setup($t) { Write-Host "`nSTOPPED: $t" -ForegroundColor Red; exit 1 }
function Update-Path {
  $env:Path = [Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' + [Environment]::GetEnvironmentVariable('Path', 'User') + ';' + (Join-Path $env:APPDATA 'npm')
}
function Install-App($id) {
  if (-not (Get-Command winget -ErrorAction SilentlyContinue)) { Stop-Setup "'winget' is missing. Install 'App Installer' from the Microsoft Store and run this again." }
  winget install --id $id --exact --source winget --accept-package-agreements --accept-source-agreements | Out-Host
  Update-Path
}
function Get-TsState {
  # Windows PowerShell turns messages of a program into errors when they are redirected, so relax that here
  $ErrorActionPreference = 'Continue'
  try { return ((& $ts status --json 2>$null | Out-String) | ConvertFrom-Json).BackendState } catch { return '' }
}

if ("$Server $ModelHost" -like '*example*') { Stop-Setup 'Please fill in $Server, $ModelHost and $ModelIp at the top of this script first.' }

Step '1/4 Private network (Tailscale)'
$ts = Join-Path $env:ProgramFiles 'Tailscale\tailscale.exe'
if (-not (Test-Path $ts)) { Install-App 'Tailscale.Tailscale' }
if (-not (Test-Path $ts)) { Stop-Setup 'Tailscale was not installed.' }
$state = ''
foreach ($i in 1..15) { $state = Get-TsState; if ($state -and $state -ne 'NoState') { break }; Start-Sleep 1 }
if ($state -eq 'Running') {
  if (-not ((& $ts debug prefs | Out-String).Contains('"' + $Server + '"'))) { Stop-Setup 'This computer is already in another Tailscale network. Log out there first (Tailscale icon next to the clock), then run this again.' }
  Write-Host 'Already connected.'
} else {
  $secure = Read-Host 'Paste the one-time key from the Headscale server (right click pastes) and press Enter' -AsSecureString
  $key = (New-Object System.Net.NetworkCredential('', $secure)).Password -replace '\s', ''
  if ($key.Length -lt 30) { Stop-Setup 'That is not a complete key.' }
  $keyFile = [IO.Path]::GetTempFileName()
  try {
    [IO.File]::WriteAllText($keyFile, $key)
    & $ts up --login-server $Server --auth-key "file:$keyFile"
    $code = $LASTEXITCODE
  } finally { Remove-Item $keyFile -Force; $key = $null }
  if ($code -ne 0) { Stop-Setup 'The server did not accept the key. Keys work once and for one hour: make a new one.' }
  Write-Host 'Connected.'
}

Step '2/4 Node.js'
Update-Path
function Test-Node {
  if (-not (Get-Command node -ErrorAction SilentlyContinue)) { return $false }
  return [int]((& node --version).TrimStart('v').Split('.')[0]) -ge 22
}
if (-not (Test-Node)) { Install-App 'OpenJS.NodeJS.LTS' }
if (-not (Test-Node)) { Stop-Setup 'Node.js 22 or newer was not found. Open a new PowerShell window and run this again.' }
Write-Host "Found $(& node --version)."

Step '3/4 Qwen Code'
# npm.cmd and qwen.cmd: Windows blocks the .ps1 variants by default
& npm.cmd install -g --no-fund --no-audit "@qwen-code/qwen-code@$QwenVersion"
if ($LASTEXITCODE -ne 0) { Stop-Setup 'Qwen Code was not installed.' }

Step '4/4 Connection to the model'
function Test-Model($h) {
  try { return (Invoke-RestMethod -Uri "http://${h}:$ModelPort/health" -TimeoutSec 8).status -eq 'ok' } catch { return $false }
}
$useHost = $ModelHost; $up = $false
if (Test-Model $ModelHost) { $up = $true }
elseif (Test-Model $ModelIp) { $up = $true; $useHost = $ModelIp }
else { try { [void][Net.Dns]::GetHostAddresses($ModelHost) } catch { $useHost = $ModelIp } }   # the name does not work here: use the address
$merge = Join-Path ([IO.Path]::GetTempPath()) 'qwen-settings-merge.cjs'
[IO.File]::WriteAllText($merge, @'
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
'@)
& node $merge "http://${useHost}:$ModelPort"
$code = $LASTEXITCODE
Remove-Item $merge -Force
if ($code -ne 0) { Stop-Setup 'The settings were not written.' }

$work = Join-Path $HOME 'qwen-work'
New-Item -ItemType Directory -Force $work | Out-Null
$link = (New-Object -ComObject WScript.Shell).CreateShortcut((Join-Path ([Environment]::GetFolderPath('Desktop')) 'Qwen Code.lnk'))
$link.TargetPath = $env:ComSpec; $link.Arguments = '/k qwen.cmd'; $link.WorkingDirectory = $work; $link.Save()

Write-Host ''
if ($up) { Write-Host 'Done. The model answers.' -ForegroundColor Green }
else { Write-Host 'Done, but the model does not answer right now. The laptop must be on and in text mode (model mode).' -ForegroundColor Yellow }
Write-Host "Start: double click 'Qwen Code' on the desktop. It works in the folder $work."
