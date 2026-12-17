````
config_change/
├── playbook_config_change.yml       # Точка входа
└── roles/
    └── postgresql_config/
        ├── defaults/
        │   └── main.yml             # Переменные по умолчанию
        ├── handlers/
        │   └── main.yml             # Обработчики (рестарт)
        ├── tasks/
        │   ├── main.yml             # Диспетчер задач
        │   ├── validate.yml         # Проверка параметров
        │   ├── backup.yml           # Резервное копирование
        │   ├── apply.yml            # Применение ALTER SYSTEM SET
        │   └── report.yml           # Формирование протокола
        └── meta/
            └── main.yml
