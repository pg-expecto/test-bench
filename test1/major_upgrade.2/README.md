# major_upgrade.2 — Major upgrade PostgreSQL 17 -> 18 (Ansible)

Тестовый стенд: обновление мажорной версии PostgreSQL на месте
(`pg_upgrade --link`) с полным бэкапом, проверками и откатом при сбое.

## Структура проекта

```
major_upgrade.2/
├── ansible.cfg
├── requirements.yml
├── README.md
├── inventory/
│   └── hosts.ini
├── playbooks/
│   └── pg_major_upgrade.yml
└── roles/
    └── pg_major_upgrade/
        ├── defaults/
        │   └── main.yml
        └── tasks/
            └── main.yml
```

## Локальный запуск

```bash
ansible-playbook playbooks/pg_major_upgrade.yml --syntax-check
ansible-playbook playbooks/pg_major_upgrade.yml --check --diff
ansible-playbook playbooks/pg_major_upgrade.yml
ansible-playbook playbooks/pg_major_upgrade.yml --tags cleanup
```

## Загрузка в AWX (папка /test-bench)

1. Скопируйте zip на управляющий сервер AWX:
   ```bash
   scp major_upgrade.2.zip user@awx-host:/tmp/
   ssh user@awx-host 'sudo unzip -o /tmp/major_upgrade.2.zip -d /test-bench/'
   ```
   Результат: `/test-bench/major_upgrade.2/`.
2. В AWX создайте Project (Source = Manual / SCM, путь к проекту — каталог,
   содержащий `playbooks/`):
   - если проект скопирован целиком: Local path = `major_upgrade.2`
     (или корень /test-bench, если контент уже распакован в него);
   - Playbook для Job Template: `playbooks/pg_major_upgrade.yml`;
   - Inventory: группа `pg_servers` (inventory/hosts.ini можно загрузить
     отдельно как Source — Uploaded file);
   - Credentials: SSH-ключ целевого хоста + become (sudo) пароль/ключ.
3. При необходимости добавьте Extra Variables (Survey/Variables) для
   переопределения `pg_data`, `pg_wal`, `pg_log`, `pg_backup` и др.

## Push в GitHub (pg-expecto/test-bench, каталог test1)

```bash
unzip -o major_upgrade.2.zip -d /tmp/mu2
cp -r /tmp/mu2/major_upgrade.2 /path/to/test-bench/test1/
cd /path/to/test-bench
git add test1/major_upgrade.2
git commit -m "test1: add major_upgrade.2 (pg 17 -> 18, fixed role)"
git push origin main
```

После push в GitHub роль будет доступна по ссылкам:
- `test1/major_upgrade.2/playbooks/pg_major_upgrade.yml`
- `test1/major_upgrade.2/roles/pg_major_upgrade/defaults/main.yml`
- `test1/major_upgrade.2/roles/pg_major_upgrade/tasks/main.yml`

## Важные замечания

- Роль рассчитана на Debian/Ubuntu (apt, pg_dropcluster). Для Postgres Pro
  задайте `pg_use_pg_wrapper: true` и соответствующие `*_bindir`.
- Очистка старого кластера и пакетов выполняется только по тегу `cleanup`,
  после проверки сервиса на новой версии.
- Бэкапы остаются на том же хосте (`/backup/pg_backup`); для прод-сценариев
  выносите их на отдельное хранилище.
