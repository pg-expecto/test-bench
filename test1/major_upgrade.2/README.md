# major_upgrade.2 — Major upgrade PostgreSQL 17 -> 18 (Ansible)

Тестовый стенд: обновление мажорной версии PostgreSQL на месте
(`pg_upgrade --link`) с полным бэкапом, проверками и откатом при сбое.

## Структура проекта (исправленная)

Роль расположена внутри `playbooks/roles/` — именно там AWX и Ansible
ищут роли относительно каталога плейбука. Каталог `roles/` на уровне
теста оставлен пустым (можно удалить); `playbooks/roles` — единственное
место хранения роли.

```
major_upgrade.2/
├── ansible.cfg                      # только для локальных запусков (AWX его не читает)
├── requirements.yml                 # внешних зависимостей нет; можно удалить
├── README.md
├── inventory/
│   └── hosts.ini
└── playbooks/
    ├── pg_major_upgrade.yml
    └── roles/
        └── pg_major_upgrade/
            ├── meta/
            │   └── main.yml
            ├── defaults/
            │   └── main.yml
            └── tasks/
                └── main.yml
```

### Почему так

Ansible ищет роль по списку путей (первым — каталог `roles/` рядом с
плейбуком). При запуске из AWX это выглядит так:

```
/runner/project/test1/major_upgrade.2/playbooks/roles
/runner/requirements_roles
/runner/.ansible/roles
/usr/share/ansible/roles
/etc/ansible/roles
/runner/project/test1/major_upgrade.2/playbooks
```

Роль, лежащая в `test1/major_upgrade.2/roles/`, в этот список не попадает —
корень проекта в поиске не участвует. Отсюда ошибка Job 481:
`the role 'pg_major_upgrade' was not found`.

### Переструктурирование

```bash
cd /tmp/ansible
mkdir -p test-bench-main/test1/major_upgrade.2/playbooks/roles
mv test-bench-main/test1/major_upgrade.2/roles/pg_major_upgrade \
   test-bench-main/test1/major_upgrade.2/playbooks/roles/
rmdir test-bench-main/test1/major_upgrade.2/roles
zip -r test-bench-main.zip test-bench-main
```

`meta/main.yml` рекомендуется добавить (минимум):

```yaml
---
galaxy_info:
  role_name: pg_major_upgrade
  author: pg-expecto
  description: Major upgrade PostgreSQL (Debian/Ubuntu, pg_upgrade --link)
  license: proprietary
  min_ansible_version: "2.15"
  platforms:
    - name: Debian
      versions: [bookworm]
    - name: Ubuntu
      versions: [jammy, noble]
dependencies: []
```

## Локальный запуск

```bash
ansible-playbook playbooks/pg_major_upgrade.yml --syntax-check
ansible-playbook playbooks/pg_major_upgrade.yml --check --diff
ansible-playbook playbooks/pg_major_upgrade.yml
ansible-playbook playbooks/pg_major_upgrade.yml --tags cleanup
```

Локально роль найдётся без дополнительной настройки: поиск `playbooks/roles`
встроен в Ansible. `ansible.cfg` из каталога теста подхватывается только при
запуске из этого каталога (`cd major_upgrade.2 && ansible-playbook ...`).

## Запуск в AWX (Job 481 / test-bench-major_upgrade-GitHub)

1. Обновите проект в AWX (Project -> Sync/Update) — из GitHub или новым zip
   (Source = Manual), либо проверьте, что Local path указывает на каталог,
   содержащий `test1/`.
2. Job Template:
   - Playbook: `test1/major_upgrade.2/playbooks/pg_major_upgrade.yml`
     (путь от корня проекта);
   - Inventory: группа `pg_servers`
     (`test1/major_upgrade.2/inventory/hosts.ini` можно загрузить как
     Source — Uploaded file);
   - Credentials: SSH-ключ целевого хоста + become (sudo).
3. Extra Variables (при необходимости) — для переопределения
   `pg_data`, `pg_wal`, `pg_log`, `pg_backup`, `pg_use_pg_wrapper`,
   `pg_run_reindex`.
4. Перед боевым запуском выполните dry-run: Launch -> Enable/Disable
   Check (`--check --diff`).

Важно: AWX запускает `ansible-playbook` из корня проекта, поэтому
`test1/major_upgrade.2/ansible.cfg` не читается. Если нужны настройки
(например, `roles_path`, `collections_path`) — либо перенесите `ansible.cfg`
в корень проекта, либо задайте их на уровне Execution Environment.

## Push в GitHub (pg-expecto/test-bench, каталог test1)

```bash
unzip -o test-bench-main.zip -d /tmp/mu2
cp -r /tmp/mu2/test-bench-main/test1/major_upgrade.2 /path/to/test-bench/test1/
cd /path/to/test-bench
git add test1/major_upgrade.2
git commit -m "test1: major_upgrade.2 — role moved to playbooks/roles (AWX fix)"
git push origin main
```

После push роль доступна по ссылкам:
- `test1/major_upgrade.2/playbooks/pg_major_upgrade.yml`
- `test1/major_upgrade.2/playbooks/roles/pg_major_upgrade/defaults/main.yml`
- `test1/major_upgrade.2/playbooks/roles/pg_major_upgrade/tasks/main.yml`

## Проверка после исправления

- `--syntax-check` локально: ошибок нет.
- В AWX после Sync проект показывает playbook
  `test1/major_upgrade.2/playbooks/pg_major_upgrade.yml`.
- Job Template запускается: pre_tasks выполняются, роль находится.
  Ошибка `the role 'pg_major_upgrade' was not found` не повторяется.
- Роль `pg_major_upgrade` в `requirements.yml` не указана — она локальная;
  если файл содержит ссылку на роль как внешнюю зависимость, удалите её,
  чтобы не мешать установке зависимостей AWX.

## Важные замечания

- Роль рассчитана на Debian/Ubuntu (apt, pg_dropcluster). Для Postgres Pro
  задайте `pg_use_pg_wrapper: true` и соответствующие `*_bindir`.
- Очистка старого кластера и пакетов выполняется только по тегу `cleanup`,
  после проверки сервиса на новой версии.
- Бэкапы остаются на том же хосте (`/backup/pg_backup`); для прод-сценариев
  выносите их на отдельное хранилище.
