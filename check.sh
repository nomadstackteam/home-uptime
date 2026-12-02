#!/usr/bin/env bash
# Внешний аптайм-монитор продов, которые хостятся дома.
# Запускается из GitHub Actions — то есть ВНЕ дома: при падении домашнего канала
# домашняя сигнализация молчит вместе с продом, а этот монитор — нет.
#
# Логика на прогон:
#   • каждый URL — до 2 попыток (пауза 20 с); «жив» = HTTP 200–399;
#   • упал THRESHOLD прогонов подряд → одно сообщение со списком лежащих + сверка с узлами РФ (check-host);
#   • поднялся после алерта → «✅ снова отвечает, лежало N мин»;
#   • MODE=heartbeat → еженедельное «монитор жив» (если оно не пришло — умер сам монитор).
# Состояние — файл $STATE, строка на URL: «url fails since alerted».
# Каналы: MAX + Telegram (токены и получатели — в Secrets репо).
set -uo pipefail
cd "$(dirname "$0")"

SITES=(
  "https://xn--80aa3aofn.xn--p1ai/|опаска.рф"
  "https://xn--80aa3aofn.xn--p1ai/book/opaska|опаска.рф/book/opaska"
  "https://bukety.shop/|bukety.shop"
)
THRESHOLD=${THRESHOLD:-2}
STATE=${STATE:-state/status}
MODE=${MODE:-check}          # check | heartbeat
FAKE_DOWN=${FAKE_DOWN:-}     # тест: подстрока URL или «all» — считать лежащим без запроса
RUN_URL=${RUN_URL:-}
CA=ca/russian_trusted_root_ca.pem
NOW=$(date +%s)

# --- проба одного URL: печатает «up» или причину падения ---
probe() {
  local url=$1 code i
  if [ -n "$FAKE_DOWN" ] && { [ "$FAKE_DOWN" = all ] || [[ $url == *"$FAKE_DOWN"* ]]; }; then
    echo "тест: помечен лежащим"; return
  fi
  for i in 1 2; do
    code=$(curl -s -o /dev/null -m 15 --connect-timeout 10 -w '%{http_code}' "$url")
    if [ "$code" -ge 200 ] && [ "$code" -lt 400 ]; then echo up; return; fi
    [ "$i" = 1 ] && sleep 20
  done
  [ "$code" = 000 ] && echo "таймаут" || echo "HTTP $code"
}

# --- сверка с узлами РФ на check-host: печатает «ok/всего» или «?» ---
ru_check() {
  local id res
  id=$(curl -s -m 15 -H 'Accept: application/json' \
    "https://check-host.net/check-http?host=$1&node=ru1.node.check-host.net&node=ru2.node.check-host.net&node=ru3.node.check-host.net" \
    | jq -r '.request_id // empty' 2>/dev/null)
  [ -z "$id" ] && { echo "?"; return; }
  for _ in 1 2 3 4; do           # узлы отвечают не сразу: null = ещё проверяет
    sleep 10
    res=$(curl -s -m 15 -H 'Accept: application/json' "https://check-host.net/check-result/$id")
    [ "$(jq '[.[] | select(. == null)] | length' <<<"$res" 2>/dev/null)" = 0 ] && break
  done
  res=$(jq -r '[.[] | select(. != null)] as $d | "\([$d[] | select(.[0][0] == 1)] | length)/\($d | length)"' <<<"$res" 2>/dev/null)
  case $res in ""|*/0) echo "?" ;; *) echo "$res" ;; esac
}

