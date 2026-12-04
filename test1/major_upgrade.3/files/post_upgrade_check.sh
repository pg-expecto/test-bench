#!/usr/bin/env bash
# =============================================================================
# post_upgrade_check.sh — пост-проверка кластера после major upgrade (17 -> 18).
#
# Запуск:      sudo bash post_upgrade_check.sh
# Код возврата: 0 — всё чисто (FAIL=0), 1 — есть FAIL. Удобно для CI.
#
# Параметры окружения (значения по умолчанию — под раскладку psql2):
#   PG_PORT     порт кластера (5432)
#   UNIT        systemd-юнит новой СУБД (postgresql-18-custom.service)
#   PGDATA      каталог данных нового кластера (/data/pg_data)
#   PGWAL       внешний каталог WAL (/wal/pg_wal)
#   PGLOG       каталог логов (/log/pg_log)
#   BACKUP      каталог бэкапа, снятого ролью до апгрейда
#               (/backup/pg_backup/major_upgrade)
#   NEW_BINDIR  bin-каталог новой версии (/usr/lib/postgresql/18/bin)
#   OLD_VERSION старая мажорная версия (17)
#
# Статусы строк: [ OK ] / [ WARN ] / [ FAIL ] / [ INFO ]. В конце — сводка
# PASS/FAIL. Секция 6 сверяет состав баз, ролей и расширений с дампами,
# сохранёнными ролью ДО апгрейда (_db.txt, _roles.txt, _ext_postgres.txt);
# сравнение — по первому столбцу вывода psql -Aqt (разделитель '|'),
# по именам, без версий расширений (версии выводятся отдельно, чтобы
# обновление схемы не порождало ложных FAIL).
#
# Дефект 12 (post-639): проверка shared_preload_libraries — параметр обязан
# содержать pg_wait_sampling, иначе pg_wait_sampling не инициализирует
# shared memory и сборщик pg_expecto падает с "shared memory wasn't
# initialized yet".
#
# Дефекты скрипта, исправленные в этой версии (post-653):
#   - diff_names/added_names объявлялись файловыми ($1/$2), а вызывались
#     с одной строкой и herestring: под set -u это давало "$2: unbound
#     variable" и sort по строке-имени файла; секция 6 печатала ложные OK.
#     Теперь обе стороны сравнения передаются аргументами-строками.
#   - секция 5 дедуплицируется по точке монтирования (все каталоги на одной
#     ФС больше не дают четыре одинаковые строки).
#   - секция 1 различает "юнит не существует" и "юнит не активен" и в обоих
#     случаях даёт подсказку для диагностики.
#   - секция 1: INFO о времени старта постмастера с напоминанием сверить его
#     с моментом завершения job (постмастер должен подняться задачей роли).
#
# Дефект, исправленный в этой версии (post-713):
#   - секция 6: списки из бэкапа снимались выводом \l, а ACL-колонка
#     (array_to_string(datacl, E'\n')) рвёт строку результата переводами
#     строк: хвост вида "postgres=CTc/postgres" попадал в сравнение как имя
#     базы и давал ложный FAIL "база postgres=CTc/postgres из бэкапа
#     отсутствует". Теперь все три списка (_db.txt, _roles.txt,
#     _ext_postgres.txt) перед сравнением нормализуются функцией clean_bak:
#     отбрасываются заголовки и ACL-хвосты (символ "=" в первом столбце —
#     записи ACL всегда вида "роль=права/грантор", а в именах баз, ролей
#     и расширений он не встречается).
# =============================================================================
set -u   # намеренно без set -e: скрипт должен отработать все секции

# ---------------------------- Конфигурация ----------------------------------
PG_PORT="${PG_PORT:-5432}"
UNIT="${UNIT:-postgresql-18-custom.service}"
PGDATA="${PGDATA:-/data/pg_data}"
PGWAL="${PGWAL:-/wal/pg_wal}"
PGLOG="${PGLOG:-/log/pg_log}"
BACKUP="${BACKUP:-/backup/pg_backup/major_upgrade}"
NEW_BINDIR="${NEW_BINDIR:-/usr/lib/postgresql/18/bin}"
OLD_VERSION="${OLD_VERSION:-17}"

NEW_VERSION="$(basename "$(dirname "$NEW_BINDIR")" 2>/dev/null || true)"
case "$NEW_VERSION" in ''|*[!0-9]*) NEW_VERSION=18;; esac

