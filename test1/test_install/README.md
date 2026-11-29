# test_install — автоматическая установка PostgreSQL 17

Комплект автоматизации для установки и настройки PostgreSQL 17 на тестовом стенде
из двух хостов (`psql1`, `psql2`) через AWX. В качестве основы используется репозиторий
PGDG (apt.postgresql.org), роль идемпотентна и пригодна для повторных запусков.

## Архитектура стенда

| Узел          | Роль                                        |
|---------------|---------------------------------------------|
| `management2` | Контроллер: AWX, проект `test-bench`        |
| `psql1`       | Целевой хост: PostgreSQL 17, кластер main   |
| `psql2`       | Целевой хост: PostgreSQL 17, кластер main   |

Запуск задания: AWX job template `install-postgresql-github`, плейбук ниже.

## Структура каталога

```
test1/test_install/
├── playbook_postgresql_install.yml   # точка входа: play для hosts psql*
├── inventory/                        # инвентарь стенда (psql1, psql2)
└── roles/
    └── postgresql/
        ├── defaults/
        │   └── main.yml              # все переменные роли (см. таблицу ниже)
        ├── handlers/
        │   └── main.yml              # рестарт кластера (systemd)
        ├── tasks/
        │   ├── main.yml              # диспетчер: включает блоки по порядку
        │   ├── install.yml           # PGDG-репозиторий, ключ, пакеты
        │   ├── dirs.yml              # пользователь и каталоги
        │   ├── configure.yml         # создание кластера, postgresql.conf
        │   └── tune.yml              # пост-инсталляционный тюнинг, расширения
        ├── templates/
        │   └── tune_after_install.sh.j2
        └── meta/main.yml
```

Коллекции Ansible описываются в **корне репозитория**: `collections/requirements.yml`
(AWX ищет его только там при обновлении проекта):

```yaml
---
collections:
  - name: community.postgresql
```

## Последовательность работы плейбука

1. **install.yml** — установка вспомогательных пакетов, подключение репозитория PGDG
   (ключ в `/usr/share/postgresql-common/pgdg/apt.postgresql.org.asc`,
   файл `pgdg.sources` в `/etc/apt/sources.list.d/`), запрет автосоздания кластера
   при установке пакета, установка пакетов PostgreSQL и доп. пакетов
   (включая `python3-psycopg2` для модулей `community.postgresql`).
2. **dirs.yml** — создание системного пользователя `postgres` (group/shell), затем
   родительских каталогов (`/data`, `/wal`, `/log`, `/backup`, root:root 0755) и
   рабочих каталогов PostgreSQL с владельцем `postgres`:

   | Переменная          | Значение по умолчанию | Права |
   |---------------------|-----------------------|-------|
   | `pg_data_dir`       | `/data/pg_data`       | 0700  |
   | `pg_wal_dir`        | `/wal/pg_wal`         | 0700  |
   | `pg_log_dir`        | `/log/pg_log`         | 0750  |
   | `pg_backup_dir`     | `/backup/pg_backup`   | 0750  |

   > Примечание: в тестовом стенде `/data`, `/wal`, `/log`, `/backup` — обычные
   > каталоги на корневой ФС, а не отдельные точки монтирования. Проверки
   > `pg_mount_points`/`pg_min_free_bytes` из роли удалены; при переходе на
   > выделенные ФС их стоит вернуть (assert по `ansible_mounts` и `size_available`).
3. **configure.yml** — проверка существования кластера (`pg_lsclusters`); при
   отсутствии — `pg_createcluster` в кастомном каталоге данных; настройка
   `postgresql.conf` через модуль `postgresql_set`-подобный механизм: параметры
   `listen_addresses`, `port`, `data_directory`, `shared_preload_libraries`
   (`pg_stat_statements`, `pg_wait_sampling`), параметры логирования
   (`log_checkpoints`, `log_autovacuum_min_duration`, `log_temp_files`,
   `track_io_timing`, `logging_collector`, `log_directory`, `log_destination`,
   `log_rotation_size`, `log_rotation_age`, `log_line_prefix`,
   `log_truncate_on_rotation`); запуск и автозапуск кластера (systemd).