# --- отправка: MAX + Telegram; ошибка канала → run красный (GitHub пришлёт письмо) ---
SEND_FAILED=0
send() {
  local text=$1 out code
  out=$(jq -n --arg t "$text" '{text: $t}' | curl -s -m 30 --cacert "$CA" -X POST \
    -H "Authorization: $MAX_BOT_TOKEN" -H 'Content-Type: application/json' \
    "https://platform-api2.max.ru/messages?user_id=$MAX_USER_ID&disable_link_preview=true" \
    -d @- -w '\n%{http_code}')
  code=${out##*$'\n'}
  if [ "$code" = 200 ]; then echo "MAX: отправлено"
  else echo "::error::MAX не принял: HTTP $code $(head -c 300 <<<"${out%$'\n'*}")"; SEND_FAILED=1; fi

  out=$(curl -s -m 20 -X POST "https://api.telegram.org/bot$TG_BOT_TOKEN/sendMessage" \
    --data-urlencode "chat_id=$TG_CHAT_ID" --data-urlencode "text=$text" -d disable_web_page_preview=true)
  if [ "$(jq -r '.ok' <<<"$out" 2>/dev/null)" = true ]; then echo "Telegram: отправлено"
  else echo "::error::Telegram не принял: $(jq -r '.description // "нет ответа"' <<<"$out" 2>/dev/null)"; SEND_FAILED=1; fi
}

# --- прежнее состояние ---
declare -A FAILS SINCE ALERTED
if [ -f "$STATE" ]; then
  while read -r u f s a; do FAILS[$u]=$f; SINCE[$u]=$s; ALERTED[$u]=$a; done < "$STATE"
fi

new_down=() recovered=() summary=()
: > "$STATE.new"
for entry in "${SITES[@]}"; do
  url=${entry%%|*} name=${entry#*|}
  f=${FAILS[$url]:-0} s=${SINCE[$url]:-0} a=${ALERTED[$url]:-0}
  r=$(probe "$url")
  if [ "$r" = up ]; then
    echo "OK   $name"
    summary+=("✅ $name")
    if [ "$a" = 1 ]; then recovered+=("• $name — лежало ~$(( (NOW - s) / 60 )) мин"); fi
    f=0 s=0 a=0
  else
    f=$((f + 1)); [ "$s" = 0 ] && s=$NOW
    echo "FAIL $name — $r (подряд: $f)"
    summary+=("🔴 $name — $r")
    if [ "$f" -ge "$THRESHOLD" ] && [ "$a" = 0 ]; then new_down+=("• $name — $r|$url"); a=1; fi
  fi
  echo "$url $f $s $a" >> "$STATE.new"
done
mv "$STATE.new" "$STATE"

prefix=""; [ -n "$FAKE_DOWN" ] && prefix="🧪 ТЕСТ монитора. "

if [ ${#new_down[@]} -gt 0 ]; then
  lines=$(for d in "${new_down[@]}"; do echo "${d%|*}"; done)
  first_url=${new_down[0]##*|}
  ru=$(ru_check "$first_url")
  echo "check-host РФ ($first_url): $ru"
  case $ru in
    "?")    ru_line="Сверка с узлами РФ (check-host) не удалась." ;;
    0/*)    ru_line="Из РФ тоже не открывается ($ru узлов check-host) — лежит для всех. Скорее всего, дом/провайдер." ;;
    *)      ru_line="⚠️ Из РФ открывается ($ru узлов check-host) — возможно, сломан только путь GitHub → дом, клиенты заходят." ;;
  esac
  send "${prefix}🔴 Прод недоступен снаружи ($THRESHOLD прогона подряд)
$lines

$ru_line
Порядок действий — «Инциденты инфры», запись 02.12.2026.
${RUN_URL}"
fi

if [ ${#recovered[@]} -gt 0 ]; then
  send "✅ Прод снова отвечает снаружи
$(printf '%s\n' "${recovered[@]}")"
fi

if [ "$MODE" = heartbeat ]; then
  send "🟢 Монитор продов жив (еженедельная проверка связи).
$(printf '%s\n' "${summary[@]}")
Если в понедельник это сообщение не пришло — умер сам монитор: github.com/nomadstackteam/home-uptime/actions"
fi

exit "$SEND_FAILED"
