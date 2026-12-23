#!/bin/bash
# install-server.sh: sets up (or updates) the always-on server of the local model: Headscale (private network), Caddy, the
# login portal (Authelia) with the chat page, the Signal bridge, its memory and calendar tool, logins from the chat page and the
# encrypted memory backup. Ubuntu 24.04 or newer, amd64 or arm64, run as root from a copy of this repository:
#
#   sudo install/install-server.sh           install or update
#   sudo install/install-server.sh --check   only show what would change; changes nothing
#
# Settings: /etc/qwen-install/server.conf (the first run copies server.conf.example there and stops). The script makes its own
# secrets (/etc/qwen-install/secrets, root only) and takes over the ones of an existing setup. Running it again is the update:
# it writes only files whose content differs, keeps the old copy in /var/backups/qwen-install/DATE, and restarts only what
# changed. Files that hold your data are created once and then left alone: logins (/etc/authelia/users_database.yml), who gets
# which memory (/etc/qwen-memory-web.conf), the bridge settings (/etc/qwen-signal.conf), calendars, the memory itself.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd); Q=$(dirname "$HERE"); T=$HERE/server
CONF=${CONF:-/etc/qwen-install/server.conf}; SEC=/etc/qwen-install/secrets
CHECK=false; [ "${1:-}" = --check ] && CHECK=true
[ "$(id -u)" = 0 ] || { echo "Run it as root: sudo $0 $*"; exit 1; }
if [ ! -r "$CONF" ]; then
  $CHECK && { echo "No $CONF yet: nothing to compare."; exit 1; }
  install -D -m 600 "$HERE/server.conf.example" "$CONF"
  echo "Wrote $CONF from the example. Fill in your names there, then run this again."; exit 1
fi
. "$CONF"
: "${HEADSCALE_DOMAIN:=}" "${PORTAL_DOMAIN:=}" "${OWNER:=me}" "${LAPTOP_NAME:=laptop}" "${SERVER_NAME:=gate}"
: "${TAILNET_DOMAIN:=tailnet.internal}" "${ADMIN_LOGIN:=}" "${ADMIN_EMAIL:=}" "${ADMIN_DISPLAY_NAME:=$ADMIN_LOGIN}"
: "${LOGIN_TITLE:=Model login}" "${SMTP_ADDRESS:=}" "${SMTP_USER:=}" "${SMTP_SENDER:=}" "${SIGNAL_ADMIN:=}" "${BACKUP_READER:=}"
: "${HEADSCALE_VERSION:=0.29.8}" "${AUTHELIA_VERSION:=4.39.28}" "${SIGNAL_CLI_VERSION:=0.14.11}" "${PUBLIC_IPV4:=}" "${PUBLIC_IPV6:=}"
: "${FIREWALL:=yes}" "${SPEECH:=no}" "${SWAP_MB:=0}"

die() { echo "Stopped: $*" >&2; exit 1; }
dom='^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,}$'; name='^[a-z][a-z0-9-]{0,30}$'
[[ $HEADSCALE_DOMAIN =~ $dom ]] || die "HEADSCALE_DOMAIN in $CONF is not a domain name."
[ -z "$PORTAL_DOMAIN" ] || [[ $PORTAL_DOMAIN =~ $dom ]] || die "PORTAL_DOMAIN in $CONF is not a domain name."
case " $HEADSCALE_DOMAIN $PORTAL_DOMAIN " in *example.org*) die "$CONF still has the example names." ;; esac
for v in OWNER LAPTOP_NAME SERVER_NAME; do [[ ${!v} =~ $name ]] || die "$v in $CONF: small letters, digits and hyphens only."; done
[[ $TAILNET_DOMAIN =~ $dom ]] || die "TAILNET_DOMAIN in $CONF is not a domain name."
[ -z "$PORTAL_DOMAIN" ] || [[ $ADMIN_LOGIN =~ ^[a-z][a-z0-9._-]{1,31}$ ]] || die "ADMIN_LOGIN in $CONF: small letters, digits, . _ -"
[ -z "$SMTP_ADDRESS" ] || [ -n "$SMTP_USER" ] || die "SMTP_ADDRESS is set but SMTP_USER is empty."
[[ $FIREWALL =~ ^(yes|no)$ ]] || die "FIREWALL in $CONF: yes or no."
[[ $SPEECH =~ ^(yes|no)$ ]] || die "SPEECH in $CONF: yes or no."
[ -n "$PORTAL_DOMAIN" ] || SPEECH=no
[[ $SWAP_MB =~ ^[0-9]{1,5}$ ]] || die "SWAP_MB in $CONF: a number of megabytes, 0 for none."
ARCH=$(dpkg --print-architecture); case $ARCH in amd64|arm64) ;; *) die "only amd64 and arm64 are supported, not $ARCH." ;; esac

