# debian13-nftables-settings.sh — управление nftables для Debian 13

[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)
![Debian 13](https://img.shields.io/badge/Debian-13%20trixie-A81D33?logo=debian&logoColor=white)

Самостоятельный скрипт для управления nftables в Debian 13: открытие и закрытие
входящих портов, DNAT-проброс портов с внешнего интерфейса во внутреннюю сеть
Incus и умеренные правила безопасности сервера.

Скрипт не требует других скриптов и сам создаёт `/etc/nftables.conf` и таблицу
`inet debian13_settings`. Таблица Incus `inet incus` не изменяется.

## Возможности

- интерактивное меню с вводом данных по подсказкам — запуск без аргументов;
- открытие и закрытие **любых** разрешённых входящих TCP/UDP-портов;
- DNAT-проброс IPv4 с внешнего интерфейса на внутренний IP:порт Incus;
- проверка, что текущий SSH-порт остаётся открытым, перед применением правил;
- защита от закрытия порта, который сейчас используется SSH;
- базовые правила безопасности без избыточных ограничений;
- сохранение состояния и автоматическое восстановление правил после перезагрузки.

## Требования

- Debian 13 (`trixie`), systemd, root;
- `nftables`, `iproute2` (`nft`, `ip`, `ss`) и `util-linux` (`flock`);
- для NAT-проброса — установленный и запущенный Incus с включённым forwarding;
- `openssh-server` (`sshd`/`ssh.socket`): скрипт отказывается применять
  правила, если не может определить текущие SSH-порты.

## Быстрый старт

```bash
chmod +x debian13-nftables-settings.sh
sudo bash debian13-nftables-settings.sh
```

Без аргументов открывается интерактивное меню:

```text
  1) Открыть порт
  2) Закрыть порт
  3) Показать открытые порты
  4) Добавить проброс порта (DNAT в сеть Incus)
  5) Удалить проброс порта
  6) Показать пробросы
  7) Применить настройки и security-правила
  8) Статус
  0) Выход
```

Выберите номер, после чего скрипт запросит данные: порт(ы) (можно через запятую
и диапазон, например `80,443,8444-8452`), протокол, IP:порт
назначения, внешний интерфейс, а для проброса — необязательный комментарий.
Некорректный ввод не завершает скрипт — он попросит повторить. После действия
меню остаётся открытым.

## Первый запуск

При первом применении скрипт создаёт `/etc/debian13-nftables-settings/` и
формирует начальный список разрешённых портов из:

- текущих SSH-портов из `sshd -T -C user=root,host=localhost,addr=127.0.0.1`
  (с fallback на `sshd -T`, `ssh.socket` и слушающие процессы `sshd`);
- публично слушающих TCP/UDP-портов (по `ss -lntu`, кроме loopback и
  link-local, адресов мостов `incusbr*`, клиентских DHCP-портов 68/546 и
  wildcard-портов DHCP 67/547 при наличии моста Incus);
- прежнего файла `ports.conf`, если он уже есть;
- множеств `allowed_tcp_ports`/`allowed_udp_ports` таблицы
  `inet debian13_setup`, если на сервере осталась такая таблица.

Если TCP-портов не найдено, добавляется TCP 22. После инициализации список
портов считается авторитетным: новые сервисы автоматически не открываются,
порт нужно открыть командой `open` или через меню.

Прежний `/etc/nftables.conf` копируется в
`/etc/debian13-nftables-settings/nftables.conf.backup`, после чего скрипт
записывает собственный конфиг. Если в системе активна конфликтующая таблица
`inet debian13_setup`, при применении она удаляется. Таблица Incus `inet incus`
не затрагивается.

## Управление портами

Все открытые порты хранятся в одном списке и показаны командой `ports`:

```bash
sudo bash debian13-nftables-settings.sh ports
```

Пример вывода:

```text
Разрешённые входящие порты (debian13-nftables-settings):
  tcp: 22 8080 8443
  udp: 51820
```

Открытие и закрытие:

```bash
# TCP по умолчанию
sudo bash debian13-nftables-settings.sh open 8080

# Явный протокол
sudo bash debian13-nftables-settings.sh open 443/tcp
sudo bash debian13-nftables-settings.sh open 51820/udp

# Список портов через запятую и диапазон — всё TCP по умолчанию
sudo bash debian13-nftables-settings.sh open 80,443,8444-8452

# Общий протокол для всего списка
sudo bash debian13-nftables-settings.sh open 80,443,8444-8452 udp

# Смешанный список: у каждого порта свой протокол
sudo bash debian13-nftables-settings.sh open '80/tcp,443/tcp,51820/udp'

# Закрыть любой порт из списка
sudo bash debian13-nftables-settings.sh close 8080
sudo bash debian13-nftables-settings.sh close 51820/udp

# Закрыть несколько портов/диапазон одной командой
sudo bash debian13-nftables-settings.sh close 80,443,8444-8452
```

В интерактивном меню поле порта тоже принимает список через запятую и
диапазоны (`80,443,8444-8452`); протокол выбирается следующим вопросом.
Диапазоны разворачиваются в отдельные порты в `ports.conf`, поэтому
`8444-8452` превращается в девять записей `tcp 8444` … `tcp 8452`.

### Защита SSH

Перед применением конфигурации скрипт проверяет, что все текущие SSH-порты
(`sshd -T -C ...`, `ssh.socket`, слушающие процессы `sshd`) присутствуют в
списке разрешённых TCP-портов. Если хотя бы одного нет или текущие SSH-порты
определить не удалось, `apply`/`open`/`close`/`forward` завершаются ошибкой,
а действующие правила и `/etc/nftables.conf` не изменяются.

Закрыть порт, который сейчас используется SSH, командой `close` нельзя:
скрипт откажет и предложит сначала перевести SSH на другой порт. После смены
порта SSH новый порт нужно открыть, а старый можно закрыть.

## Проброс портов через NAT в Incus

Скрипт создаёт DNAT-правило в собственной таблице `inet debian13_settings`:
трафик на внешнем интерфейсе и внешнем порту перенаправляется на IPv4-адрес и
порт внутри сети Incus. Правила Incus не переписываются.

```bash
# TCP: внешний 8080 -> 10.10.0.25:80
sudo bash debian13-nftables-settings.sh forward add tcp 8080 10.10.0.25:80

# UDP с явным внешним интерфейсом
sudo bash debian13-nftables-settings.sh forward add udp 51820 10.10.0.30:51820 --iface eth0

# С комментарием, который попадёт в comment "..." правила nftables
sudo bash debian13-nftables-settings.sh forward add tcp 2324 10.69.26.227:2325 --iface ens3 --comment "SSH контейнера"

# Список и удаление
sudo bash debian13-nftables-settings.sh forward list
sudo bash debian13-nftables-settings.sh forward del tcp 8080
```

Комментарий необязателен; если он не задан, используется автоматический
`d13ns-fwd:<proto>:<внешний_порт>`. Пробелы по краям комментария обрезаются;
кавычки `"` и обратная косая черта `\` в комментарии не допускаются. При
заданном комментарии в nftables записывается именно он, а `forward list`
показывает его в колонке `COMMENT`:

```text
  PROTO EXT      IFACE      TARGET                   COMMENT
  tcp   2324     ens3       10.69.26.227:2325        SSH контейнера
```

Если `--iface` не указан, используется интерфейс маршрута по умолчанию
(`default route`). При нескольких маршрутах укажите внешний интерфейс явно.
Поддерживается IPv4-адрес назначения; внутренний IP контейнера можно посмотреть
через `sudo incus list`.

Для проброса должны выполняться условия:

- контейнер или ВМ Incus запущен и имеет указанный IPv4-адрес;
- на хосте включён forwarding (его включает Incus) и есть маршрут до внутренней
  сети;
- внешний порт разрешён у провайдера или в security group;
- в таблице `inet debian13_settings` цепочка `forward` пропускает
  established/related, DNAT-трафик и трафик через интерфейсы Incus:
  `incusbr*`, `veth*`, `tap*`.

## Правила безопасности

Правила безопасности входят в таблицу `inet debian13_settings` и применяются
при каждом `apply`, а также при `open`, `close`, `forward add/del`:

- входящий и forwarded-трафик по умолчанию отбрасывается (`policy drop`);
- разрешены `loopback`, `established,related`, служебные ICMP-ошибки и весь
  ICMPv6 (ошибки, NDP, Router Solicitation/Advertisement, MLD) — это нужно
  для SLAAC и получения IPv6-адресов;
- отбрасывается source spoofing с `127.0.0.0/8` и `::1`, пришедший не с
  `loopback`;
- отбрасываются invalid-пакеты conntrack и некорректные TCP-флаги (NULL, XMAS,
  SYN+FIN, SYN+RST);
- ICMP и ICMPv6 echo-request ограничиваются до 5 запросов/сек (burst 10);
- DHCPv4/DHCPv6-клиент на хосте и DHCP/DNS от мостов Incus разрешены;
- исходящий трафик не ограничивается;
- forwarded-трафик разрешён для `established,related`, DNAT-соединений и
  исходящего из интерфейсов Incus трафика (`incusbr*`, `veth*`, `tap*`);
  остальной forwarding отбрасывается.

Таблица Incus `inet incus` не изменяется.

При первом применении скрипт создаёт systemd drop-in
`/etc/systemd/system/nftables.service.d/10-debian13-nftables-settings.conf`.
Он заменяет штатный `ExecStop` (который делает `nft flush ruleset` и мог бы
удалить `inet incus`) на удаление только `inet debian13_settings`. Поэтому
`systemctl stop/restart nftables` больше не затрагивает таблицу Incus. Если
drop-in с таким именем уже существует и не принадлежит скрипту, он не
перезаписывается — выводится предупреждение.

## CLI-команды

```text
open <ports>[/tcp|udp] [tcp|udp]   Открыть входящие порты (список через запятую и диапазоны)
close <ports>[/tcp|udp] [tcp|udp]  Закрыть входящие порты (список через запятую и диапазоны)
ports                              Показать все разрешённые входящие порты
forward add <tcp|udp> <внешний_порт> <ip_назначения>:<порт> [--iface IFACE] [--comment "Текст"]
forward del <tcp|udp> <внешний_порт> [--iface IFACE]
forward list
apply                              Применить сохранённые настройки и security
security                           Применить правила безопасности
status                             Показать состояние таблицы, портов и пробросов
menu, interactive                  Открыть интерактивное меню

Глобальный флаг перед командой (также поддерживается после apply/security/close
или в forward add):
  --force-ssh, --force               Отключить SSH-защиту (аварийный режим)
```

`--force-ssh` отключает только проверку SSH-порта при применении, запрет
закрытия текущего SSH-порта и запрет DNAT на SSH-порт. Проверка синтаксиса
`nft -c` остаётся обязательной. Используйте флаг только при доступе через
консоль провайдера: без SSH-порта можно потерять удалённый доступ.

Мутирующие команды (`open`, `close`, `forward add/del`, `apply`, `security`,
`menu`) берут блокировку `flock` на `/run/debian13-nftables-settings.lock`.
Второй экземпляр завершится с ошибкой, не изменив состояние. Команды чтения
(`ports`, `status`, `forward list`) блокировку не берут.

## Применение и состояние

При каждом изменении скрипт:

1. проверяет, что все текущие SSH-порты открыты и ни один сохранённый TCP-проброс не перехватывает их;
2. формирует временный файл конфигурации из текущего состояния;
3. проверяет конфигурацию через `nft -c -f`;
4. сохраняет резервную копию прежнего `/etc/nftables.conf`;
5. атомарно применяет правила через `nft -f`;
6. при необходимости устанавливает systemd drop-in для безопасного
   `ExecStop` и включает `nftables.service` в автозагрузку.

Файлы состояния:

- `/etc/debian13-nftables-settings/ports.conf` — все разрешённые TCP/UDP-порты;
- `/etc/debian13-nftables-settings/forwards.conf` — DNAT-пробросы;
- `/etc/debian13-nftables-settings/initialized` — отметка первичной инициализации;
- `/etc/debian13-nftables-settings/nftables.conf.backup` — предыдущий конфиг;
- `/etc/nftables.conf` — управляемый конфиг nftables;
- таблица `inet debian13_settings` — активные правила.

## Проверка

```bash
sudo bash debian13-nftables-settings.sh status
sudo nft list table inet debian13_settings
sudo nft list table inet incus
sudo nft -c -f /etc/nftables.conf
sudo ss -lntup
```

После перезагрузки `nftables.service` загружает `/etc/nftables.conf` с таблицей
`inet debian13_settings` и тем же списком портов.

## Ограничения

- DNAT-проброс поддерживает IPv4-адрес назначения.
- Скрипт управляет `/etc/nftables.conf` единолично; не используйте одновременно
  другой генератор правил для того же файла.
- Текущий SSH-порт нельзя закрыть через `close`, пока SSH слушает этот порт.
- Для NAT-проброса нужны forwarding и маршрут до целевого IP; скрипт не
  настраивает маршрутизацию и не меняет правила Incus.

## Лицензия

Проект распространяется по лицензии [MIT](./LICENSE).
