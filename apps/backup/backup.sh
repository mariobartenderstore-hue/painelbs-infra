#!/bin/sh
# Cópia de um projeto Supabase por vez: banco (pg_dump) + anexos do Storage (espelho).
# Toda semana (domingo, ou se ainda não houver): teste de restauração do banco do People num Postgres temporário
# e cópia externa criptografada (chave pública em chave-externa.txt; a privada fica só com o Mario) no Storage do Hub.
# No fim grava /backups/status/ultimo.json (sem dados pessoais), que o app de ponto lê para avisar no WhatsApp se falhar.
set -u
LOG=/backups/backup.log
D=$(date +%Y-%m-%d_%H%M)
ST=/backups/status
RES=/tmp/resultado.txt
mkdir -p "$ST"; : > "$RES"
log() { echo "[$(date '+%F %T')] $*" >> "$LOG"; }
res() { echo "$*" >> "$RES"; }

copiar() {
  nome=$1; ref=$2; senha=$3; chave=$4; pooler=${5:-aws-0-sa-east-1.pooler.supabase.com}
  dir=/backups/$nome; mkdir -p "$dir/banco" "$dir/arquivos"
  CON="host=$pooler port=5432 dbname=postgres user=backup_leitura.$ref sslmode=require"
  export PGPASSWORD="$senha"
  if pg_dump "$CON" -Fc -n public -n auth -n storage -n cron -n central -n etiquetas --no-owner --no-privileges -f "$dir/banco/$D.dump.tmp" 2>>"$LOG"; then
    mv "$dir/banco/$D.dump.tmp" "$dir/banco/$D.dump"
    log "$nome: banco OK ($(du -h "$dir/banco/$D.dump" | cut -f1))"
    res "banco $nome ok $(du -k "$dir/banco/$D.dump" | cut -f1)"
  else
    rm -f "$dir/banco/$D.dump.tmp"; log "$nome: ERRO na cópia do banco"
    res "banco $nome erro 0"
  fi
  # guarda 14 dias de cópias diárias; a do dia 1º de cada mês vai também para "mensal", que nunca é apagada
  if [ "$(date +%d)" = "01" ] && [ -f "$dir/banco/$D.dump" ]; then
    mkdir -p "$dir/mensal"; cp -n "$dir/banco/$D.dump" "$dir/mensal/$(date +%Y-%m).dump"
  fi
  find "$dir/banco" -name '*.dump' -mtime +14 -delete
  # anexos: lista do banco e baixa só o que falta ou mudou de tamanho
  # videos-produto fica fora: os clipes passam de 300 MB, não cabem na memória deste container e encheriam o disco
  if psql "$CON" -At -F '|' -c "select bucket_id, name, coalesce(metadata->>'size','') from storage.objects where name not like '%.emptyFolderPlaceholder' and bucket_id not in ('backup-externo','videos-produto')" > "/tmp/lista_$nome" 2>>"$LOG"; then
    saida=$(python3 /scripts/espelhar.py "$ref" "$chave" "/tmp/lista_$nome" "$dir/arquivos" 2>&1)
    echo "$saida" >> "$LOG"
    novos=$(echo "$saida" | sed -n 's/.*anexos novos \([0-9]*\), erros \([0-9]*\).*/\1/p' | tail -1)
    erros=$(echo "$saida" | sed -n 's/.*anexos novos \([0-9]*\), erros \([0-9]*\).*/\2/p' | tail -1)
    res "anexos $nome ok ${novos:-0} ${erros:-0}"
  else
    log "$nome: ERRO ao listar anexos"
    res "anexos $nome erro 0 0"
  fi
  unset PGPASSWORD
}