OK=0; WARN=0; FAIL=0

_ok()   { echo "[ OK ] $*"; OK=$((OK+1)); }
_warn() { echo "[WARN] $*"; WARN=$((WARN+1)); }
_fail() { echo "[FAIL] $*"; FAIL=$((FAIL+1)); }
_info() { echo "[INFO] $*"; }
_sec()  { echo; echo "=== $* ==="; }

# Подключение к кластеру. Под root — через runuser (peer-аутентификация
# требует совпадения ОС-пользователя и роли postgres).
if [ "$(id -u)" -eq 0 ]; then
  run_psql() { runuser -u postgres -- "$NEW_BINDIR/psql" -p "$PG_PORT" -Aqtc "$@"; }
else
  run_psql() { "$NEW_BINDIR/psql" -p "$PG_PORT" -Aqtc "$@"; }
fi

# Извлечение первого столбца из вывода psql -Aqt (формат col|col|col).
first_col() { awk -F'|' 'NF>0 && $1!="" {print $1}'; }

# ИСПРАВЛЕНО (post-713): нормализация списков из бэкапных файлов.
# Вывод \l содержит ACL с переводами строк ("=Tc/postgres" и следом
# "postgres=CTc/postgres"), которые ломают построчный разбор: хвост строки
# выглядит как имя базы. clean_bak печатает только валидный первый столбец:
# непустой, не заголовок, без ACL-записей. Заодно снимает паддинг, если
# бэкапный файл когда-нибудь снимут в aligned-формате.
clean_bak() {
  awk -F'|' 'NF>0 {
    gsub(/^[ \t]+/,"",$1); gsub(/[ \t]+$/,"",$1);
    if ($1!="" && $1!="Name" && $1!="Role" && $1!="Rolname" && $1 !~ /=/) print $1
  }' "$1"
}

# ИСПРАВЛЕНО: обе стороны сравнения — аргументы-строки, а не файлы.
# Прежняя версия объявляла функции файловыми ($1/$2) и вызывалась с одной
# строкой и herestring — под set -u это падало, а sort сортировал строку
# имени файла; секция 6 выдавала ложные OK, не сверив ничего.
diff_names()  { comm -23 <(sort -u <<<"$1") <(sort -u <<<"$2"); }
added_names() { comm -13 <(sort -u <<<"$1") <(sort -u <<<"$2"); }

# ============================ 1. Сервис и доступность ========================
_sec "1. Сервис и доступность"

# ИСПРАВЛЕНО: различаем «юнит не существует» и «юнит существует, но не активен».
# Второй случай после дефекта 15 означает, что постмастер запущен вне systemd.
if systemctl cat "$UNIT" >/dev/null 2>&1; then
  if systemctl is-active --quiet "$UNIT" 2>/dev/null; then
    _ok "юнит $UNIT активен"
  else
    _fail "юнит $UNIT существует, но не активен (проверьте, чем реально запущен postmaster: ps -o pid,user,args -C postgres)"
  fi
else
  _fail "юнит $UNIT не существует (systemctl list-units --type=service | grep -i postgres)"
fi

if "$NEW_BINDIR/pg_isready" -p "$PG_PORT" -q 2>/dev/null; then
  _ok "pg_isready: сервер принимает подключения на порту $PG_PORT"
else
  _fail "pg_isready: сервер не отвечает на порту $PG_PORT"
fi

SRV_VERSION="$(run_psql 'select version()' 2>/dev/null || true)"
case "$SRV_VERSION" in
  *"PostgreSQL $NEW_VERSION"*) _ok "версия сервера: PostgreSQL $NEW_VERSION" ;;
  "")                          _fail "не удалось получить версию сервера" ;;
  *)                           _fail "версия сервера не $NEW_VERSION: $SRV_VERSION" ;;
esac

START_TIME="$(run_psql 'select pg_postmaster_start_time()' 2>/dev/null || true)"
if [ -n "$START_TIME" ]; then
  _info "сервер запущен: $START_TIME (сверьте с моментом завершения job: постмастер должен подняться задачей роли, а не вручную)"
else
  _warn "не удалось получить время старта postmaster"
fi

# =========================== 2. Состояние кластера ===========================
_sec "2. Состояние кластера (PG_VERSION, pg_controldata)"

