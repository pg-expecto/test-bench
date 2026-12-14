## Расписание cron

Ниже — рабочее решение из трёх частей:

1. **Crontab** для пользователя `postgres` — запуск бэкапа ежедневно в 02:00 и очистки в 03:00.
2. **Скрипт `cleanup_backups.sh`** — удаляет подкаталоги `YYYYMMDDTHH24MI` старше 7 дней, с защитой от удаления «чего попало».
3. **Пояснения** по cron-окружению (PATH, SHELL, лог), чтобы `pg_basebackup` не «потерялся» при запуске из cron.

---

### 1. Crontab для пользователя `postgres`

Редактируется командой:

```bash
sudo -u postgres crontab -e
```

Содержимое:

```cron
# --- Окружение ----------------------------------------------------------
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
# Если PostgreSQL установлен из PGDG и бинарники не в PATH — добавьте:
# PATH=/usr/pgsql-19/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

# Не спамить письмами; ошибки сами пишутся в лог скрипта.
MAILTO=""

# --- Задачи -------------------------------------------------------------
# Ежедневный бэкап в 02:00
0 2 * * *  /postgres/scripts/backup.sh    >> /postgres/scripts/backup.cron.log 2>&1

# Ежедневная очистка бэкапов старше 7 дней в 03:00
0 3 * * *  /postgres/scripts/cleanup_backups.sh >> /postgres/scripts/cleanup.cron.log 2>&1
```

> **Почему отдельная задача очистки, а не «в конце backup.sh»**  
> Если бэкап упадёт (например, кончилось место или сервер недоступен), `set -e` оборвёт скрипт до очистки, и старые папки накопятся. Отдельный запуск в 03:00 сработает независимо от результата бэкапа.

---

### 2. Скрипт `/postgres/scripts/cleanup_backups.sh`

```bash
#!/usr/bin/env bash
#
# Удаление подкаталогов резервных копий вида YYYYMMDDTHH24MI,
# созданных более RETENTION_DAYS дней назад.
#
# Безопасность:
#   - удаляются ТОЛЬКО каталоги, имя которых строго соответствует шаблону
#     ^[0-9]{8}T[0-9]{4}$ (это наши результирующие папки);
#   - файлы в корне BACKUP_DIR (например, старый backup.log) не трогаются;
#   - симлинки не разыменовываются (find -type d -not -type l).
#
set -euo pipefail

BACKUP_DIR="/backup/pg_backup"
RETENTION_DAYS=7
LOG_FILE="${BACKUP_DIR}/cleanup.log"

# ---------- Проверки ----------
if [[ ! -d "$BACKUP_DIR" ]]; then
    echo "ОШИБКА: каталог ${BACKUP_DIR} не существует." >&2
    exit 1
fi

# Логируем и в консоль (её cron перенаправит в свой файл), и в cleanup.log
exec > >(tee -a "$LOG_FILE") 2>&1

echo "============================================================"
echo "Запуск очистки: $(date '+%Y-%m-%d %H:%M:%S')"
echo "Каталог:        ${BACKUP_DIR}"
echo "Хранить дней:   ${RETENTION_DAYS}"
echo "============================================================"

DELETED=0
FAILED=0

# Ищем только прямые подкаталоги BACKUP_DIR, имя которых — метка времени.
# -maxdepth 1 / -mindepth 1  → не заходим вглубь (data/, base.tar.gz и т.п.)
# -type d                    → только каталоги
# ! -type l                  → не симлинки
while IFS= read -r -d '' dir; do
    name="$(basename "$dir")"

    # Дополнительная страховка по регулярному выражению
    if [[ ! "$name" =~ ^[0-9]{8}T[0-9]{4}$ ]]; then
        echo "ПРОПУСК (не похоже на метку времени): $dir"
        continue
    fi

    if rm -rf -- "$dir"; then
        echo "УДАЛЁН: $dir"
        DELETED=$((DELETED + 1))
    else
        echo "ОШИБКА УДАЛЕНИЯ: $dir" >&2
        FAILED=$((FAILED + 1))
    fi
done < <(find "$BACKUP_DIR" -mindepth 1 -maxdepth 1 -type d ! -type l -mtime +"$RETENTION_DAYS" -print0)

echo "------------------------------------------------------------"
echo "Удалено каталогов:   ${DELETED}"
echo "Ошибок при удалении: ${FAILED}"
echo "Завершено: $(date '+%Y-%m-%d %H:%M:%S')"
```

Сделайте его исполняемым:

```bash
chmod +x /postgres/scripts/cleanup_backups.sh
```

