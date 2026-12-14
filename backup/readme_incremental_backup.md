# Инкрементальное резервное копирование PostgreSQL 17+ штатными средствами

Начиная с PostgreSQL 17 в ядре появился полноценный механизм **инкрементальных бэкапов**: сервер умеет отдавать только изменившиеся блоки файлов, `pg_basebackup` — запрашивать такой бэкап, `pg_combinebackup` — «склеивать» цепочку в полный, `pg_verifybackup` — проверять цепочку. Ниже — как это устроено и как построить рабочий процесс.

---

## 1. Как это работает (кратко)

1. На сервере включается **суммаризация WAL**: фоновый процесс `wal summarizer` читает WAL и пишет в `$PGDATA/pg_wal/summaries/` компактные сводки — какие блоки каких relation-файлов менялись в каком диапазоне LSN.
2. Вы делаете обычный **полный** бэкап (`pg_basebackup -Fp`). В нём есть `backup_manifest` с указанием WAL-диапазона бэкапа.
3. Затем делаете **инкрементальный** бэкап, указав `pg_basebackup --incremental=/путь/к/предыдущему/backup_manifest`. `pg_basebackup` передаёт серверу нужные сведения о предыдущем бэкапе, сервер по WAL-сводкам определяет изменившиеся блоки и отдаёт **только их**. Результат — каталог с частью файлов + свой `backup_manifest`.
4. Восстановление — только через **`pg_combinebackup`**: он берёт полный бэкап + все инкременты по цепочке (от старейшего к новейшему) и собирает один полный каталог кластера.
5. Дальше — обычный старт кластера (при необходимости — с `restore_command`/PITR).

Ключевое следствие: **инкремент бесполезен без полного бэкапа-предка**, хранить и удалять части цепочки нужно как единое целое.

---

## 2. Требования и предварительная настройка

### 2.1. Параметры сервера (`postgresql.conf`)

| Параметр | Значение | Комментарий |
|---|---|---|
| `wal_level` | `replica` (или `logical`) | минимум для бэкапов; изменение — только с перезапуском |
| `summarize_wal` | `on` | включает WAL summarizer; без него `--incremental` невозможен |
| `wal_summary_keep_time` | `10d` (по умолчанию) | сколько хранить сводки; **должно быть больше максимального возраста цепочки** |
| `archive_mode` / `archive_command` | `on` / … | нужны, если требуется PITR/восстановление «на момент» |
| `max_wal_size` | по нагрузке | косвенно влияет на частоту чекпойнтов и объём сводок |

```conf
wal_level = replica
summarize_wal = on
wal_summary_keep_time = '14d'
archive_mode = on
archive_command = 'test ! -f /archive/%f && cp %p /archive/%f'
```

После включения `summarize_wal` **обязательно снимите новый полный бэкап** — он станет началом цепочки (сводки за период до включения отсутствуют).

### 2.2. Проверка, что суммаризация работает

```sql
SHOW summarize_wal;                       -- должно быть on
SELECT * FROM pg_available_wal_summaries();      -- список доступных сводок (tli, start_lsn, end_lsn)
SELECT * FROM pg_wal_summary_contents('0/0'::pg_lsn, '0/0'::pg_lsn); -- состав сводки (аргументы — диапазон)
```

```bash
ls -l $PGDATA/pg_wal/summaries/ | tail
ps -ef | grep "wal summar"      # на некоторых сборках процесс виден как wal summarizer
```

Объём сводок на порядки меньше самого WAL, но каталог `pg_wal/summaries` нужно держать на быстром диске и **не чистить вручную**.

---

## 3. Схема цепочки

```
full_2026xxxx  ──►  inc_01  ──►  inc_02  ──► … ──►  inc_06
(база цепочки)     (день 1)     (день 2)            (день 6)

Восстановление: pg_combinebackup full_… inc_01 … inc_06 -o /restore/full
```

Рекомендуемая политика для штатных средств: **1 полный в неделю + ежедневные инкременты**, глубина — 1–2 цепочки. При смене полного бэкапа старая цепочка удаляется только после успешной проверки новой.

---

## 4. Команды: полный и инкрементальный бэкап

### 4.1. Полный бэкап (начало цепочки)

```bash
pg_basebackup \
  -D /backup/pg/chain_2026w10/full \
  -Fp -X stream -c fast -P \
  --manifest-checksums=CRC32C \
  -h db1 -U backup_user
```

Важно:
* `-Fp` (plain-каталог) — потому что `pg_combinebackup` в 17-й ветке работает с каталогами (tar/сжатые входы появились в 18+).
* **Манифест обязателен** (по умолчанию включён, `--manifest-checksums=CRC32C` — значение по умолчанию). С `--no-manifest` цепочку построить нельзя.
* **Не используйте `--compress` для частей цепочки в PG17**, иначе `pg_combinebackup` не сможет их прочитать; сжимайте уже результат склейки.

### 4.2. Инкрементальный бэкап

