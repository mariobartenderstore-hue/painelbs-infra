#!/bin/sh
# Cópia de um projeto Supabase por vez: banco (pg_dump) + anexos do Storage (espelho).
set -u
LOG=/backups/backup.log
D=$(date +%Y-%m-%d_%H%M)
log() { echo "[$(date '+%F %T')] $*" >> "$LOG"; }

copiar() {
  nome=$1; ref=$2; senha=$3; chave=$4; pooler=${5:-aws-0-sa-east-1.pooler.supabase.com}
  dir=/backups/$nome; mkdir -p "$dir/banco" "$dir/arquivos"
  CON="host=$pooler port=5432 dbname=postgres user=backup_leitura.$ref sslmode=require"
  export PGPASSWORD="$senha"
  if pg_dump "$CON" -Fc -n public -n auth -n storage -n cron -n central -n etiquetas --no-owner --no-privileges -f "$dir/banco/$D.dump.tmp" 2>>"$LOG"; then
    mv "$dir/banco/$D.dump.tmp" "$dir/banco/$D.dump"
    log "$nome: banco OK ($(du -h "$dir/banco/$D.dump" | cut -f1))"
  else
    rm -f "$dir/banco/$D.dump.tmp"; log "$nome: ERRO na cópia do banco"
  fi
  # guarda 14 dias de cópias diárias; a do dia 1º de cada mês vai também para "mensal", que nunca é apagada
  if [ "$(date +%d)" = "01" ] && [ -f "$dir/banco/$D.dump" ]; then
    mkdir -p "$dir/mensal"; cp -n "$dir/banco/$D.dump" "$dir/mensal/$(date +%Y-%m).dump"
  fi
  find "$dir/banco" -name '*.dump' -mtime +14 -delete
  # anexos: lista do banco e baixa só o que falta ou mudou de tamanho
  if psql "$CON" -At -F '|' -c "select bucket_id, name, coalesce(metadata->>'size','') from storage.objects where name not like '%.emptyFolderPlaceholder'" > "/tmp/lista_$nome" 2>>"$LOG"; then
    python3 /scripts/espelhar.py "$ref" "$chave" "/tmp/lista_$nome" "$dir/arquivos" >> "$LOG" 2>&1
  else
    log "$nome: ERRO ao listar anexos"
  fi
  unset PGPASSWORD
}

log "início"
copiar hub "$HUB_REF" "$HUB_DB_SENHA" "$HUB_SERVICE_KEY"
copiar crm "$CRM_REF" "$CRM_DB_SENHA" "$CRM_SERVICE_KEY"
# o People foi criado depois e ficou no servidor aws-1 do Supabase (Hub e CRM estão no aws-0)
copiar people "$PEOPLE_REF" "$PEOPLE_DB_SENHA" "$PEOPLE_SERVICE_KEY" aws-1-sa-east-1.pooler.supabase.com
log "fim · espaço em disco: $(df -h /backups | tail -1 | awk '{print $4" livres de "$2}')"