4. **tune.yml** — рендер и запуск `/usr/local/bin/tune_after_install.sh`
   (расчёт пост-инсталляционных параметров под железо), рестарт кластера через
   handler по `meta: flush_handlers`, ожидание готовности СУБД
   (`community.postgresql.postgresql_ping` с ретраями), регистрация расширений
   `pg_stat_statements` и `pg_wait_sampling`
   (`community.postgresql.postgresql_ext`, параметры `login_db`).

## Переменные роли (defaults/main.yml)

| Переменная                 | Назначение                                              |
|----------------------------|---------------------------------------------------------|
| `pg_version`               | мажорная версия PostgreSQL (17)                          |
| `pg_packages`              | список пакетов к установке                               |
| `pg_port`                  | порт кластера                                            |
| `pg_service_user/group`    | владелец каталогов и процессов                           |
| `pg_data_dir`              | каталог данных кластера                                  |
| `pg_wal_dir`               | каталог WAL                                              |
| `pg_log_dir`               | каталог журналов                                         |
| `pg_backup_dir`            | каталог бэкапов                                          |
| `pg_listen_addresses`      | адреса прослушивания                                     |
| `pg_max_connections`       | лимит подключений                                        |
| `pg_shared_buffers`        | shared_buffers                                           |
| `pg_effective_cache_size`  | effective_cache_size                                     |
| `pg_wal_keep_size`         | wal_keep_size (задел под репликацию)                     |
| `pg_base_conf_params`      | набор применяемых параметров postgresql.conf             |
| `pgdg_key_url`             | URL ключа репозитория PGDG                               |
| `pgdg_keyring_path`        | путь размещения ключа (единый, без дублей)               |
| `pgdg_sources_path`        | путь к файлу репозитория                                 |

## Требования

- Целевые хосты: Debian/Ubuntu, SSH-доступ, пользователь с sudo/root;
- На хостах доступ до `apt.postgresql.org` и `www.postgresql.org`;
- AWX/Ansible: коллекция `community.postgresql` (ставится из
  `collections/requirements.yml` в корне репозитория при обновлении проекта);
- Проверено на: ansible-core с FQCN `community.postgresql` (параметры баз:
  `login_db`, не `db`).

## Запуск

Через AWX:

```bash
awx projects sync test-bench -k --conf.host https://awx.local --conf.token <токен>
awx jobs launch install-postgresql-github -k --conf.host https://awx.local --conf.token <токен>
awx jobs monitor <job_id> -k --conf.host https://awx.local --conf.token <токен>
```

Ручной запуск:

```bash
cd test1/test_install
ansible-playbook -i inventory playbook_postgresql_install.yml
```

## Верификация после установки

```bash
systemctl status postgresql@17-main --no-pager
sudo -u postgres psql -c "SELECT version();"
sudo -u postgres psql -c "\dx"                      # оба расширения на месте
sudo -u postgres psql -c "SELECT * FROM pg_stat_statements LIMIT 1;"
ls -la /data /wal /log /backup
```

## Известные особенности

- Рестарт кластера выполняется только при изменении шаблона tune-скрипта
  (handler привязан к задаче рендера) — повторные прогоны не перезапускают СУБД;
- Задача запуска `tune_after_install.sh` выполняется при каждом прогоне
  (`changed_when: false`), сам скрипт решает, нужно ли менять конфиг;
- После рестарта перед `CREATE EXTENSION` роль ждёт готовности СУБД (10 попыток
  с задержкой 3 с), чтобы расширения не упали на connection refused;
- Токены AWX не хранятся в репозитории; PAT GitHub для push — с ограниченным сроком.