# Restaura o banco do People mais recente num Postgres temporário e confere se as tabelas principais têm dados.
testar_restauracao() {
  arq=$(ls -1t /backups/people/banco/*.dump 2>/dev/null | head -1)
  if [ -z "$arq" ]; then res "restauracao erro sem-arquivo"; return; fi
  T=/tmp/pgteste; rm -rf "$T"; mkdir -p "$T"; chown postgres:postgres "$T"
  INITDB=$(command -v initdb); PGCTL=$(command -v pg_ctl)
  if ! su postgres -c "$INITDB -D $T/dados -U postgres --auth=trust -E UTF8" > "$T/initdb.log" 2>&1; then
    res "restauracao erro initdb"; log "restauração: ERRO no initdb"; rm -rf "$T"; return
  fi
  if ! su postgres -c "$PGCTL -D $T/dados -l $T/pg.log -w -o '-p 55432 -k $T -c listen_addresses= -c shared_buffers=32MB' start" > /dev/null 2>&1; then
    res "restauracao erro start"; log "restauração: ERRO ao subir o Postgres temporário"; rm -rf "$T"; return
  fi
  P="psql -h $T -p 55432 -U postgres -q -At"
  $P -d postgres -c "create database teste" > /dev/null 2>&1
  for r in anon authenticated service_role authenticator supabase_admin supabase_auth_admin supabase_storage_admin dashboard_user; do
    $P -d teste -c "create role $r nologin" > /dev/null 2>&1
  done
  $P -d teste -c "create schema if not exists extensions; create extension if not exists pgcrypto schema extensions; create extension if not exists \"uuid-ossp\" schema extensions" > /dev/null 2>&1
  pg_restore -h "$T" -p 55432 -U postgres -d teste -n public --no-owner --no-privileges "$arq" 2> "$T/restore.err"
  avisos=$(grep -c "error" "$T/restore.err")
  cont=$($P -d teste -c "select (select count(*) from public.profiles)||' '||(select count(*) from public.vinculos)||' '||(select count(*) from public.ocorrencias)||' '||(select count(*) from pg_tables where schemaname='public')" 2>/dev/null)
  su postgres -c "$PGCTL -D $T/dados -m fast -w stop" > /dev/null 2>&1
  rm -rf "$T"
  set -- $cont
  if [ "${1:-0}" -gt 0 ] 2>/dev/null && [ "${2:-0}" -gt 0 ] && [ "${3:-0}" -gt 0 ]; then
    res "restauracao ok $(basename "$arq") ${1} ${2} ${3} ${4:-0} ${avisos}"
    log "restauração People OK: $(basename "$arq") · pessoas ${1} · vínculos ${2} · ocorrências ${3} · tabelas ${4:-0} · avisos ${avisos}"
  else
    res "restauracao erro dados $(basename "$arq")"
    log "restauração People: ERRO, tabelas vazias ou ausentes ($cont)"
  fi
}

# Cópia externa: últimos bancos dos 3 projetos + anexos do People, criptografados com a chave do Mario, no Storage do Hub.
copia_externa() {
  dia=$(date +%Y-%m-%d)
  W=/backups/externo-tmp; rm -rf "$W"; mkdir -p "$W/pacote"
  for p in hub crm people; do
    ult=$(ls -1t /backups/$p/banco/*.dump 2>/dev/null | head -1)
    [ -n "$ult" ] && cp "$ult" "$W/pacote/$p-$(basename "$ult")"
  done
  [ -d /backups/people/arquivos ] && tar -C /backups/people -cf "$W/pacote/people-anexos.tar" arquivos
  if ! tar -C "$W" -cf - pacote | age -r "$(cat /scripts/chave-externa.txt)" -o "$W/painelbs-$dia.tar.age"; then
    res "externo erro criptografia"; log "cópia externa: ERRO ao criptografar"; rm -rf "$W"; return
  fi
  rm -rf "$W/pacote"
  kb=$(du -k "$W/painelbs-$dia.tar.age" | cut -f1)
  split -b 45m "$W/painelbs-$dia.tar.age" "$W/painelbs-$dia.tar.age.parte-"
  rm -f "$W/painelbs-$dia.tar.age"
  partes=0; falhas=0
  for f in "$W"/painelbs-"$dia".tar.age.parte-*; do
    partes=$((partes + 1))
    if ! curl -sS -f -o /dev/null --max-time 900 -X POST \
      "https://$HUB_REF.supabase.co/storage/v1/object/backup-externo/$dia/$(basename "$f")" \
      -H "Authorization: Bearer $HUB_SERVICE_KEY" -H "apikey: $HUB_SERVICE_KEY" \
      -H "Content-Type: application/octet-stream" -H "x-upsert: true" --data-binary @"$f" 2>>"$LOG"; then
      falhas=$((falhas + 1))
    fi
  done
  rm -rf "$W"
  if [ "$falhas" = 0 ] && [ "$partes" -gt 0 ]; then
    res "externo ok $dia $partes $kb"; log "cópia externa OK: $dia · $partes parte(s) · $((kb / 1024)) MB"
  else
    res "externo erro envio $falhas/$partes"; log "cópia externa: ERRO no envio ($falhas de $partes partes)"
  fi
}

log "início"
copiar hub "$HUB_REF" "$HUB_DB_SENHA" "$HUB_SERVICE_KEY"
copiar crm "$CRM_REF" "$CRM_DB_SENHA" "$CRM_SERVICE_KEY"
# o People foi criado depois e ficou no servidor aws-1 do Supabase (Hub e CRM estão no aws-0)
copiar people "$PEOPLE_REF" "$PEOPLE_DB_SENHA" "$PEOPLE_SERVICE_KEY" aws-1-sa-east-1.pooler.supabase.com
# semanal: domingo, ou se ainda não existe teste/cópia externa registrados
if [ "$(date +%u)" = "7" ] || [ ! -f "$ST/restauracao.json" ] || [ ! -f "$ST/externo.json" ]; then
  testar_restauracao
  copia_externa
fi
res "disco $(df -k /backups | tail -1 | awk '{print $4" "$2}')"
python3 /scripts/status.py "$RES" "$ST" >> "$LOG" 2>&1
log "fim · espaço em disco: $(df -h /backups | tail -1 | awk '{print $4" livres de "$2}')"
