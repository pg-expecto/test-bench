# postgresql-upgrade — мажорное обновление PostgreSQL

Каталог `test1/major_upgrade` — самодостаточный набор для мажорного
обновления PostgreSQL (например, с 15 на 16) на серверах из инвентаря.
Построен по образцу каталога `test1/test_install`: плейбук + инвентарь +
роль + декларация коллекций. Инвентарь и credential в AWX — существующие,
их создавать заново не нужно.

## Структура

```text
test1/major_upgrade/
├── README.md
├── playbook-upgrade.yml          # плейбук запуска (hosts: dbservers, serial: 1)
├── inventory/
│   ├── hosts.ini                 # пример для запуска вне AWX
│   └── group_vars/dbservers.yml  # версии и режим обновления
├── collections/requirements.yml  # повторяет корневой файл репозитория
└── roles/postgresql-upgrade/
    ├── defaults/main.yml         # версии, режим, пути, защитный флаг
    ├── vars/main.yml             # вычисляемые пути
    ├── handlers/main.yml         # остановка/запуск кластеров
    ├── meta/main.yml
    └── tasks/
        ├── main.yml              # оркестратор по тегам
        ├── pre_checks.yml        # pg_upgrade --check, место, службы
        ├── backup.yml            # pg_dumpall в pg_backup_dir
        ├── install_new_binaries.yml  # пакеты новой версии без запуска
        ├── migrate.yml           # pg_upgrade (--link/--copy) или dump/restore
        ├── switchover.yml        # конфиги, запуск, ALTER EXTENSION, ANALYZE
        └── rollback.yml          # откат (только по --tags rollback)
```

## Этапы и теги

| Тег            | Что делает                                                                 | Деструктивно |
|----------------|-----------------------------------------------------------------------------|--------------|
| pre-checks     | проверка версий, места, `pg_upgrade --check`                                | нет          |
| backup         | логический дамп всех баз через `pg_dumpall`                                 | нет          |
| install-new    | установка пакетов новой версии (автосоздание кластера отключено)            | нет          |
| migrate        | `pg_upgrade --link/--copy` либо `pg_dumpall` + restore в новый кластер      | да           |
| switchover     | перенос конфигов, запуск новой версии, `ALTER EXTENSION`, `ANALYZE`         | да           |
| rollback       | откат: переключение на старый кластер или восстановление из дампа          | да           |

Этапы `migrate` и `switchover` защищены флагом **pg_upgrade_confirm** —
без `pg_upgrade_confirm: true` они останавливают плейбук с ошибкой.

## Ключевые переменные

| Переменная              | По умолчанию              | Назначение |
|-------------------------|---------------------------|------------|
| pg_old_version          | "15"                      | версия, с которой обновляемся |
| pg_new_version          | "16"                      | целевая версия |
| pg_upgrade_mode         | "pg_upgrade"              | pg_upgrade или dump_restore |
| pg_upgrade_transfer_mode| "link"                    | link (быстро, кластер ломается) или copy (безопасно, нужно место) |
| pg_cluster_name         | "main"                    | имя кластера Debian/Ubuntu |
| pg_upgrade_confirm      | false                     | защитный флаг деструктивных этапов |
| pg_extensions_to_upgrade| []                        | список расширений для ALTER EXTENSION UPDATE |
| pg_min_free_space_gb    | 20                        | порог места для режимов copy/dump_restore |

## Запуск в AWX

Инвентарь и Machine credential уже существуют в AWX — плейбук использует
`become: true`, убедитесь, что в credential указан метод повышения
привилегий (sudo) и пользователь, способный выполнять команды от root.

1. Project, синхронизирующий репозиторий, уже настроен — после push
   выполните Sync, чтобы AWX подтянул каталог `test1/major_upgrade`.
2. Создайте Job Template:
   - **Playbook**: `test1/major_upgrade/playbook-upgrade.yml`
   - **Inventory**: существующий инвентарь проекта (группа `dbservers`)
   - **Credentials**: существующий Machine credential
3. Первые прогоны — с тегами, через Extra variables:
   - проверки: `{"pg_upgrade_tags": ...}` не нужны — включите галку
     **Enable tags** и укажите `pre-checks`
   - дамп: тег `backup`
   - установка: тег `install-new`
   - миграция: теги `migrate,switchover` + extra vars
     `{"pg_upgrade_confirm": true}`
4. Откат (если нужен): тег `rollback` + `{"pg_upgrade_confirm": true}`.

Запуск без AWX (с локальным инвентарём):

```bash
ansible-playbook -i inventory/hosts.ini playbook-upgrade.yml --tags pre-checks
ansible-playbook -i inventory/hosts.ini playbook-upgrade.yml --tags backup,install-new
ansible-playbook -i inventory/hosts.ini playbook-upgrade.yml --tags migrate,switchover -e pg_upgrade_confirm=true
```

## Подводные камни

- **--link**: почти мгновенный, но после миграции старый кластер
  запустить нельзя; откат — только восстановлением из дампа.
- **--copy**: нужен объём, сопоставимый с размером БД; зато откат —
  простым переключением на старый кластер.
- **Конфигурация**: `pg_upgrade` не переносит `postgresql.conf` и
  `pg_hba.conf` — этап switchover копирует их из старого каталога.
- **ANALYZE обязателен** сразу после обновления, иначе планировщик
  работает по устаревшей (отсутствующей) статистике.
- **Расширения**: перечислите нужные в `pg_extensions_to_upgrade`.
- **serial: 1**: серверы обновляются по одному; для схемы
  реплика → мастер запускайте группы по очереди, проверяя реплику
  на каждом шаге.

## Как запушить в репозиторий

```bash
cd test-bench
unzip -o major_upgrade.zip            # создаст test1/major_upgrade/...
git add test1/major_upgrade
git commit -m "Add postgresql-upgrade role for major version upgrades"
git push origin main
```
