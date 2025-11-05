#!/bin/sh
# OpenWrt IPv6 toggle (без бэкапов): disable/enable/status + интерактивное меню
# Работает в ash, без внешних зависимостей

set -eu

# --- проверка прав root ---
[ "$(id -u)" -eq 0 ] || { echo "Требуются права root"; exit 1; }

# --- helpers ---
say() { echo "$@"; }

prompt_read() {
  # usage: prompt_read VAR "message"
  var="$1"; shift
  [ $# -gt 0 ] && printf "%s" "$*"
  # сначала пытаемся читать с /dev/tty, если нет — со stdin
  if read "$var" </dev/tty 2>/dev/null; then
    return 0
  else
    read "$var" 2>/dev/null || true
  fi
}

# Авто-commit по «пакету», вырезаем из ключа до первой точки: network.lan.ipv6 -> network
_uci_pkg_from_key() {
  key="$1"
  echo "${key%%.*}"
}

uci_set() {
  # ожидается синтаксис: uci_set network.lan.ipv6='0'
  key="${1%%=*}"
  pkg="$(_uci_pkg_from_key "$key")"
  uci set "$1" && uci commit "$pkg" || return 1
}

uci_del() {
  # ожидается синтаксис: uci_del network.globals.ula_prefix
  key="$1"
  pkg="$(_uci_pkg_from_key "$key")"
  uci -q delete "$key" 2>/dev/null && uci commit "$pkg" || true
}

apply_sysctl_disable_ipv6() {
  # runtime
  sysctl -w net.ipv6.conf.all.disable_ipv6=1 >/dev/null 2>&1 || true
  [ -e /proc/sys/net/ipv6/conf/all/disable_ipv6 ] && echo 1 > /proc/sys/net/ipv6/conf/all/disable_ipv6 || true
  sysctl -w net.ipv6.conf.default.disable_ipv6=1 >/dev/null 2>&1 || true
  sysctl -w net.ipv6.conf.lo.disable_ipv6=1 >/dev/null 2>&1 || true
  # persist: наш тегированный блок
  touch /etc/sysctl.conf
  sed -i '/# ipv6-toggle begin/,/# ipv6-toggle end/d' /etc/sysctl.conf
  cat >> /etc/sysctl.conf <<'EOT'
# ipv6-toggle begin
net.ipv6.conf.all.disable_ipv6=1
net.ipv6.conf.default.disable_ipv6=1
net.ipv6.conf.lo.disable_ipv6=1
# ipv6-toggle end
EOT
}

apply_sysctl_enable_ipv6() {
  sysctl -w net.ipv6.conf.all.disable_ipv6=0 >/dev/null 2>&1 || true
  [ -e /proc/sys/net/ipv6/conf/all/disable_ipv6 ] && echo 0 > /proc/sys/net/ipv6/conf/all/disable_ipv6 || true
  sysctl -w net.ipv6.conf.default.disable_ipv6=0 >/dev/null 2>&1 || true
  sysctl -w net.ipv6.conf.lo.disable_ipv6=0 >/dev/null 2>&1 || true
  [ -f /etc/sysctl.conf ] && sed -i '/# ipv6-toggle begin/,/# ipv6-toggle end/d' /etc/sysctl.conf || true
}

status_ipv6() {
  say "==== IPv6 статус ===="
  printf "odhcpd: "
  /etc/init.d/odhcpd enabled >/dev/null 2>&1 && echo enabled || echo disabled

  v="$(uci -q get dhcp.@dnsmasq[0].filter_aaaa 2>/dev/null || echo 0)"
  echo "dnsmasq.filter_aaaa: $v"

  echo "sysctl:"
  sysctl net.ipv6.conf.all.disable_ipv6 2>/dev/null || true
  sysctl net.ipv6.conf.default.disable_ipv6 2>/dev/null || true
  sysctl net.ipv6.conf.lo.disable_ipv6 2>/dev/null || true

  echo "UCI:"
  uci -q get network.lan.ipv6 2>/dev/null && echo " network.lan.ipv6=$(uci -q get network.lan.ipv6)"
  uci -q get network.wan.ipv6 2>/dev/null && echo " network.wan.ipv6=$(uci -q get network.wan.ipv6)"
  uci -q get network.lan.delegate 2>/dev/null && echo " network.lan.delegate=$(uci -q get network.lan.delegate)"

  echo "network.wan6:"
  uci -q show network.wan6 2>/dev/null || echo " (нет)"
  echo "======================"
}

disable_ipv6() {
  say "-> Отключаю IPv6…"

  # 1. LAN/WAN флаги + отключить раздачу
  uci_set network.lan.ipv6='0'
  uci_set network.wan.ipv6='0'
  uci_set dhcp.lan.dhcpv6='disabled' 2>/dev/null || true

  # 2. убрать RA/DHCPv6
  uci_del dhcp.lan.dhcpv6
  uci_del dhcp.lan.ra

  # 3. делегирование
  uci_set network.lan.delegate='0'

  # 4. убрать ULA
  uci_del network.globals.ula_prefix

  # 4b. удалить wan6
  if uci -q show network.wan6 >/dev/null 2>&1; then
    uci delete network.wan6 && uci commit network
    say "  удалён интерфейс network.wan6"
  fi

  # 5. odhcpd
  /etc/init.d/odhcpd stop >/dev/null 2>&1 || true
  /etc/init.d/odhcpd disable >/dev/null 2>&1 || true

  # 7. sysctl off
  apply_sysctl_disable_ipv6

  # 8. dnsmasq фильтр AAAA
  uci_set dhcp.@dnsmasq[0].filter_aaaa='1'
  /etc/init.d/dnsmasq restart >/dev/null 2>&1 || true

  # 6. сеть
  /etc/init.d/network restart

  say "Готово: IPv6 отключён."
}

enable_ipv6() {
  say "-> Включаю IPv6… (без бэкапа, выставляю дефолты)"

  # вернуть флаги
  uci_set network.lan.ipv6='1'
  uci_set network.wan.ipv6='1'
  uci_set network.lan.delegate='1'

  # RA/DHCPv6 на LAN
  uci_set dhcp.lan.ra='server'
  uci_set dhcp.lan.dhcpv6='server'

  # вернуть wan6, если нет
  if ! uci -q show network.wan6 >/dev/null 2>&1; then
    uci set network.wan6='interface'
    uci set network.wan6.proto='dhcpv6'
    uci set network.wan6.ifname='@wan'
    uci set network.wan6.reqaddress='try'
    uci set network.wan6.reqprefix='auto'
    uci commit network
  fi

  # убрать фильтр AAAA
  uci_del dhcp.@dnsmasq[0].filter_aaaa

  # включить odhcpd
  /etc/init.d/odhcpd enable >/dev/null 2>&1 || true
  /etc/init.d/odhcpd start  >/dev/null 2>&1 || true

  # sysctl on
  apply_sysctl_enable_ipv6

  # рестарты
  /etc/init.d/dnsmasq restart >/dev/null 2>&1 || true
  /etc/init.d/network restart

  say "Готово: IPv6 включён."
}

menu_once() {
  status_ipv6
  echo ""
  echo "Выберите действие:"
  echo "  1) Отключить IPv6"
  echo "  2) Включить IPv6"
  echo "  3) Показать статус"
  echo "  4) Выход"
  prompt_read ans "Ваш выбор [1-4]: "
  case "${ans:-}" in
    1) disable_ipv6 ;;
    2) enable_ipv6  ;;
    3) status_ipv6  ;;
    4) exit 0       ;;
    *) echo "Неверный выбор" ;;
  esac
}

menu_loop() {
  while true; do
    menu_once
    echo ""
    prompt_read again "Продолжить? (Y/n): "
    case "${again:-}" in
      n|N) break ;;
      *) : ;;
    esac
  done
}

# --- main ---
case "${1:-}" in
  disable) disable_ipv6 ;;
  enable)  enable_ipv6  ;;
  status)  status_ipv6  ;;
  *)       menu_loop    ;;
esac