```bash
pg_basebackup \
  -D /backup/pg/chain_2026w10/inc_01 \
  -Fp -X stream -c fast -P \
  --incremental=/backup/pg/chain_2026w10/full/backup_manifest \
  -h db1 -U backup_user
```

`--incremental` принимает путь либо к файлу `backup_manifest` предыдущего бэкапа (полного **или** инкрементального), либо к каталогу, в котором он лежит. Какую часть цепочки указывать — **непосредственно предыдущую**.

### 4.3. Проверка бэкапа

```bash
# полный
pg_verifybackup /backup/pg/chain_2026w10/full

# инкрементальный: перечисляем манифесты предков, от старейшего к новейшему
pg_verifybackup \
  -i /backup/pg/chain_2026w10/full/backup_manifest \
  /backup/pg/chain_2026w10/inc_01
```

Если бэкап сам является продолжением цепочки — повторяйте `-i` для всех предков. Точный набор опций в вашей минорной версии проверяйте через `pg_verifybackup --help`: поведение флагов `-i/--no-parse-wal` в 17.x уточнялось патчами.

### 4.4. Склейка в полный бэкап (restore-подготовка)

```bash
pg_combinebackup \
  -o /restore/pg_full_2026w10 \
  -P \
  --no-sync \
  /backup/pg/chain_2026w10/full \
  /backup/pg/chain_2026w10/inc_01 \
  /backup/pg/chain_2026w10/inc_02
```

* Порядок аргументов — строго от старейшего к новейшему.
* Все входы должны быть plain-каталогами одной мажорной версии и одного system identifier.
* Табличные пространства переносятся опцией `-T old= new=` (при необходимости).
* `--no-sync` ускоряет, но тогда синхронизацию ФС делайте сами (`sync`, `fdatasync`-safe ФС).
* Результат — полноценный каталог кластера: `recovery.signal`/`standby.signal` + `restore_command` при необходимости PITR.

---

## 5. Пример скрипта автоматизации (bash)

```bash
#!/usr/bin/env bash
set -euo pipefail

BACKUP_ROOT=/backup/pg
PGHOST=db1
PGUSER=backup_user
MAX_INCS=6                 # 1 full + 6 inc = неделя
CHAIN="$(date +%Y%m%d_%H%M%S)"
CHAIN_DIR="$BACKUP_ROOT/chains/$CHAIN"

mkdir -p "$CHAIN_DIR"

# ищем последнюю цепочку с полным бэкапом
LAST_CHAIN="$(ls -1d "$BACKUP_ROOT"/chains/*/ 2>/dev/null | sort | tail -1 || true)"
DO_FULL=1
PREV=""
if [ -n "${LAST_CHAIN:-}" ] && [ -f "$LAST_CHAIN/full/backup_manifest" ]; then
  # количество инкрементов в цепочке
  N=$(find "$LAST_CHAIN" -maxdepth 1 -type d -name 'inc_*' | wc -l)
  if [ "$N" -lt "$MAX_INCS" ]; then
    DO_FULL=0
    CHAIN_DIR="$LAST_CHAIN"
    PREV="$LAST_CHAIN/$(ls -1 "$LAST_CHAIN" | grep '^inc_' | sort | tail -1)"
    [ -z "$PREV" ] || [ ! -d "$PREV" ] && PREV="$LAST_CHAIN/full"
  fi
fi

if [ "$DO_FULL" -eq 1 ]; then
  TARGET="$CHAIN_DIR/full"
  echo ">>> FULL backup -> $TARGET"
  pg_basebackup -h "$PGHOST" -U "$PGUSER" -D "$TARGET" \
      -Fp -X stream -c fast -P --manifest-checksums=CRC32C
  pg_verifybackup "$TARGET"
else
  TARGET="$CHAIN_DIR/inc_$(date +%H%M%S)"
  echo ">>> INCREMENTAL from $PREV -> $TARGET"
  pg_basebackup -h "$PGHOST" -U "$PGUSER" -D "$TARGET" \
      -Fp -X stream -c fast -P \
      --incremental="$PREV/backup_manifest"
fi

# Тестовая склейка (опционально, раз в N запусков) — гарантия восстанавливаемости
# pg_combinebackup -o /restore/test --no-sync $(ls -1d "$CHAIN_DIR"/full "$CHAIN_DIR"/inc_* ) && \
# pg_verifybackup /restore/test && rm -rf /restore/test
```

Запуск — `systemd timer` или `cron`:

```ini
# /etc/systemd/system/pgbasebackup.service
[Service]
Type=oneshot
User=postgres
ExecStart=/usr/local/bin/pg_incr_backup.sh
```

```ini
# /etc/systemd/system/pgbasebackup.timer
[Timer]
OnCalendar=*-*-* 02:30:00
Persistent=true
[Install]
WantedBy=timers.target
```

---

## 6. Восстановление

