#!/usr/bin/env bash
# verify_chain.sh — тестовая склейка последней цепочки
set -euo pipefail

CHAIN="$(ls -1d /backup/pg_backup/full_* 2>/dev/null | sort | tail -1)"
[[ -z "$CHAIN" ]] && { echo "Цепочек нет"; exit 1; }

RESTORE_DIR="$(mktemp -d /tmp/pg_restore_test.XXXXXX)"
trap 'rm -rf "$RESTORE_DIR"' EXIT

BACKUPS=("${CHAIN}/data")
while IFS= read -r inc; do
    BACKUPS+=("${inc}/data")
done < <(find "$CHAIN" -maxdepth 1 -type d -name 'inc_*' | sort)

echo "Склейка цепочки $CHAIN (${#BACKUPS[@]} частей)..."
pg_combinebackup -o "$RESTORE_DIR" --no-sync "${BACKUPS[@]}"

echo "Верификация результата..."
pg_verifybackup "$RESTORE_DIR"

echo "Цепочка $CHAIN ВОССТАНАВЛИВАЕТСЯ УСПЕШНО."
