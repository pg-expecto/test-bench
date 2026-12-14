# postgresql_pitr_restore

Ansible-роль для восстановления кластера PostgreSQL 17+ из цепочки
инкрементальных бэкапов (`pg_basebackup` + `pg_combinebackup`) с
поддержкой Point-in-Time Recovery (PITR).

## Параметры (Survey в AWX)

| Переменная               | Тип            | По умолчанию          | Описание |
|--------------------------|----------------|-----------------------|----------|
| `pg_backup_dir`          | text           | `/backup/pg_backup`   | Каталог с цепочками `full_*` / `inc_*` |
| `pg_restore_target_time` | text           | `NULL`                | Точка времени (`YYYYMMDD HH24:MI`) или `NULL` для полного восстановления |
| `pg_version`             | multiplechoice | `17`                  | Мажорная версия PostgreSQL |
| `pg_data_dir`            | text           | `/data/pg_data`       | Целевой PGDATA |
| `pg_wal_dir`             | text           | `/wal/pg_wal`         | Целевой каталог WAL |
| `pg_log_dir`             | text           | `/log/pg_log`         | Каталог логов |
| `pg_check_mount_points`  | multiplechoice | `false`               | Проверять, что каталоги являются точками монтирования |

## Логика работы

1. Проверяется, что `pg_data_dir` и `pg_wal_dir` **пусты** (или не существуют).
   Если в них есть файлы — роль останавливается с ошибкой.
2. В `pg_backup_dir` выбирается последний `full_*` и все вложенные `inc_*`
   (сортировка по имени).
3. Выполняется `pg_combinebackup` — склейка цепочки в `pg_data_dir`.
4. Если `pg_restore_target_time` не `NULL`:
   - создаётся `recovery.signal`;
   - в `postgresql.auto.conf` прописываются `restore_command`,
     `recovery_target_time`, `recovery_target_action = 'promote'`.
5. Запускается PostgreSQL через `pg_ctl start` с логом в `pg_log_dir`.

## Пример запуска в AWX

```yaml
- hosts: postgres_hosts
  become: true
  roles:
    - role: postgresql_pitr_restore
      vars:
        pg_restore_target_time: "20261214 15:30"
        pg_check_mount_points: true