> **Обратите внимание на `-mtime +7`**: это значит «изменён более чем 7×24 часов назад». Для ежедневного запуска это ровно то, что нужно (папка, созданная 8 дней назад, будет удалена, 7-дневная — ещё нет). Если хотите удалять «по календарю» с точностью до суток, используйте `-mtime +6` или `-mmin +$((7*1440))`.

---

### 3. Пояснения и подводные камни

#### PATH в cron

Cron запускает задачу с минимальным `PATH` (`/usr/bin:/bin`). Если `pg_basebackup` установлен из PGDG (`/usr/pgsql-19/bin/pg_basebackup`) или в другом нестандартном месте — скрипт его не найдёт. Решения:

- **Вариант A (рекомендуемый):** прописать `PATH=...` в crontab (как в примере выше) с каталогом, где лежит `pg_basebackup`. Проверить:
  ```bash
  which pg_basebackup     # под пользователем postgres в интерактивной сессии
  ```
- **Вариант B:** в `backup.sh` в начале добавить:
  ```bash
  export PATH="/usr/pgsql-19/bin:$PATH"
  ```
- **Вариант C:** вызывать `pg_basebackup` по абсолютному пути.

#### SHELL и `exec > >(tee -a ...)`

В скрипте используется процесс-подстановка `>(tee ...)`, которая есть только в bash. Cron по умолчанию запускает команду через `/bin/sh`, но поскольку в скрипте шебанг `#!/usr/bin/env bash`, интерпретатор будет bash. Строка `SHELL=/bin/bash` в crontab — дополнительная страховка (влияет на `SHELL` уже для самой cron-команды). Если в системе `/bin/sh` — это `dash`, без шебанга скрипт бы упал на `tee`, поэтому не убирайте `#!/usr/bin/env bash` из `backup.sh`.

#### Проверка «как из cron»

Перед тем как полагаться на расписание, прогоните скрипт в «пустом» окружении, имитируя cron:

```bash
sudo -u postgres env -i HOME=/var/lib/postgresql \
    SHELL=/bin/bash \
    PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /postgres/scripts/backup.sh
```

Если команда отработала без запроса пароля и файлы появились в `/backup/pg_backup/<метка>/data/` — cron тоже сработает.

#### Отдельный лог для cron

Скрипт `backup.sh` уже пишет полный протокол в `<BACKUP_PATH>/backup.log`. Дополнительное перенаправление `>> /postgres/scripts/backup.cron.log` нужно только для сообщений, которые выводятся **до** `exec > >(tee ...)` (например, проверка наличия `backup.ini` или защита от повторного запуска в ту же минуту). Файл `backup.cron.log` можно периодически чистить или ротировать через `logrotate` — он маленький.

#### Ротация самого `cleanup.log`

`cleanup.log` растёт по строчке на каждый запуск. Чтобы он не рос бесконечно, добавьте `/etc/logrotate.d/pg-backup`:

```conf
/backup/pg_backup/cleanup.log {
    weekly
    rotate 4
    compress
    missingok
    notifempty
    copytruncate
}
```

#### Пустая папка `/backup/pg_backup`

`cleanup_backups.sh` **не трогает** файлы в корне `BACKUP_DIR` (например, старый `backup.log` или `cleanup.log`) — только подкаталоги с метками времени. Это защищает от случайного удаления логов.

#### Резервное копирование и очистка не должны пересекаться

Если бэкап может идти дольше часа (большой кластер, медленный диск), разнесите запуски по времени шире, например:

```cron
0 2 * * *  /postgres/scripts/backup.sh ...
0 6 * * *  /postgres/scripts/cleanup_backups.sh ...
```

Дополнительно можно добавить в `cleanup_backups.sh` проверку, что `pg_basebackup` сейчас не работает (например, через `pgrep -u postgres pg_basebackup`), и в этом случае пропускать удаление:

```bash
if pgrep -u "$(id -un)" -x pg_basebackup >/dev/null 2>&1; then
    echo "pg_basebackup выполняется — очистка отложена."
    exit 0
fi
```

---

### Что в итоге получится на диске

```
/backup/pg_backup/
├── 20261207T0200/          ← удалится при следующей очистке (8 дней)
├── 20261208T0200/
├── ...
├── 20261214T0200/
│   ├── backup.log
│   └── data/
│       ├── base.tar.gz
│       └── pg_wal.tar.gz
├── backup.log              ← старый общий лог (можно удалить вручную)
└── cleanup.log             ← журнал очисток
```

Ежедневно в 02:00 появляется новая папка с бэкапом, в 03:00 удаляются папки старше 7 дней. Всё автоматизировано, пароль не запрашивается, полные протоколы лежат рядом с каждой копией.
