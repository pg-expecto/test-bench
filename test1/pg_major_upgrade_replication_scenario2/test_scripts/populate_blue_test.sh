#!/usr/bin/env bash
# ============================================================================
# populate_blue_test.sh — тестовое наполнение blue для отладки роли
# pg_major_upgrade_logical (сценарий 2, Blue/Green через логическую репликацию).
#
# ВНИМАНИЕ: это вспомогательный тестовый скрипт, НЕ часть роли.
# Создаёт таблицу bench_log и 100 тестовых строк в базе postgres на
# blue-primary (psql1, порт 5432). Таблица публикуется автоматически
# существующей публикацией upgrade_pub (FOR ALL TABLES).
#
# Назначение: у роли мажорного обновления не должно быть фазы наполнения —
# реальные таблицы и нагрузка подключаются после отладки роли. Скрипт нужен,
# чтобы проверить конвейер логической репликации (CREATE SUBSCRIPTION,
# начальная синхронизация, cutover) на реальных строках.
#
# GRANT SELECT (Job 1972): sync-воркер начальной синхронизации выполняет
# COPY под учётной записью подключения (replicator) и требует SELECT на
# публикуемые таблицы. Без выдачи прав копирование падает с
# "permission denied for table bench_log", таблица остаётся в
# srsubstate='d', а слот pg_*_sync_* — сиротой. Право выдаётся при каждом
# запуске скрипта (идемпотентно).
#
# Проверка публикации: устойчива к обеим каноническим формам —
# FOR ALL TABLES (puballtables=t, таблица не перечисляется в
# pg_publication_tables) и явному перечислению таблиц.
#
# Идемпотентность: таблица — IF NOT EXISTS; строки вставляются только
# в пустую таблицу (повторный запуск не дублирует данные).
#
# Запуск: sudo -u postgres ./populate_blue_test.sh
# (под postgres — peer-аутентификация по unix-сокету, пароль не нужен)
#
# Проверка результата: SELECT count(*) FROM bench_log;  → 100
# ============================================================================

set -euo pipefail

PSQL="${PSQL:-/usr/lib/postgresql/17/bin/psql}"
PORT="${PORT:-5432}"
DB="${DB:-postgres}"
TABLE="${TABLE:-bench_log}"
ROWS="${ROWS:-100}"
REPLICATION_USER="${REPLICATION_USER:-replicator}"
PUBNAME="${PUBNAME:-upgrade_pub}"

log() { echo "[populate_blue_test] $*"; }

# --- 1. Таблица -------------------------------------------------------------
log "Создание таблицы ${TABLE} (IF NOT EXISTS)..."
"$PSQL" -XAt -v ON_ERROR_STOP=1 -p "$PORT" -d "$DB" -c "
  CREATE TABLE IF NOT EXISTS ${TABLE} (
    id          serial PRIMARY KEY,
    payload     text NOT NULL,
    created_at  timestamptz NOT NULL DEFAULT now()
  )"
log "Таблица ${TABLE} готова."

# --- 1a. Права SELECT для replicator (условие начальной синхронизации) ------
# Sync-воркер подписки копирует таблицу под учётной записью подключения;
# без SELECT COPY падает с permission denied (Job 1972: srsubstate='d',
# count=0 на green, слот pg_*_sync_* остался сиротой). GRANT идемпотентен.
log "Выдача SELECT на ${TABLE} для ${REPLICATION_USER}..."
"$PSQL" -XAt -v ON_ERROR_STOP=1 -p "$PORT" -d "$DB" -c \
  "GRANT SELECT ON ${TABLE} TO ${REPLICATION_USER}"
log "Права SELECT выданы."

# --- 2. Вставка данных (только в пустую таблицу) ----------------------------
COUNT=$("$PSQL" -XAt -p "$PORT" -d "$DB" -c "SELECT count(*) FROM ${TABLE}")
COUNT=$(echo "$COUNT" | tr -d '[:space:]')

if [ "$COUNT" -gt 0 ]; then
    log "Таблица ${TABLE} уже содержит ${COUNT} строк — вставка пропущена (идемпотентность)."
else
    log "Вставка ${ROWS} тестовых строк..."
    "$PSQL" -XAt -v ON_ERROR_STOP=1 -p "$PORT" -d "$DB" -c "
      INSERT INTO ${TABLE} (payload)
      SELECT 'message-' || g || '-blue' FROM generate_series(1, ${ROWS}) g"
    log "Вставлено ${ROWS} строк."
fi

# --- 3. Контроль ------------------------------------------------------------
FINAL=$("$PSQL" -XAt -p "$PORT" -d "$DB" -c "SELECT count(*) FROM ${TABLE}" | tr -d '[:space:]')
log "Итог: ${TABLE} содержит ${FINAL} строк (базовый счётчик для verify после cutover)."

# --- 3a. Проверка публикации (устойчива к FOR ALL TABLES) -------------------
# При puballtables=true таблицы не перечисляются в pg_publication_tables,
# поэтому ноль строк там — не ошибка. Считаем публикацию покрывающей таблицу,
# если она FOR ALL TABLES ИЛИ таблица перечислена явно.
PUB=$("$PSQL" -XAt -p "$PORT" -d "$DB" -c "
  SELECT CASE
           WHEN coalesce((SELECT puballtables FROM pg_publication
                          WHERE pubname = '${PUBNAME}'), false)
             THEN 1
           ELSE (SELECT count(*) FROM pg_publication_tables
                 WHERE pubname = '${PUBNAME}'
                   AND schemaname = 'public' AND tablename = '${TABLE}')
         END" | tr -d '[:space:]')

if [ "$PUB" = "1" ]; then
    log "Проверка публикации: ${TABLE} публикуется ${PUBNAME} (FOR ALL TABLES или явное перечисление)."
else
    log "ПРЕДУПРЕЖДЕНИЕ: ${TABLE} НЕ публикуется ${PUBNAME}!"
    log "Проверьте существование публикации и её определение: SELECT puballtables FROM pg_publication WHERE pubname='${PUBNAME}'."
    exit 1
fi

# --- 3b. Проверка права SELECT у replicator (контроль условия копии) --------
PRIV=$("$PSQL" -XAt -p "$PORT" -d "$DB" -c \
  "SELECT has_table_privilege('${REPLICATION_USER}', '${TABLE}', 'SELECT')" \
  | tr -d '[:space:]')

if [ "$PRIV" = "t" ]; then
    log "Проверка прав: ${REPLICATION_USER} имеет SELECT на ${TABLE}."
else
    log "ПРЕДУПРЕЖДЕНИЕ: у ${REPLICATION_USER} НЕТ SELECT на ${TABLE}!"
    log "Начальная синхронизация упадёт с permission denied. Выполните: GRANT SELECT ON ${TABLE} TO ${REPLICATION_USER};"
    exit 1
fi

log "Готово. Теперь можно запускать джобу роли."
