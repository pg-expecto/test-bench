# Ansible-роль postgresql

Установка и настройка PostgreSQL из репозитория PGDG на группу серверов `psql_nodes`.

## Предусловия

- Точки монтирования `/data`, `/wal`, `/log` (и `/backup`, если он на отдельной ФС)
  подготовлены средствами LVM/cloud-init/fstab **до** запуска роли. Роль проверяет
  их наличие и свободное место через assert и останавливается с понятной ошибкой.
- Если `/backup` не на отдельной ФС — уберите его из `pg_mount_points` в `defaults/main.yml`.
- Сравнение путей в assert идёт по точному совпадению строк: `/data/` со слэшем
  в fstab не совпадёт с `/data`. Проверьте вид путей:
  `ansible psql_nodes -i hosts.ini -m setup -a "filter=ansible_mounts"`.

## Структура

    playbook_postgresql_install.yml
    roles/postgresql/
      defaults/main.yml    # переменные: версия, пути, параметры кластера, PGDG
      tasks/main.yml       # оркестрация: install -> dirs -> configure -> tune
      tasks/install.yml    # PGDG: пакеты, каталог ключа, ключ, sources, установка
      tasks/dirs.yml       # assert'ы монтирования, пользователь, каталоги
      tasks/configure.yml  # pg_createcluster, параметры, запуск сервиса
      tasks/tune.yml       # tune_after_install.sh из шаблона
      templates/pgdg.sources.j2
      templates/tune_after_install.sh.j2
      handlers/main.yml    # apt update, restart postgresql

## Запуск

    ansible-playbook -i hosts.ini playbook_postgresql_install.yml            # реальный запуск
    ansible-playbook -i hosts.ini playbook_postgresql_install.yml --check    # сухой прогон

Версия СУБД запрашивается интерактивно (vars_prompt). В AWX vars_prompt не работает —
создайте Survey-поле `pg_version` в шаблоне задания; extra_vars переопределят дефолт.

## Проверки

    ansible-playbook -i hosts.ini playbook_postgresql_install.yml --syntax-check
    yamllint roles/ && ansible-lint roles/
    ansible psql_nodes -i hosts.ini -m ping
    ansible-inventory -i hosts.ini --graph

## Проверка результата на хостах

    ls -ld /data/pg_data /wal/pg_wal /log/pg_log /backup   # postgres:postgres
    psql -U postgres -c "SHOW data_directory;"             # /data/pg_data
    ls -l /usr/local/bin/tune_after_install.sh             # 750 root:root
    systemctl status postgresql@17-main

## История исправлений

- `meta/main.yml`: зависимость от коллекции community.postgresql перенесена
  из `dependencies` (там допустимы только роли) в декларацию `collections`.
  Текущие задачи используют только ansible.builtin, коллекция понадобится
  позже для управления пользователями и БД.
- `tasks/install.yml`: перед скачиванием ключа PGDG добавлено создание каталога
  `/usr/share/postgresql-common/pgdg` — без него get_url падает
  с "Destination ... does not exist", т.к. каталог создаётся пакетом
  postgresql-common, который ставится позже.
