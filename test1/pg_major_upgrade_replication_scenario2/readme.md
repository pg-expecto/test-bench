```
pg_major_upgrade_replication_scenario2/
├── inventory/
│   └── hosts.yml
├── group_vars/
│   └── all.yml
├── pg_major_upgrade_replication_scenario2.yml
└── roles/
    └── pg_major_upgrade_logical/
        ├── defaults/
        │   └── main.yml
        ├── tasks/
        │   ├── main.yml
        │   ├── preflight.yml
        │   ├── green_prepare.yml
        │   ├── logical_replication.yml
        │   ├── lag_monitor.yml
        │   ├── freeze_blue.yml
        │   ├── sync_sequences.yml
        │   ├── cutover.yml
        │   ├── promote_green.yml
        │   ├── rebuild_standby.yml
        │   └── verify.yml
        └── templates/
            └── pg_createsubscriber.sh.j2