PGVER="$(cat "$PGDATA/PG_VERSION" 2>/dev/null || true)"
if [ "$PGVER" = "$NEW_VERSION" ]; then
  _ok "$PGDATA/PG_VERSION = $NEW_VERSION"
else
  _fail "$PGDATA/PG_VERSION = '${PGVER:-<отсутствует>}', ожидалось $NEW_VERSION"
fi

CTL="$("$NEW_BINDIR/pg_controldata" "$PGDATA" 2>/dev/null || true)"
if [ -n "$CTL" ]; then
  STATE="$(awk -F': +' '/Database cluster state/{print $2}' <<<"$CTL")"
  if [ "$STATE" = "in production" ]; then
    _ok "состояние кластера: in production"
  else
    _fail "состояние кластера: '${STATE:-неизвестно}' (ожидалось in production)"
  fi
  CKSUM="$(awk -F': +' '/Data page checksum/{print $2}' <<<"$CTL")"
  _info "чексуммы страниц: ${CKSUM:-?} (сверьте со значением до апгрейда из бэкапа)"
  LCP="$(awk -F': +' '/Latest checkpoint location/{print $2}' <<<"$CTL")"
  _info "последний чекпойнт: ${LCP:-?}"
else
  _fail "pg_controldata не смог прочитать $PGDATA"
fi

# ============================ 3. Раскладка каталогов =========================
_sec "3. Раскладка каталогов (WAL, логи)"

WAL_TARGET="$(readlink -f "$PGDATA/pg_wal" 2>/dev/null || true)"
if [ -L "$PGDATA/pg_wal" ] && [ "$WAL_TARGET" = "$(readlink -f "$PGWAL")" ]; then
  _ok "$PGDATA/pg_wal -> $WAL_TARGET (симлинк корректен)"
elif [ -L "$PGDATA/pg_wal" ]; then
  _warn "$PGDATA/pg_wal — симлинк на $WAL_TARGET, ожидалось $PGWAL"
else
  _fail "$PGDATA/pg_wal не является симлинком (ожидался внешний WAL $PGWAL)"
fi

if [ -d "$PGWAL" ] && [ -n "$(ls -A "$PGWAL" 2>/dev/null)" ]; then
  WAL_FILES="$(find "$PGWAL" -type f 2>/dev/null | wc -l)"
  WAL_SIZE="$(du -sh "$PGWAL" 2>/dev/null | cut -f1)"
  _ok "каталог WAL непуст: файлов $WAL_FILES, размер $WAL_SIZE"
else
  _fail "каталог WAL $PGWAL отсутствует или пуст"
fi

if [ -d "$PGLOG" ]; then
  _ok "каталог логов $PGLOG на месте ($(ls -A "$PGLOG" 2>/dev/null | wc -l) файлов)"
else
  _warn "каталог логов $PGLOG отсутствует"
fi

# ======================= 4. Остатки прошлых запусков =========================
_sec "4. Остатки прошлых запусков (карантины, переименования)"

LEFTOVERS=0
check_leftover() {   # $1 — путь или шаблон
  local m
  for m in $1; do
    if [ -e "$m" ]; then
      _warn "остаток: $m ($(du -sh "$m" 2>/dev/null | cut -f1)); перед удалением проверьте содержимое PG_VERSION"
      LEFTOVERS=$((LEFTOVERS+1))
    fi
  done
}
check_leftover "${PGDATA}_${OLD_VERSION}"
check_leftover "/data/pg_data_failed_*"
check_leftover "/data/old_pg_data_*"
check_leftover "/wal/old_pg_wal_*"
check_leftover "/log/old_pg_log_*"
[ "$LEFTOVERS" -eq 0 ] && _ok "остатков прошлых запусков не обнаружено"

# ============================ 5. Свободное место =============================
_sec "5. Свободное место на дисках"

