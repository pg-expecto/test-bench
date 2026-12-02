# major_upgrade.3 — Major upgrade PostgreSQL 17 -> 18 (Ansible)

Тестовый стенд: обновление мажорной версии PostgreSQL на месте
(`pg_upgrade --link`) с полным бэкапом, проверками и откатом при сбое.
Структура выровнена по образцу `test1/test_install`: плейбук — точка входа
в корне теста, роль — в `roles/` рядом с плейбуком, задачи роли разбиты
на фазовые файлы с диспетчером.

## Структура проекта

```
major_upgrade.3/
├── pg_major_upgrade.yml             # точка входа: play для hosts pg_servers
├── inventory/
│   └── hosts.ini                    # инвентарь стенда (группа pg_servers)
├── README.md
└── roles/
    └── pg_major_upgrade/
        ├── meta/
        │   └── main.yml             # dependencies: []
        ├── defaults/
        │   └── main.yml             # все переменные роли (см. ниже)
        └── tasks/
            ├── main.yml             # диспетчер: включает блоки по порядку
            ├── preflight.yml        # проверки: версия, реплики, место
            ├── backup.yml           # конфиги, crontab, дампы globals/schema
            ├── initdb_params.yml    # чекосуммы, локаль, encoding из pg_controldata
            ├── install_new.yml      # стоп старой, пакеты 18, дроп автокластера
            ├── restore_old.yml      # возврат каталогов, запуск старой, collation
            ├── upgrade.yml          # критический блок pg_upgrade с откатом (rescue)
            ├── systemd.yml          # systemd-юнит и ссылки pg-wrapper
            ├── start_verify.yml     # запуск новой СУБД, pg_isready
            ├── extensions.yml       # ALTER EXTENSION UPDATE во всех базах
            ├── maintenance.yml      # reindexdb (опционально), vacuumdb analyze
            ├── summary.yml          # сводка результатов
            └── cleanup.yml          # удаление старого кластера и пакетов
```

### Соответствие файлов и секций исходного tasks/main.yml (major_upgrade.2)

| Файл              | Секции исходного main.yml | Содержимое |
|-------------------|---------------------------|------------|
| preflight.yml     | 0                         | Проверки, восстановление после сбоя |
| backup.yml        | 1–3                       | Сохранение данных, дампы globals/schema |
| initdb_params.yml | 4                         | Чекосуммы, локаль, encoding |
| install_new.yml   | 5–8                       | Стоп, каталоги, пакеты 18, порт, пакеты 17 |
| restore_old.yml   | 9–12                      | pg-wrapper, возврат каталогов, collation |
| upgrade.yml       | 13–18                     | initdb, конфиги, pg_upgrade + откат |
| systemd.yml       | 19–20                     | systemd-юнит, ссылки pg-wrapper |
| start_verify.yml  | 21                        | Запуск и проверка новой СУБД |
| extensions.yml    | 22                        | Обновление расширений |
| maintenance.yml   | 23–24                     | reindex, analyze-in-stages |
| summary.yml       | 25                        | Сводка |
| cleanup.yml       | 26                        | Очистка (только тег cleanup) |

Содержимое задач перенесено без изменений; заголовочные комментарии секций
сохранены. Роль ищется по первому пути поиска — каталогу `roles/` рядом
с плейбуком (относительно которого Ansible ищет роли в первую очередь),
поэтому ошибка `the role 'pg_major_upgrade' was not found` из Job 481 здесь
не возникает.

## Локальный запуск

```bash
cd major_upgrade.3
ansible-playbook pg_major_upgrade.yml --syntax-check
ansible-playbook pg_major_upgrade.yml --check --diff
ansible-playbook pg_major_upgrade.yml
ansible-playbook pg_major_upgrade.yml --tags cleanup
```

`ansible.cfg` в тесте нет: при запуске из корня каталога стандартных путей
поиска Ansible достаточно. Если нужна кастомизация — добавьте `ansible.cfg`
в корень каталога (AWX его по-прежнему не читает).

## Запуск в AWX

1. Обновите проект (Sync из GitHub или загрузка zip).
2. Job Template:
   - Playbook: `test1/major_upgrade.3/pg_major_upgrade.yml` (путь от корня
     проекта — отличается от .2, там был `playbooks/...`);
   - Inventory: группа `pg_servers`
     (`inventory/hosts.ini` можно загрузить отдельным Source — Uploaded file);
   - Credentials: SSH-ключ целевого хоста + become (sudo).
3. Extra Variables (при необходимости): `pg_data`, `pg_wal`, `pg_log`,
   `pg_backup`, `pg_use_pg_wrapper`, `pg_run_reindex`.
4. Перед боевым запуском — dry-run: Launch -> Enable/Disable Check
   (`--check --diff`).

## Push в GitHub (pg-expecto/test-bench, каталог test1)

```bash
unzip -o major_upgrade.3.zip -d /tmp/mu3
cp -r /tmp/mu3/major_upgrade.3 /path/to/test-bench/test1/
cd /path/to/test-bench
git add test1/major_upgrade.3
git commit -m "test1: add major_upgrade.3 (layout aligned with test_install)"
git push origin main
```

После push структура доступна по ссылкам:
- `test1/major_upgrade.3/pg_major_upgrade.yml`
- `test1/major_upgrade.3/roles/pg_major_upgrade/defaults/main.yml`
- `test1/major_upgrade.3/roles/pg_major_upgrade/tasks/main.yml`

## Переменные роли (defaults/main.yml)

| Переменная | По умолчанию | Назначение |
|------------|--------------|------------|
| `pg_old_version` / `pg_new_version` | 17 / 18 | Версии СУБД |
| `WORKDIR` | major_upgrade | Имя рабочего каталога в `pg_backup` |
| `pg_data` / `pg_wal` / `pg_log` / `pg_backup` | /data/pg_data, /wal/pg_wal, /log/pg_log, /backup/pg_backup | Рабочие каталоги |
| `pg_old_bindir` / `pg_new_bindir` | /usr/lib/postgresql/N/bin | Бинарники; для Postgres Pro — /opt/pgpro/std-XX/bin |
| `pg_use_pg_wrapper` | false | Postgres Pro (pg-wrapper) |
| `pg_debian_cluster` | main | Автокластер postgresql-common, удаляется ролью |
| `pg_port` / `pg_os_user` | 5432 / postgres | Параметры кластера |
| `pg_initdb_encoding` / `pg_initdb_locale` | "" | Пусто — берутся из старого кластера |
| `pg_initdb_extra_opts` | "" | Доп. флаги initdb |
| `pg_start_stop_timeout` / `pg_upgrade_timeout` | 300 / 3600 | Таймауты |
| `pg_run_reindex` | false | reindexdb --all (долгий) |
| `pg_allow_with_replicas` | false | Апгрейд при живых репликах |
| `pg_skip_space_check` | false | Отключить проверку места |
| `pg_conf_params_to_comment` | см. defaults | Параметры, отключаемые при переносе конфигов |

## Важные замечания

- Роль рассчитана на Debian/Ubuntu (apt, pg_dropcluster). Для Postgres Pro
  задайте `pg_use_pg_wrapper: true` и соответствующие `*_bindir`.
- Очистка старого кластера и пакетов выполняется только по тегу `cleanup`,
  после проверки сервиса на новой версии.
- Бэкапы остаются на том же хосте (`/backup/pg_backup`); для прод-сценариев
  выносите их на отдельное хранилище.
- `handlers/` и `templates/` не созданы: в задачах нет notify и template —
  каталоги добавятся по мере надобности.
