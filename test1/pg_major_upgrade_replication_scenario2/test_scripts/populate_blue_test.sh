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

# --- 1a. Права SELECT для replicator (условие начальной синхронизации) -----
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

PUB=$("$PSQL" -XAt -p "$PORT" -d "$DB" -c "
  SELECT count(*) FROM pg_publication_tables
  WHERE pubname = 'upgrade_pub' AND schemaname = 'public' AND tablename = '${TABLE}'" \
  | tr -d '[:space:]')

if [ "$PUB" = "1" ]; then
    log "Проверка публикации: ${TABLE} присутствует в upgrade_pub."
else
    log "ПРЕДУПРЕЖДЕНИЕ: ${TABLE} НЕ видна в upgrade_pub!"
    log "Проверьте, что таблица создана в той же базе (postgres), что и публикация."
    exit 1
fi

log "Готово. Теперь можно запускать джобу роли."