```bash
# 1. Склейка цепочки
pg_combinebackup -o /var/lib/pgsql/17/restored -P --no-sync \
   /backup/pg/chains/C1/full \
   /backup/pg/chains/C1/inc_01 \
   /backup/pg/chains/C1/inc_02

chown -R postgres:postgres /var/lib/pgsql/17/restored

# 2. Запуск до конца бэкапа (без PITR)
touch /var/lib/pgsql/17/restored/recovery.signal

# или PITR до нужного момента:
cat >> /var/lib/pgsql/17/restored/postgresql.auto.conf <<'EOF'
restore_command = 'cp /archive/%f %p'
recovery_target_time = '2026-03-10 12:00:00+03'
recovery_target_action = 'promote'
EOF

pg_ctl -D /var/lib/pgsql/17/restored start
```

Если WAL для точки восстановления есть в `pg_wal` склеенного каталога (за счёт `-X stream`) — `restore_command` может не понадобиться, но **для PITR архив WAL всё равно обязателен**: инкрементальные бэкапы не заменяют архив WAL, они лишь сокращают объём копируемых файлов.

---

## 7. Ограничения и подводные камни (важно!)

1. **Зависимость от сводок WAL.** Если сводки за нужный диапазон удалены (`wal_summary_keep_time`), инкремент завершится ошибкой вида «could not find WAL summary file…». Ошибки не «самолечатся» — нужен новый полный бэкап. Держите `wal_summary_keep_time` заведомо больше срока жизни цепочки.
2. **Суммаризацию нельзя включать «задним числом».** Включили `summarize_wal` — сразу снимайте полный бэкап.
3. **Нельзя ссылаться на удалённый бэкап.** Все части цепочки должны быть на месте до момента склейки/ротации.
4. **PG17: только plain-каталоги** для `pg_combinebackup`. Не сжимайте и не пакуйте части цепочки в tar, если планируете склейку; архивируйте уже собранный полный бэкап.
5. **Обязательный манифест** (`--no-manifest` ломает цепочку).
6. **Одна мажорная версия и один system identifier** для всех входов `pg_combinebackup`; после `pg_upgrade` цепочку нужно начинать заново.
7. **Нет встроенного управления цепочками, дедупликации, шифрования, сжатия, параллельного копирования и ретеншена** — всё это пишется вокруг (`find`, `tar`/`zstd`, `rclone`, `restic` и т.п.).
8. **Кросс-платформенность:** `pg_combinebackup` требует, чтобы относительные пути и символические ссылки табличных пространств были корректны; при переносе на другой сервер используйте `-T`.
9. **Инкремент ≠ мгновенный.** Сервер всё равно читает WAL-сводки и делает чекпойнт (`-c fast`), плюс нагрузка на диски бэкапа. Планируйте окно.
10. **Проверяйте восстановление.** Раз в неделю гоняйте `pg_combinebackup` + `pg_verifybackup` (или поднимайте копию на тестовом инстансе) — иначе «цепочка» может оказаться битой именно в момент аварии.

---

## 8. Что дают версии 17+ и когда смотреть в сторону внешних средств

* **PG17** — базовый механизм: `summarize_wal`, `pg_basebackup --incremental`, `pg_combinebackup`, `pg_verifybackup -i`.
* **PG18+** — развитие темы: `pg_combinebackup` принимает tar- и сжатые входы (снимает ограничение п.4), плюс улучшения отчётности/диагностики суммаризатора (уточняйте по release notes конкретной минорной версии).

Когда штатных средств достаточно:
* небольшой/средний кластер (десятки–сотни ГБ), простая политика «полный раз в неделю + ежедневный инкремент»;
* есть свой скриптовый слой для ротации и проверок.

Когда лучше смотреть на `pgBackRest` / `Barman` / `WAL-G`:
* нужны параллельные потоки, сжатие/шифрование «из коробки», дедупликация, объектное хранилище (S3);
* нужна развитая политика ретеншена и автоматическая проверка восстанавливаемости;
* бэкапы с реплик, несколько кластеров, централизованный каталог бэкапов.

---

## 9. Чек-лист внедрения

- [ ] `wal_level = replica`, `summarize_wal = on`, `wal_summary_keep_time ≥ 2× срока жизни цепочки`, перезапуск/reload.
- [ ] `archive_mode`/`archive_command` настроены и проверены (для PITR).
- [ ] Снят **новый полный** бэкап после включения суммаризации.
- [ ] Настроен скрипт/таймер: full 1×неделю, inc ежедневно, `--manifest-checksums` по умолчанию.
- [ ] `pg_verifybackup` после каждого бэкапа.
- [ ] Периодическая тестовая склейка `pg_combinebackup` + запуск восстановленного кластера.
- [ ] Ротация: удаление цепочки только после успешной проверки новой.
- [ ] Мониторинг: `pg_available_wal_summaries()`, размер `pg_wal/summaries`, успешность задач бэкапа, размер инкрементов (аномально большой инкремент = много изменений/проблема со сводками).
