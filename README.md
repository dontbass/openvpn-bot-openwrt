# 🔐 OpenVPN Bot for OpenWrt

> Telegram-бот для управления клиентами OpenVPN прямо с телефона — без терминала и SSH.

[![OpenWrt](https://img.shields.io/badge/OpenWrt-23.x%20%2F%20FriendlyWrt%2024-00b5e2?style=flat-square&logo=openwrt)](https://openwrt.org)
[![Shell](https://img.shields.io/badge/Shell-ash%20%2F%20sh-89e051?style=flat-square&logo=gnu-bash)](https://wiki.openwrt.org/doc/techref/ash)
[![License](https://img.shields.io/badge/License-MIT-green?style=flat-square)](LICENSE)
[![Telegram Bot API](https://img.shields.io/badge/Telegram%20Bot%20API-v7-2CA5E0?style=flat-square&logo=telegram)](https://core.telegram.org/bots/api)

---

## ✨ Возможности

| Функция | Описание |
|---|---|
| 🧹 Чистый чат | Всё управление — в одном сообщении-меню, которое бот редактирует на месте. Ваши сообщения бот удаляет, в чате остаются только меню и `.ovpn`-файлы |
| ➕ Новый клиент | Создание сертификата и отправка `.ovpn` с инструкцией в подписи к файлу |
| 📄 Конфиг | Повторная выдача конфига кнопкой; старый файл этого клиента в чате заменяется новым |
| 📋 Список | Активные клиенты (по `index.txt`, отозванные не показываются) |
| ❌ Отзыв | С подтверждением; после отзыва файлы конфига удаляются из чата |
| ⚙️ Совместимость | `tls-auth` / `tls-crypt`, `cipher` / `data-ciphers`, `auth`, `compress`, `dev tap` берутся из `server.conf` |
| 🗓 CRL | Выпускается на 10 лет и перевыпускается раз в неделю — истёкший CRL не заблокирует всех клиентов |
| 🔒 Авторизация | Доступ только по Telegram ID (один или несколько администраторов) |

## 📋 Требования

- **OpenWrt 23.x** или **FriendlyWrt 24** (тестировалось на NanoPi R5S)
- Пакеты: `openvpn-openssl`, `openvpn-easy-rsa`, `curl`
- Инициализированная PKI (`/etc/openvpn/pki/`)
- Поднятый OpenVPN сервер

## ⚡ Быстрый старт

```sh
cd /tmp
curl -L https://github.com/dontbass/openvpn-bot-openwrt/archive/refs/heads/main.tar.gz | tar xz
cd openvpn-bot-openwrt-main
sh install.sh
```

Установщик сам определит внешний IP, порт и протокол из `server.conf` и спросит только необходимое:

```
========================================
  OpenVPN Telegram Bot — Установка
========================================

[?] Telegram Bot Token: <токен от @BotFather>
[+] Бот найден: @your_bot_name

[?] Admin ID(s): 123456789
    (узнать свой ID: @userinfobot)

[?] Внешний IP/хост сервера [1.2.3.4]:
[?] Порт OpenVPN [1194]:
[?] Протокол (tcp/udp) [tcp]:

[+] Установка завершена!
```

## 💬 Команды бота

Достаточно `/start` — дальше всё кнопками. Команды тоже работают:

```
/start        — меню
/newclient    — создать клиента
/getclient    — получить конфиг повторно
/listclients  — список активных клиентов
/revoke       — отозвать клиента
/cancel       — отменить ввод имени
```

### Как это выглядит

```
┌─────────────────────────────────┐
│ 🔐 OpenVPN Manager              │
│ Сервер: vpn.example.com:1194    │
│ Активных клиентов: 3            │
│ [ ➕ Новый клиент ]             │
│ [ 📄 Конфиг ] [ 📋 Список ]     │
│ [ ❌ Отозвать ]                 │
└─────────────────────────────────┘
```

➕ → меню превращается в «Отправьте имя» → вы пишете `myphone` (сообщение
сразу удаляется) → ⏳ → приходит `myphone.ovpn` с инструкцией в подписи,
меню опускается под файл.

## 🛠 Управление

```sh
# Статус
/etc/init.d/ovpnbot status

# Перезапуск
/etc/init.d/ovpnbot restart

# Логи
tail -f /var/log/ovpnbot.log

# Обновление бота
curl -L https://raw.githubusercontent.com/dontbass/openvpn-bot-openwrt/main/bot.sh \
  -o /usr/share/ovpnbot/bot.sh && /etc/init.d/ovpnbot restart
```

## ⚙️ Конфигурация

Конфиг хранится в `/etc/ovpnbot.conf`:

```sh
TOKEN="your_bot_token"
ADMIN_IDS="123456789 987654321"  # несколько ID через пробел
HOST="1.2.3.4"
PORT="1194"
PROTO="tcp"
# DEBUG=1                      # подробный лог входящих сообщений
# SERVER_CONF="/etc/openvpn/server.conf"   # пути можно переопределить
```

Изменить и применить:

```sh
vi /etc/ovpnbot.conf
/etc/init.d/ovpnbot restart
```

## 🗑 Удаление

```sh
/etc/init.d/ovpnbot stop
/etc/init.d/ovpnbot disable
rm -rf /usr/share/ovpnbot /etc/init.d/ovpnbot /etc/ovpnbot.conf
```

## 🏗 Как это работает

```
Telegram → Bot API (polling) → bot.sh → easyrsa → .ovpn файл → Bot API → вам в чат
```

Бот написан на чистом **POSIX sh + curl** — никаких зависимостей, работает на минимальной прошивке OpenWrt. Использует `procd` для автозапуска и автоматического перезапуска при падении.

> После отзыва новые подключения клиента отклоняются сразу, а уже установленная сессия рвётся при ближайшем пересогласовании ключей (`reneg-sec`, по умолчанию 1 час).

## 📜 Лицензия

MIT — используйте свободно.
