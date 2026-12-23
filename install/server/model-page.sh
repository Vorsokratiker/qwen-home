#!/bin/bash
# Public model page (login portal, chat page, web search): model-page on|off|status
F=/etc/caddy/sites/model-page.caddy
case "$1" in
  on)  [ -e $F.off ] && mv $F.off $F; systemctl enable -q --now authelia && systemctl reload caddy ;;
  off) [ -e $F ] && mv $F $F.off; systemctl reload caddy && systemctl disable -q --now authelia ;;
  status) ;;
  *) echo "usage: model-page on|off|status"; exit 2 ;;
esac
[ -e $F ] && echo "model page: on" || echo "model page: off"
