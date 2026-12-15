# Инкрементальное резервное копирование PostgreSQL 17+

Playbook настраивает цепочки «полный + ежедневные инкременты» с использованием
`pg_basebackup`, `pg_verifybackup` и `pg_combinebackup`, а также размещает
скрипты `backup.sh`, `cleanup_backups.sh`, `verify_chain.sh` и настраивает cron.

## Требования

- PostgreSQL 17+ на целевых хостах
- Роль PostgreSQL с правами `REPLICATION` + `LOGIN` (по умолчанию `postgres`)
- Настроенная аутентификация без пароля (`.pgpass`) для пользователя `postgres`

## Запуск

```bash
ansible-playbook -i inventory/hosts.ini playbook_incremental_backup.yml
