# home-uptime — внешний аптайм-монитор

Проверяет снаружи (раннеры GitHub Actions) доступность сайтов:

- `https://опаска.рф/` и `https://опаска.рф/book/opaska` (punycode `xn--80aa3aofn.xn--p1ai`)
- `https://bukety.shop/`

## Как работает

- Расписание `*/5 * * * *` (GitHub может задерживать прогоны на 5–15 мин под нагрузкой).
- Каждый URL — до 2 попыток с паузой 20 с; «жив» = HTTP 200–399.
- Упал **2 прогона подряд** → одно сообщение со списком лежащих + сверка с 3 узлами РФ на check-host.net:
  `0/3` — лежит для всех; `≥1/3` — вероятно, сломан только путь от GitHub до сайта.
- Поднялся после алерта → «✅ снова отвечает, лежало ~N мин».
- По понедельникам в 10:02 МСК — «🟢 монитор жив» + `enable` workflow (GitHub усыпляет расписание
  публичного репо после 60 дней без активности). **Не пришло в понедельник — умер сам монитор.**
- Каналы: MAX и Telegram. Ошибка отправки → прогон красный.
- Состояние — файл `status` в ветке `state` (коммит только при изменении). История ветки = журнал падений.

## Секреты репо

`MAX_BOT_TOKEN`, `MAX_USER_ID`, `TG_BOT_TOKEN`, `TG_CHAT_ID`.
`ca/russian_trusted_root_ca.pem` — публичный корневой сертификат Минцифры (API MAX работает на нём).

## Команды

```bash
# выключить / включить монитор
gh workflow disable uptime.yml -R nomadstackteam/home-uptime
gh workflow enable uptime.yml -R nomadstackteam/home-uptime

# тест: пометить лежащим (2 раза подряд → алерт), потом обычный прогон → «восстановилось»
gh workflow run uptime.yml -R nomadstackteam/home-uptime -f fake_down=all
gh workflow run uptime.yml -R nomadstackteam/home-uptime

# «монитор жив» вручную
gh workflow run uptime.yml -R nomadstackteam/home-uptime -f heartbeat=true

# последние прогоны и текущее состояние
gh run list -R nomadstackteam/home-uptime -L 5
gh api "repos/nomadstackteam/home-uptime/contents/status?ref=state" --jq .content | base64 -d
```

Добавить сайт — строка в массив `SITES` в `check.sh` (`url|подпись`).