W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
BK=/var/backups/qwen-install/$(date +%Y%m%d-%H%M%S)
CHANGED=" "; WOULD=0; NOTES=()
note() { NOTES+=("$*"); }
step() { echo; echo "== $*"; }

# render TEMPLATE OUT: replaces @NAME@ with the variable NAME (exported); a line "key: @NAME@" whose value is empty is left out
render() {
  python3 - "$1" "$2" <<'PY'
import os, re, sys
out = []
for line in open(sys.argv[1]).read().split("\n"):
    names = re.findall(r"@([A-Z][A-Z0-9_]*)@", line)
    missing = [n for n in names if n not in os.environ]
    if missing:
        sys.exit("%s: no value for %s" % (sys.argv[1], ", ".join("@%s@" % n for n in missing)))
    if names and all(os.environ[n] == "" for n in names) and re.fullmatch(r"\s*[\w.-]+: @[A-Z0-9_]+@\s*", line):
        continue
    out.append(re.sub(r"@([A-Z][A-Z0-9_]*)@", lambda m: os.environ[m.group(1)], line))
open(sys.argv[2], "w").write("\n".join(out))
PY
}
# same content? YAML files count as the same when they mean the same (comments and layout do not matter)
same() {
  cmp -s "$1" "$2" && return 0
  case $2 in *.yml|*.yaml) python3 -c 'import sys, yaml; sys.exit(yaml.safe_load(open(sys.argv[1])) != yaml.safe_load(open(sys.argv[2])))' "$1" "$2" 2>/dev/null ;; *) return 1 ;; esac
}
mask() { sed -E 's/[0-9a-f]{32,}/<secret>/g; s/((jwt_secret|secret|encryption_key|password)[a-z_]*: ).*/\1<secret>/I'; }
# put SRC DEST MODE OWNER GROUP [UNIT...]: install SRC as DEST if it differs; the units are restarted at the end
put() {
  local src=$1 dst=$2 mode=$3 o=$4 g=$5; shift 5
  if [ -e "$dst" ] && same "$src" "$dst"; then
    [ "$(stat -c '%a %U %G' "$dst")" = "$mode $o $g" ] && return 0
    if $CHECK; then echo "would set owner/mode $o:$g $mode on $dst"; WOULD=1; return 0; fi
    chown "$o:$g" "$dst"; chmod "$mode" "$dst"; echo "owner/mode set: $dst"; return 0
  fi
  if $CHECK; then
    echo "would write $dst"; WOULD=1
    [ -e "$dst" ] && diff -u "$dst" "$src" | tail -n +3 | mask | head -40 | sed 's/^/    /' || true
    return 0
  fi
  if [ -e "$dst" ]; then mkdir -p "$BK$(dirname "$dst")"; cp -a "$dst" "$BK$dst"; fi
  install -D -m "$mode" -o "$o" -g "$g" "$src" "$dst"; echo "wrote $dst"
  local u; for u in "$@"; do CHANGED+="$u "; done
}
# dir PATH MODE OWNER GROUP
dir() {
  if [ -d "$1" ] && [ "$(stat -c '%a %U %G' "$1")" = "$2 $3 $4" ]; then return 0; fi
  if $CHECK; then echo "would create/set $1 ($3:$4 $2)"; WOULD=1; return 0; fi
  install -d -m "$2" -o "$3" -g "$4" "$1"; echo "folder $1"
}
# secret NAME [OLD VALUE]: a random value made once and kept in $SEC/NAME; an existing setup's value is taken over
secret() {
  local f=$SEC/$1
  if [ -s "$f" ]; then cat "$f"; return; fi
  local v=${2:-}; [ -n "$v" ] || v=$(openssl rand -hex 32)
  if ! $CHECK; then install -d -m 700 "$SEC"; (umask 077; printf '%s' "$v" > "$f"); fi
  printf '%s' "$v"
}
yaml_get() { [ -r "$1" ] && python3 -c 'import sys, yaml
d = yaml.safe_load(open(sys.argv[1])) or {}
for k in sys.argv[2].split("."): d = (d or {}).get(k) if isinstance(d, dict) else None
print(d or "")' "$1" "$2" 2>/dev/null || true; }

# ---------------------------------------------------------------------------------------------------------------------------
step "Packages"
pkgs="caddy python3 python3-yaml python3-pil python3-icalendar python3-recurring-ical-events python3-cryptography poppler-utils
      tesseract-ocr tesseract-ocr-deu tesseract-ocr-eng qrencode age curl ca-certificates openssl"
[ "$FIREWALL" = no ] || pkgs="$pkgs ufw"
[ "$SPEECH" = no ] || pkgs="$pkgs g++ cmake python3-venv"
missing=$(for p in $pkgs; do dpkg -s "$p" >/dev/null 2>&1 || echo "$p"; done)
java_ok() { command -v java >/dev/null && [ "$(java -XshowSettings:properties -version 2>&1 | sed -n 's/.*java.specification.version = //p')" -ge 21 ] 2>/dev/null; }
java_ok || missing="$missing $(apt-cache show openjdk-25-jre-headless >/dev/null 2>&1 && echo openjdk-25-jre-headless || echo openjdk-21-jre-headless)"
missing=$(echo $missing)
if [ -n "$missing" ]; then
  if $CHECK; then echo "would install: $missing"; WOULD=1
  else apt-get update -q; DEBIAN_FRONTEND=noninteractive apt-get install -y -q $missing; fi
else echo "all there"; fi

if [ "$SWAP_MB" -gt 0 ] && [ -z "$(swapon --show --noheadings)" ]; then
  if [ -e /swapfile ]; then note "/swapfile exists but is not in use; it was left alone and no swap was set up."
  elif $CHECK; then echo "would make a swap file of $SWAP_MB MB (/swapfile)"; WOULD=1
  elif [ "$(df --output=avail -m / | tail -1)" -lt $((SWAP_MB + 2048)) ]; then note "Not enough free disk space for a swap file of $SWAP_MB MB."
  else
    (umask 077; dd if=/dev/zero of=/swapfile bs=1M count="$SWAP_MB" status=none); mkswap -q /swapfile; swapon /swapfile
    grep -qE '^/swapfile\s' /etc/fstab || { mkdir -p "$BK/etc"; cp -a /etc/fstab "$BK/etc/fstab"; printf '/swapfile none swap sw 0 0\n' >> /etc/fstab; }
    echo 'vm.swappiness = 10' > "$W/swap.conf"; put "$W/swap.conf" /etc/sysctl.d/60-qwen-swap.conf 644 root root
    sysctl -q -p /etc/sysctl.d/60-qwen-swap.conf; echo "swap file: $SWAP_MB MB"
  fi
fi

# fetch URL FILE [SHA256-LIST-URL]: download and, where the project publishes checksums, check it
fetch() {
  curl -fsSL --retry 3 -o "$2" "$1" || die "download failed: $1"
  if [ -n "${3:-}" ]; then
    local want; want=$(curl -fsSL --retry 3 "$3" | awk -v f="${1##*/}" '$2 == f { print $1 }')
    [ -n "$want" ] && [ "$(sha256sum "$2" | cut -d' ' -f1)" = "$want" ] || die "checksum does not match: ${1##*/}"
  fi
}
deb_version() { dpkg-query -W -f '${Version}' "$1" 2>/dev/null || true; }
if [ "$(deb_version headscale)" != "$HEADSCALE_VERSION" ]; then
  if $CHECK; then echo "would install headscale $HEADSCALE_VERSION (now: $(deb_version headscale || true))"; WOULD=1
  else
    u=https://github.com/juanfont/headscale/releases/download/v$HEADSCALE_VERSION
    fetch "$u/headscale_${HEADSCALE_VERSION}_linux_$ARCH.deb" "$W/headscale.deb" "$u/checksums.txt"
    apt-get install -y -q "$W/headscale.deb"; CHANGED+="headscale "
  fi
fi
if [ -n "$PORTAL_DOMAIN" ] && [ "$(deb_version authelia)" != "$AUTHELIA_VERSION-1" ]; then
  if $CHECK; then echo "would install authelia $AUTHELIA_VERSION (now: $(deb_version authelia || true))"; WOULD=1
  else
    u=https://github.com/authelia/authelia/releases/download/v$AUTHELIA_VERSION
    fetch "$u/authelia_$AUTHELIA_VERSION-1_$ARCH.deb" "$W/authelia.deb" "$u/checksums.sha256"
    apt-get install -y -q "$W/authelia.deb"; CHANGED+="authelia "
  fi
fi
if ! command -v tailscale >/dev/null; then
  if $CHECK; then echo "would install tailscale (its own package source)"; WOULD=1
  else
    install -d -m 755 /usr/share/keyrings
    . /etc/os-release
    fetch "https://pkgs.tailscale.com/stable/ubuntu/$VERSION_CODENAME.noarmor.gpg" /usr/share/keyrings/tailscale-archive-keyring.gpg
    fetch "https://pkgs.tailscale.com/stable/ubuntu/$VERSION_CODENAME.tailscale-keyring.list" /etc/apt/sources.list.d/tailscale.list
    apt-get update -q; apt-get install -y -q tailscale
  fi
fi
SC=/opt/signal/signal-cli-$SIGNAL_CLI_VERSION
if [ ! -x "$SC/bin/signal-cli" ]; then
  if $CHECK; then echo "would install signal-cli $SIGNAL_CLI_VERSION in /opt/signal"; WOULD=1
  else
    fetch "https://github.com/AsamK/signal-cli/releases/download/v$SIGNAL_CLI_VERSION/signal-cli-$SIGNAL_CLI_VERSION.tar.gz" "$W/signal-cli.tar.gz"
    install -d -m 755 /opt/signal; tar -C /opt/signal -xzf "$W/signal-cli.tar.gz"; chown -R root:root "$SC"
    [ "$ARCH" = amd64 ] || note "signal-cli ships Signal's native library for amd64 only. On $ARCH build libsignal_jni.so and add it like signal-cli-wrapper does."
  fi
fi
if [ "$(readlink /usr/local/libexec/signal-cli 2>/dev/null)" != "$SC/bin/signal-cli" ]; then
  if $CHECK; then echo "would link /usr/local/libexec/signal-cli to $SC"; WOULD=1
  else ln -sfn "$SC/bin/signal-cli" /usr/local/libexec/signal-cli; CHANGED+="qwen-signal-remote "; fi
fi

# ---------------------------------------------------------------------------------------------------------------------------
step "Signal bridge, memory tool, chat page logins, memory backup"
if ! getent passwd signal-bridge >/dev/null; then
  if $CHECK; then echo "would create the system user signal-bridge"; WOULD=1
  else useradd --system --home-dir /var/lib/signal-bridge --shell /usr/sbin/nologin signal-bridge; fi
fi
sb=signal-bridge; getent group signal-bridge >/dev/null || sb=root   # (check mode before the user exists)
dir /var/lib/signal-bridge 700 "$sb" "$sb"
# qwen-memory-web.service names the last one in ReadWritePaths: without it systemd cannot start the unit
for d in .local .local/share .local/share/qwen-signal; do dir /var/lib/signal-bridge/$d 700 "$sb" "$sb"; done
dir /etc/qwen-calendar.d 750 root "$sb"
dir /var/lib/qwen-web-adduser 755 root root
dir /var/lib/qwen-web-adduser/requests 700 "$sb" "$sb"
dir /var/lib/qwen-web-adduser/results 750 root "$sb"
for f in signal-bridge memory-tool web-adduser; do
  put "$Q/$f" /usr/local/libexec/$f 755 root root $([ $f = signal-bridge ] && echo qwen-signal-remote) $([ $f = memory-tool ] && echo qwen-memory-web)
done
put "$Q/signal-link" /usr/local/sbin/signal-link 755 root root
put "$Q/qwen-memory-backup" /usr/local/sbin/qwen-memory-backup 755 root root
sed -e "s/^OWNER=.*/OWNER=\${OWNER:-$OWNER}            # the Headscale user your own devices belong to/" \
    -e "s/^KEEP=.*/KEEP=\" $LAPTOP_NAME $SERVER_NAME \"          # devices that \"remove\" must not touch: the computer with the model, the server itself/" \
    "$Q/new-device/add-device" > "$W/add-device"
put "$W/add-device" /usr/local/sbin/add-device 755 root root
put "$T/model-page.sh" /usr/local/sbin/model-page 755 root root
for u in qwen-signal-remote.service qwen-memory-web.service web-adduser.service web-adduser.path qwen-memory-backup.service qwen-memory-backup.timer; do
  put "$Q/$u" /etc/systemd/system/$u 644 root root daemon-reload "${u%.*}"
done
if [ -n "$PORTAL_DOMAIN" ]; then
  printf '[Service]\nEnvironment=MEMORY_TOOL_ORIGINS=https://%s MEMORY_TOOL_HOST=%s\n' "$PORTAL_DOMAIN" "$PORTAL_DOMAIN" > "$W/origin.conf"
  put "$W/origin.conf" /etc/systemd/system/qwen-memory-web.service.d/origin.conf 644 root root daemon-reload qwen-memory-web
fi

# ---------------------------------------------------------------------------------------------------------------------------
step "Speech for the chat page"
SP=/opt/qwen-speech; WHISPER_VERSION=1.9.6; PIPER="piper-tts==1.9.2 onnxruntime==1.32.0 av==19.1.0"
if [ "$SPEECH" = no ]; then echo "off (SPEECH=no)"
else
  dir $SP 755 root root
  if [ "$(cat $SP/whisper.version 2>/dev/null)" != "$WHISPER_VERSION" ]; then
    if $CHECK; then echo "would build whisper.cpp $WHISPER_VERSION for this processor"; WOULD=1
    else
      echo "building whisper.cpp $WHISPER_VERSION for this processor (some minutes) ..."
      fetch "https://github.com/ggml-org/whisper.cpp/archive/refs/tags/v$WHISPER_VERSION.tar.gz" "$W/whisper.tar.gz"
      mkdir "$W/whisper"; tar -C "$W/whisper" --strip-components=1 -xzf "$W/whisper.tar.gz"
      # GGML_NATIVE: uses the SIMD instructions this processor has; after moving to another one delete whisper.version
      { cmake -S "$W/whisper" -B "$W/whisper/build" -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF -DGGML_NATIVE=ON -DGGML_OPENMP=OFF \
          -DWHISPER_BUILD_TESTS=OFF -DWHISPER_BUILD_SERVER=OFF \
        && nice cmake --build "$W/whisper/build" --target whisper-cli -j2; } >"$W/whisper.log" 2>&1 \
        || { tail -5 "$W/whisper.log"; die "whisper.cpp could not be built."; }
      install -m 755 "$W/whisper/build/bin/whisper-cli" $SP/whisper-cli; echo "$WHISPER_VERSION" > $SP/whisper.version
    fi
  fi
  if [ "$(cat $SP/piper.version 2>/dev/null)" != "$PIPER" ]; then
    if $CHECK; then echo "would install $PIPER in $SP/venv"; WOULD=1
    else
      python3 -m venv $SP/venv; $SP/venv/bin/pip install -q --only-binary :all: $PIPER || die "Piper could not be installed."
      echo "$PIPER" > $SP/piper.version; CHANGED+="qwen-speech "
    fi
  fi
  while read -r sum url; do
    f=$SP/${url##*/}; [ -e "$f" ] && continue
    if $CHECK; then echo "would download $f"; WOULD=1; continue; fi
    fetch "$url" "$W/model"; [ "$(sha256sum "$W/model" | cut -d' ' -f1)" = "$sum" ] || die "checksum does not match: $url"
    install -m 644 "$W/model" "$f"; echo "wrote $f"
  done < "$T/speech-models.txt"
  put "$Q/speech-tool" /usr/local/libexec/speech-tool 755 root root qwen-speech
  put "$Q/qwen-speech.service" /etc/systemd/system/qwen-speech.service 644 root root daemon-reload qwen-speech
  printf '[Service]\nEnvironment=SPEECH_TOOL_ORIGINS=https://%s\n' "$PORTAL_DOMAIN" > "$W/speech-origin.conf"
  put "$W/speech-origin.conf" /etc/systemd/system/qwen-speech.service.d/origin.conf 644 root root daemon-reload qwen-speech
fi

# ---------------------------------------------------------------------------------------------------------------------------
step "Headscale (private network)"
export HEADSCALE_DOMAIN PORTAL_DOMAIN TAILNET_DOMAIN LAPTOP_NAME SERVER_NAME OWNER LOGIN_TITLE
[ -n "$PUBLIC_IPV4" ] || PUBLIC_IPV4=$(ip -4 -o addr show scope global | awk '$2 !~ /^tailscale/ { sub(/\/.*/, "", $4); print $4; exit }')
[ -n "$PUBLIC_IPV6" ] || PUBLIC_IPV6=$(ip -6 -o addr show scope global | awk '$2 !~ /^tailscale/ { sub(/\/.*/, "", $4); print $4; exit }')
export PUBLIC_IPV4 PUBLIC_IPV6
render "$T/headscale.yaml.in" "$W/headscale.yaml"
hs=headscale; getent group headscale >/dev/null || hs=root
put "$W/headscale.yaml" /etc/headscale/config.yaml 644 root root headscale
# addresses in the network come from Headscale itself; a device that has not joined yet is left out of the rules
node_ips() {
  headscale nodes list -o json 2>/dev/null | python3 -c '
import ipaddress, json, sys
for n in json.load(sys.stdin) or []:
    if (n.get("given_name") or n.get("name")) == sys.argv[1]:
        ips = n.get("ip_addresses") or []
        print(next((i for i in ips if ipaddress.ip_address(i).version == 4), ""), next((i for i in ips if ipaddress.ip_address(i).version == 6), ""))
        break' "$1" 2>/dev/null || true
}
read -r LAPTOP_IP LAPTOP_IP6 <<<"$(node_ips "$LAPTOP_NAME")" || true
read -r SERVER_IP SERVER_IP6 <<<"$(node_ips "$SERVER_NAME")" || true
export LAPTOP_IP LAPTOP_IP6 SERVER_IP SERVER_IP6
render "$T/acl.hujson.in" "$W/acl.hujson"
# leave out the lines of devices that are not in the network yet
python3 - "$W/acl.hujson" <<'PY'
import re, sys
s = open(sys.argv[1]).read().split("\n")
gone = {m.group(1) for l in s for m in [re.match(r'\s*"([\w-]+)": "/(32|128)",', l)] if m}
keep = [l for l in s if not re.match(r'\s*"[\w-]+": "/(32|128)",', l)
        and not any(re.search(r'"%s(:\d+)?"' % re.escape(g), l) for g in gone)]
open(sys.argv[1], "w").write("\n".join(keep))
PY
put "$W/acl.hujson" /etc/headscale/acl.hujson 640 $hs $hs headscale
[ -n "$LAPTOP_IP" ] || note "The laptop ($LAPTOP_NAME) is not in the network yet. Join it (install-laptop.sh), then run this again: the access rules and the chat page need its address."

# ---------------------------------------------------------------------------------------------------------------------------
if [ -n "$PORTAL_DOMAIN" ]; then
  step "Login portal and chat page"
  # take over the secrets of an existing setup, otherwise make new ones
  A=/etc/authelia/configuration.yml
  export JWT_SECRET; JWT_SECRET=$(secret authelia-jwt "$(yaml_get $A identity_validation.reset_password.jwt_secret)")
  export SESSION_SECRET; SESSION_SECRET=$(secret authelia-session "$(yaml_get $A session.secret)")
  export STORAGE_KEY; STORAGE_KEY=$(secret authelia-storage "$(yaml_get $A storage.encryption_key)")
  old_inner=$(grep -ohE 'X-Gate-Inner "[0-9a-f]{32}"' /etc/caddy/sites/model-page.caddy* 2>/dev/null | head -1 | grep -oE '[0-9a-f]{32}' || true)
  export GATE_INNER; GATE_INNER=$(secret gate-inner "$old_inner"); GATE_INNER=${GATE_INNER:0:32}
  if [ -n "$SMTP_ADDRESS" ]; then
    NOTIFIER=$(printf '  smtp:\n    address: %s\n    username: %s\n    sender: "%s"\n    subject: "[%s] {title}"' \
      "$SMTP_ADDRESS" "$SMTP_USER" "${SMTP_SENDER:-$LOGIN_TITLE <$SMTP_USER>}" "$LOGIN_TITLE")
    [ -s /etc/authelia/smtp_password ] || note "Put the e-mail password into /etc/authelia/smtp_password (owner authelia, mode 600), then: systemctl restart authelia"
  else
    NOTIFIER=$'  filesystem:\n    filename: /var/lib/authelia/notification.txt'
  fi
  export NOTIFIER
  render "$T/authelia.yml.in" "$W/authelia.yml"
  au=authelia; getent group authelia >/dev/null || au=root
  put "$W/authelia.yml" $A 640 $au $au authelia
  if [ -n "$SMTP_ADDRESS" ]; then
    printf '[Service]\nEnvironment=AUTHELIA_NOTIFIER_SMTP_PASSWORD_FILE=/etc/authelia/smtp_password\n' > "$W/smtp.conf"
    put "$W/smtp.conf" /etc/systemd/system/authelia.service.d/smtp.conf 600 root root daemon-reload authelia
  fi
  # the first login
  if [ ! -e /etc/authelia/users_database.yml ]; then
    if $CHECK; then echo "would create the first login $ADMIN_LOGIN"; WOULD=1
    else
      echo "Password for the chat page login $ADMIN_LOGIN (at least 12 characters, not shown):"
      read -r -s pw; echo; [ ${#pw} -ge 12 ] || die "password too short."
      hash=$(authelia crypto hash generate argon2 --password "$pw" | sed -n 's/^Digest: //p'); unset pw
      [ -n "$hash" ] || die "authelia could not hash the password."
      ADMIN_LOGIN=$ADMIN_LOGIN ADMIN_EMAIL=$ADMIN_EMAIL ADMIN_DISPLAY_NAME=$ADMIN_DISPLAY_NAME HASH=$hash python3 -c '
import os, yaml
u = {"users": {os.environ["ADMIN_LOGIN"]: {"displayname": os.environ["ADMIN_DISPLAY_NAME"], "password": os.environ["HASH"],
     "email": os.environ["ADMIN_EMAIL"], "groups": []}}}
print("# Logins of the chat page. New ones: ask the model there (add_user, administrator only).")
print(yaml.safe_dump(u, sort_keys=False), end="")' > "$W/users.yml"
      install -m 600 -o $au -g $au "$W/users.yml" /etc/authelia/users_database.yml; echo "wrote /etc/authelia/users_database.yml"
      CHANGED+="authelia "
    fi
  fi
  if [ ! -e /etc/qwen-memory-web.conf ]; then
    { echo "# web login name = Signal ID (see /usr/local/libexec/memory-tool)"
      [ -n "$SIGNAL_ADMIN" ] && echo "$ADMIN_LOGIN = $SIGNAL_ADMIN"; } > "$W/memory-web.conf"
    put "$W/memory-web.conf" /etc/qwen-memory-web.conf 640 root "$sb"
  fi
  # Caddy: the chat page site (kept switched off if model-page off did that)
  [ -n "$LAPTOP_IP" ] || LAPTOP_IP=$LAPTOP_NAME.$TAILNET_DOMAIN
  export LAPTOP_IP
  render "$T/model-page.caddy.in" "$W/model-page.caddy"
  dir /etc/caddy/sites 750 root caddy; dir /etc/caddy/model-page 755 root root
  site=/etc/caddy/sites/model-page.caddy; [ -e $site.off ] && [ ! -e $site ] && site=$site.off
  put "$W/model-page.caddy" $site 640 root caddy caddy
  for f in index.html button.html service-worker.js; do put "$T/model-page/$f" /etc/caddy/model-page/$f 644 root root caddy; done
  # the speech button only where speech is on; index.html always includes the file
  if [ "$SPEECH" = yes ]; then cp "$T/model-page/speech.html" "$W/speech.html"; else : > "$W/speech.html"; fi
  put "$W/speech.html" /etc/caddy/model-page/speech.html 644 root root caddy
  for f in portal.html portal-extra.html setup.html; do put "$T/model-page/$f" /etc/caddy/model-page/$f 640 root caddy caddy; done
fi

step "Caddy"
render "$T/Caddyfile.in" "$W/Caddyfile"
put "$W/Caddyfile" /etc/caddy/Caddyfile 640 root caddy caddy

# ---------------------------------------------------------------------------------------------------------------------------
# Firewall (ufw): incoming only what this server offers. Rules of your own stay; nothing is ever removed here.
ssh_ports() {   # where SSH really listens, so that switching the firewall on cannot lock you out
  { ss -Htlnp 2>/dev/null | awk '/"sshd"/ { sub(/.*:/, "", $4); print $4 }'
    sshd -T 2>/dev/null | awk '$1 == "port" { print $2 }'
    set -- ${SSH_CONNECTION:-}; echo "${4:-}"; } | grep -E '^[0-9]+$' | sort -un || true
}
other_ports() {   # ports open to the outside that belong to none of our programs and have no rule: "PORT/PROTO (program)"
  ss -Htulnp 2>/dev/null | awk '$5 !~ /^(127\.|\[::1\]|\[::ffff:127\.)/ && $5 !~ /%(lo|tailscale)/ && !/"(sshd|caddy|headscale|authelia|tailscaled)"/ {
    p = $5; sub(/.*:/, "", p); if ($1 == "udp" && (p == 68 || p == 546)) next      # DHCP client
    n = $0; if (!sub(/.*users:\(\("/, "", n)) n = "?"; sub(/".*/, "", n); print p "/" $1 " (" n ")" }' | sort -u |
  while read -r p n; do has_rule "$p" || has_rule "${p%/*}" || echo "$p $n"; done
}
has_rule() { grep -qE "^ufw allow $1( |\$)" <<<"$rules"; }
allow() {   # allow "RULE" "COMMENT"
  has_rule "$1" && return 0
  if $CHECK; then echo "would allow $1 ($2)"; WOULD=1; else ufw allow $1 comment "$2" >/dev/null; echo "allowed $1 ($2)"; fi
}
step "Firewall"
if [ "$FIREWALL" = no ]; then echo "FIREWALL=no: left alone"
elif ! command -v ufw >/dev/null; then echo "would set up ufw"; WOULD=1       # (check mode before the package exists)
else
  rules=$(ufw show added 2>/dev/null || true); ssh=$(ssh_ports)
  for p in ${ssh:-22}; do allow "$p/tcp" SSH; done
  allow 80/tcp "Caddy HTTP, certificates"; allow 443/tcp "Caddy HTTPS"; allow 443/udp "Caddy HTTP/3"
  allow 3478/udp "Headscale STUN"; allow 41641/udp "Tailscale direct"
  allow "in on tailscale0" "tailnet, limited by the Headscale ACL"
  if LC_ALL=C ufw status | grep -q '^Status: active'; then echo "on"
  else
    other=$(other_ports)
    if [ -n "$other" ]; then
      echo "not switched on, see the end"
      note "The firewall is off: it would cut off $(paste -sd, <<<"$other" | sed 's/,/, /g'). Allow what should stay open (ufw allow PORT/tcp) or stop it, then run this again. FIREWALL=no in $CONF leaves the firewall alone."
    elif $CHECK; then echo "would switch the firewall on"; WOULD=1
    else ufw --force enable >/dev/null; echo "switched on (off again: ufw disable, and FIREWALL=no in $CONF)"; fi
  fi
fi

# ---------------------------------------------------------------------------------------------------------------------------
if [ ! -e /etc/qwen-signal.conf ]; then
  L=${LAPTOP_IP:-$LAPTOP_NAME.$TAILNET_DOMAIN}
  { echo "# the laptop with the model, through the tailnet"; echo "QWEN_URL=http://$L:8080"; echo "SEARCH_URL=http://$L:8090/search-tool"
    echo; echo "# the only Signal account that may add people (/adduser)"; echo "SIGNAL_ADMIN=$SIGNAL_ADMIN"; } > "$W/qwen-signal.conf"
  put "$W/qwen-signal.conf" /etc/qwen-signal.conf 644 root root qwen-signal-remote
fi
if [ -n "$BACKUP_READER" ]; then
  printf '# group that may read the encrypted copies (qwen-memory-pull on the laptop logs in as one of its members)\nREADER=%s\n' "$BACKUP_READER" > "$W/backup.conf"
  put "$W/backup.conf" /etc/qwen-memory-backup.conf 644 root root
fi
[ -s /etc/qwen-memory-backup.pub ] || note "No memory backup yet: make a key pair on the laptop (age-keygen -o ~/.config/qwen-memory/backup-key.txt) and put its public key (the age1... line) into /etc/qwen-memory-backup.pub here, then run this again."

# ---------------------------------------------------------------------------------------------------------------------------
if $CHECK; then
  echo; [ $WOULD = 0 ] && echo "Everything is up to date." || echo "Run without --check to apply the changes above."
  for n in "${NOTES[@]}"; do echo "- $n"; done; exit 0
fi

step "Services"
[[ $CHANGED == *" daemon-reload "* ]] && systemctl daemon-reload
if ! caddy validate --adapter caddyfile --config /etc/caddy/Caddyfile >"$W/validate.log" 2>&1; then
  tail -5 "$W/validate.log"
  if [ -d "$BK/etc/caddy" ]; then cp -a "$BK/etc/caddy/." /etc/caddy/; echo "Caddy's files were put back as they were."; fi
  die "Caddy does not accept the new configuration (see above)."
fi
on() { systemctl enable -q "$@"; }
on caddy headscale tailscaled qwen-memory-web web-adduser.path qwen-signal-remote
[ -s /etc/qwen-memory-backup.pub ] && on qwen-memory-backup.timer
if [ -n "$PORTAL_DOMAIN" ] && [ -e /etc/caddy/sites/model-page.caddy ]; then on authelia; fi
if [ "$SPEECH" = yes ]; then on qwen-speech
elif systemctl is-enabled -q qwen-speech 2>/dev/null; then systemctl disable -q --now qwen-speech; echo "speech is off"; fi
for u in caddy headscale authelia qwen-memory-web qwen-speech qwen-signal-remote qwen-memory-backup web-adduser; do
  [[ $CHANGED == *" $u "* ]] || { systemctl is-enabled -q $u 2>/dev/null && ! systemctl is-active -q $u && [[ $u != web-adduser && $u != qwen-memory-backup ]] && systemctl start $u; continue; }
  case $u in
    caddy) systemctl is-active -q caddy && systemctl reload caddy || systemctl restart caddy ;;
    authelia) systemctl is-enabled -q authelia && systemctl restart authelia ;;
    web-adduser|qwen-memory-backup) ;;   # started by their path/timer
    qwen-signal-remote) systemctl restart qwen-signal-remote; echo "(the bridge restarted: the current Signal conversations start over; the memory stays)" ;;
    *) systemctl restart $u ;;
  esac
  echo "restarted $u"
done
systemctl start web-adduser.path tailscaled
[ -s /etc/qwen-memory-backup.pub ] && systemctl start qwen-memory-backup.timer

# this server joins its own network (needs the certificate for HEADSCALE_DOMAIN, so Caddy must be reachable on 80 and 443)
if ! tailscale status >/dev/null 2>&1; then
  headscale users list -o json 2>/dev/null | grep -q "\"name\": *\"$OWNER\"" || headscale users create "$OWNER" >/dev/null
  uid=$(headscale users list -o json | python3 -c 'import json,sys; print(next(u["id"] for u in json.load(sys.stdin) if u["name"] == sys.argv[1]))' "$OWNER")
  key=$(headscale preauthkeys create --user "$uid" --expiration 10m -o json | python3 -c 'import json,sys; print(json.load(sys.stdin)["key"])')
  for i in 1 2 3 4 5 6; do
    tailscale up --login-server "https://$HEADSCALE_DOMAIN" --authkey "$key" --hostname "$SERVER_NAME" --accept-dns=true && break
    echo "waiting for the certificate of $HEADSCALE_DOMAIN ..."; sleep 10
  done
  tailscale status >/dev/null 2>&1 && echo "This server joined the network as $SERVER_NAME. Run this script once more to put its address into the access rules." \
    || note "This server could not join its own network: are $HEADSCALE_DOMAIN and ports 80/443 reachable?"
fi

echo; echo "Done. Old copies of changed files: $BK"
for n in "${NOTES[@]}"; do echo "- $n"; done
if [ ! -d /var/lib/signal-bridge/.local/share/signal-cli/data ]; then
  echo "- Signal: run signal-link here and scan the QR code with Signal on your phone (Settings > Linked devices)."
fi
echo "- New device for the network: add-device (yours) or add-device new NAME (someone else's)."
