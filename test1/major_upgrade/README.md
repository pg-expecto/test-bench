# major_upgrade — поэтапное обновление версии PostgreSQL

Обновление через pg_upgrade (15 -> 16 по умолчанию; версии задаются при запуске).

## Ключевая логика

Версии и режимы обновления задаются ОДИН РАЗ при ПЕРВОМ запуске этапа
pre-checks в AWX (Extra Variables) и сохраняются на целевом хосте в
/etc/ansible/facts.d/pg_upgrade.fact. Все последующие этапы читают
параметры из этого файла - повторно указывать их не нужно.

Изменить зафиксированные параметры можно, удалив fact-файл на хосте:
    ssh psql2 sudo rm /etc/ansible/facts.d/pg_upgrade.fact
и перезапустив pre-checks с новыми значениями.

## Запуск в AWX (шаблон major_upgrade-postgresql-github)

1. В настройках шаблона включите Prompt on launch для Extra Variables.

2. Этапы (Limit - один хост из группы psql_nodes):

   | # | Limit | Tags              | Extra Variables                              |
   |---|-------|-------------------|----------------------------------------------|
   | 1 | psql2 | pre-checks        | pg_old_version: 15, pg_new_version: 16,      |
   |   |       |                   | pg_upgrade_mode: link                        |
   | 2 | psql2 | backup            | -                                            |
   | 3 | psql2 | install-new       | -                                            |
   | 4 | psql2 | pre-checks        | - (повторный запуск: отчёт pg_upgrade --check)|
   | 5 | psql2 | migrate,switchover| pg_upgrade_confirm: true                     |

## Теги роли

- pre-checks   - фиксация параметров первого запуска + проверки + pg_upgrade --check
- backup       - логический дамп кластера текущей версии (pg_dumpall)
- install-new  - установка пакетов новой версии (кластер не создаётся)
- migrate      - миграция данных pg_upgrade (требует pg_upgrade_confirm: true)
- switchover   - перенос конфигурации и запуск кластера новой версии
- rollback     - откат (тег never - только явный запуск)

## Переменные

- pg_old_version / pg_new_version - версии (задаются на первом запуске pre-checks)
- pg_upgrade_mode - link (по умолчанию; экономит место и время) или copy
  (старый каталог данных остаётся нетронутым - проще откат)
- pg_upgrade_transfer_mode - параметр переноса (copy по умолчанию)
- pg_upgrade_confirm - подтверждение миграции (true на этапе migrate)
- pg_new_packages_extra - дополнительные пакеты новой версии (расширения)

Внимание: в режиме link после migrate старый каталог данных опустошается -
откат возможен только восстановлением из дампа этапа backup.