# ИСПРАВЛЕНО: дедупликация по точке монтирования — несколько каталогов на
# одной ФС дают одну строку вместо повторов.
check_df() {   # $1 — точка монтирования/каталог
  local dir="$1" line pct mp
  [ -d "$dir" ] || { _warn "каталог $dir отсутствует — свободное место не проверено"; return; }
  line="$(df -P "$dir" 2>/dev/null | awk 'NR==2{print $5" "$6}')"
  pct="${line%% *}"; mp="${line##* }"
  pct="${pct%\%}"
  if [ -z "$pct" ] || [ "$pct" = "-" ]; then
    _warn "не удалось определить заполненность $dir"
  elif [ "$pct" -ge 90 ]; then
    _fail "заполненность $mp: ${pct}% (критично, >=90%)"
  elif [ "$pct" -ge 80 ]; then
    _warn "заполненность $mp: ${pct}% (близко к пределу, >=80%)"
  else
    _ok "заполненность $mp: ${pct}%"
  fi
}
SEEN_MOUNTS=""
check_df_once() {   # $1 — каталог; пропускает точку монтирования, уже проверенную
  local dir="$1" mp
  [ -d "$dir" ] || return
  mp="$(df -P "$dir" 2>/dev/null | awk 'NR==2{print $6}')"
  case " $SEEN_MOUNTS " in
    *" $mp "*) return ;;
  esac
  SEEN_MOUNTS="$SEEN_MOUNTS $mp"
  check_df "$dir"
}
check_df_once "$PGDATA"
check_df_once "$PGWAL"
check_df_once "$PGLOG"
check_df_once "$(dirname "$BACKUP")"

# ======================= 6. Сверка с состоянием «до» =========================
_sec "6. Сверка баз/ролей/расширений с дампами из бэкапа"

if [ ! -d "$BACKUP" ]; then
  _fail "каталог бэкапа $BACKUP недоступен — сверка с «до» невозможна"
else
  # --- Базы (первый столбец; бэкап снят из \l, нормализуем clean_bak) ---
  CUR_DBS="$(run_psql 'select datname from pg_database' 2>/dev/null | first_col | sort -u)"
  BAK_DBS="$(clean_bak "$BACKUP/_db.txt" 2>/dev/null | sort -u)"
  if [ -n "$BAK_DBS" ]; then
    MISS="$(diff_names "$BAK_DBS" "$CUR_DBS")"
    ADD="$(added_names "$BAK_DBS" "$CUR_DBS")"
    if [ -z "$MISS" ]; then
      _ok "все базы из бэкапа присутствуют ($(echo "$BAK_DBS" | wc -l) шт.)"
    else
      for db in $MISS; do _fail "база $db из бэкапа отсутствует"; done
    fi
    [ -n "$ADD" ] && _info "новые базы после апгрейда: $(echo $ADD | tr '\n' ' ')"
  else
    _warn "$BACKUP/_db.txt пуст или недоступен — сверка баз не выполнена"
  fi

  # --- Роли (первый столбец \du+; нормализуем clean_bak) ---
  CUR_ROLES="$(run_psql 'select rolname from pg_roles' 2>/dev/null | first_col | sort -u)"
  BAK_ROLES="$(clean_bak "$BACKUP/_roles.txt" 2>/dev/null | sort -u)"
  if [ -n "$BAK_ROLES" ]; then
    MISS="$(diff_names "$BAK_ROLES" "$CUR_ROLES")"
    ADD="$(added_names "$BAK_ROLES" "$CUR_ROLES")"
    if [ -z "$MISS" ]; then
      _ok "все роли из бэкапа присутствуют ($(echo "$BAK_ROLES" | wc -l) шт.)"
    else
      for r in $MISS; do _fail "роль $r из бэкапа отсутствует"; done
    fi
    [ -n "$ADD" ] && _info "новые роли после апгрейда: $(echo $ADD | tr '\n' ' ')"
  else
    _warn "$BACKUP/_roles.txt пуст или недоступен — сверка ролей не выполнена"
  fi

  # --- Расширения (первый столбец \dx: Name|Version|Schema|Description;
  #     нормализуем clean_bak единообразно) ---
  CUR_EXT="$(run_psql 'select extname from pg_extension' 2>/dev/null | first_col | sort -u)"
  BAK_EXT="$(clean_bak "$BACKUP/_ext_postgres.txt" 2>/dev/null | sort -u)"
  if [ -n "$BAK_EXT" ]; then
    MISS="$(diff_names "$BAK_EXT" "$CUR_EXT")"
    ADD="$(added_names "$BAK_EXT" "$CUR_EXT")"
    if [ -z "$MISS" ]; then
      _ok "все расширения из бэкапа установлены ($(echo "$BAK_EXT" | wc -l) шт.)"
    else
      for e in $MISS; do _fail "расширение $e из бэкапа отсутствует"; done
    fi
    [ -n "$ADD" ] && _info "новые расширения после апгрейда: $(echo $ADD | tr '\n' ' ')"
  else
    _warn "$BACKUP/_ext_postgres.txt пуст или недоступен — сверка расширений не выполнена"
  fi

  # --- Версии расширений (INFO: обновление схемы — норма) ---
  EXTVER="$(run_psql "select extname||'|'||extversion from pg_extension where extname in ('pg_stat_statements','pg_wait_sampling')" 2>/dev/null || true)"
  [ -n "$EXTVER" ] && _info "версии расширений сейчас: $(echo $EXTVER | tr '\n' ' ')"
fi

# ============================ 7. Конфигурация ================================
_sec "7. Конфигурация (файлы, SHOW-параметры)"

for f in pg_hba.conf pg_ident.conf postgresql.conf; do
  if [ -f "$PGDATA/$f" ]; then
    OWNER="$(stat -c '%U' "$PGDATA/$f" 2>/dev/null)"
    MODE="$(stat -c '%a' "$PGDATA/$f" 2>/dev/null)"
    _ok "$PGDATA/$f на месте (owner=$OWNER, mode=$MODE)"
  else
    _fail "$PGDATA/$f отсутствует"
  fi
done

# Дефект 12: параметр обязан быть задан и содержать pg_wait_sampling.
SPL="$(run_psql 'show shared_preload_libraries' 2>/dev/null || true)"
if [ -z "$SPL" ]; then
  _fail "shared_preload_libraries пуст — pg_wait_sampling/pg_stat_statements не загружены"
elif echo "$SPL" | grep -q pg_wait_sampling; then
  _ok "shared_preload_libraries содержит pg_wait_sampling: $SPL"
else
  _fail "shared_preload_libraries = '$SPL' — pg_wait_sampling отсутствует в списке"
fi

for p in listen_addresses archive_mode; do
  V="$(run_psql "show $p" 2>/dev/null || true)"
  [ -n "$V" ] && _info "$p = $V"
done

ENC="$(run_psql "show server_encoding" 2>/dev/null || true)"
if [ "$ENC" = "UTF8" ]; then
  _ok "server_encoding = UTF8"
else
  _warn "server_encoding = '${ENC:-?}' (сверьте с бэкапом: в кластере до апгрейда было UTF8)"
fi

# ========================== 8. Библиотеки новой версии =======================
_sec "8. Библиотеки новой версии и артефакты pg_upgrade"

LIBDIR="$NEW_BINDIR/../lib"
for lib in pg_wait_sampling pg_stat_statements; do
  if [ -f "$LIBDIR/$lib.so" ]; then
    _ok "$LIBDIR/$lib.so установлен"
  else
    _fail "$LIBDIR/$lib.so отсутствует"
  fi
done

UPD_DIR="$PGDATA/pg_upgrade_output.d"
if [ ! -e "$UPD_DIR" ]; then
  _ok "$UPD_DIR отсутствует (артефактов pg_upgrade нет)"
elif [ -z "$(ls -A "$UPD_DIR" 2>/dev/null)" ]; then
  _ok "$UPD_DIR пуст"
else
  _warn "$UPD_DIR содержит артефакты pg_upgrade: $(ls "$UPD_DIR" | tr '\n' ' ')"
fi

# =========================== 9. Ручные проверки ==============================
_sec "9. Что проверить вручную"

_info "скрипт pg_expecto.sh: /postgres/pg_expecto/sh/pg_expecto.sh (лог и .err рядом)"
_info "нагрузочный тест load_test.sh (cron @daily) — проверить первый успешный ночной прогон"
_info "подтянуть схемы расширений при желании: ALTER EXTENSION pg_wait_sampling UPDATE; (в postgres и expecto_db)"
_info "удалить карантин job 613: ls -d /data/pg_data_failed_* 2>/dev/null"
_info "функциональная проверка приложения поверх expecto_db (pg_upgrade --link не оставляет независимой копии)"

# ============================== Сводка ======================================
echo
echo "==========================================="
echo "ИТОГО: OK=$OK  WARN=$WARN  FAIL=$FAIL"
if [ "$FAIL" -eq 0 ]; then
  echo "СТАТУС: PASS"
else
  echo "СТАТУС: FAIL — требуется разбор пунктов выше"
fi
echo "==========================================="

[ "$FAIL" -eq 0 ] && exit 0 || exit 1
