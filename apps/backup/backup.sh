#!/bin/sh
# Cópia de um projeto Supabase por vez: banco (pg_dump) + anexos do Storage (espelho).
# Toda semana (domingo, ou se ainda não houver): teste de restauração do banco do People num Postgres temporário
# e cópia externa criptografada (chave pública em chave-externa.txt; a privada fica só com o Mario) no Storage do Hub.
# O n8n e a Evolution são copiados antes, às 02h20, pelo servidor.sh (roda no servidor, fora deste container).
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
  nome=$1; ref=$2; senha=$3; chave=$4; pooler=${5:-aws-0-sa-east-1.pooler.supabase.com}; mais=${6:-}
  dir=/backups/$nome; mkdir -p "$dir/banco" "$dir/arquivos"
  CON="host=$pooler port=5432 dbname=postgres user=backup_leitura.$ref sslmode=require"
  export PGPASSWORD="$senha"
  if pg_dump "$CON" -Fc -n public -n auth -n storage -n cron -n central -n etiquetas $mais --no-owner --no-privileges -f "$dir/banco/$D.dump.tmp" 2>>"$LOG"; then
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

# Sobe um Postgres temporário, só para os testes de restauração.
abrir_teste() {
  T=/tmp/pgteste; rm -rf "$T"; mkdir -p "$T"; chown postgres:postgres "$T"
  INITDB=$(command -v initdb); PGCTL=$(command -v pg_ctl)
  if ! su postgres -c "$INITDB -D $T/dados -U postgres --auth=trust -E UTF8" > "$T/initdb.log" 2>&1; then
    log "restauração: ERRO no initdb"; rm -rf "$T"; return 1
  fi
  if ! su postgres -c "$PGCTL -D $T/dados -l $T/pg.log -w -o '-p 55432 -k $T -c listen_addresses= -c shared_buffers=32MB -c fsync=off -c max_wal_size=256MB' start" > /dev/null 2>&1; then
    log "restauração: ERRO ao subir o Postgres temporário"; rm -rf "$T"; return 1
  fi
  P="psql -h $T -p 55432 -U postgres -q -At"
  for r in anon authenticated service_role authenticator supabase_admin supabase_auth_admin supabase_storage_admin dashboard_user; do
    $P -d postgres -c "create role $r nologin" > /dev/null 2>&1
  done
}
fechar_teste() { su postgres -c "$PGCTL -D $T/dados -m fast -w stop" > /dev/null 2>&1; rm -rf "$T"; }

# restaurar <arquivo> [opções do pg_restore]: monta um banco vazio "teste" e devolve quantos avisos deu
restaurar() {
  arq=$1; shift
  $P -d postgres -c "drop database if exists teste" > /dev/null 2>&1
  $P -d postgres -c "create database teste" > /dev/null 2>&1
  $P -d teste -c "create schema if not exists extensions; create extension if not exists pgcrypto schema extensions; create extension if not exists \"uuid-ossp\" schema extensions; create extension if not exists pg_trgm schema extensions" > /dev/null 2>&1
  pg_restore -h "$T" -p 55432 -U postgres -d teste "$@" --no-owner --no-privileges "$arq" 2> "$T/restore.err"
  avisos=$(grep -c "error" "$T/restore.err")
}
contar() { $P -d teste -c "$1" 2>/dev/null; }

# Restaura as cópias mais recentes num Postgres temporário e confere se as tabelas principais têm dados.
testar_restauracao() {
  if ! abrir_teste; then res "restauracao erro postgres-temporario"; res "restauracao2 erro postgres-temporario"; return; fi
  arq=$(ls -1t /backups/people/banco/*.dump 2>/dev/null | head -1)
  if [ -z "$arq" ]; then res "restauracao erro sem-arquivo"; else
    restaurar "$arq" -n public
    cont=$(contar "select (select count(*) from public.profiles)||' '||(select count(*) from public.vinculos)||' '||(select count(*) from public.ocorrencias)||' '||(select count(*) from pg_tables where schemaname='public')")
    set -- $cont
    if [ "${1:-0}" -gt 0 ] 2>/dev/null && [ "${2:-0}" -gt 0 ] && [ "${3:-0}" -gt 0 ]; then
      res "restauracao ok $(basename "$arq") ${1} ${2} ${3} ${4:-0} ${avisos}"
      log "restauração People OK: $(basename "$arq") · pessoas ${1} · vínculos ${2} · ocorrências ${3} · tabelas ${4:-0} · avisos ${avisos}"
    else
      res "restauracao erro dados $(basename "$arq")"; log "restauração People: ERRO, tabelas vazias ou ausentes ($cont)"
    fi
  fi
  # CRM: conversas, mensagens e negócios
  arq=$(ls -1t /backups/crm/banco/*.dump 2>/dev/null | head -1)
  if [ -z "$arq" ]; then res "restauracao2 erro crm sem-arquivo"; else
    restaurar "$arq" -n public
    cont=$(contar "select (select count(*) from public.atd_conversas)||' '||(select count(*) from public.atd_mensagens)||' '||(select count(*) from public.clientes)")
    set -- $cont
    if [ "${1:-0}" -gt 0 ] 2>/dev/null && [ "${2:-0}" -gt 0 ] && [ "${3:-0}" -gt 0 ]; then
      res "restauracao2 ok crm conversas=$1 mensagens=$2 clientes=$3 avisos=$avisos"; log "restauração CRM OK: conversas $1 · mensagens $2 · clientes $3"
    else res "restauracao2 erro crm tabelas-vazias"; log "restauração CRM: ERRO ($cont)"; fi
  fi
  # servidor: n8n e Evolution
  S=$(ls -1d /backups/servidor/20??-??-?? 2>/dev/null | tail -1)
  achou_n8n=0; achou_evo=0
  for arq in "$S"/*.dump; do
    [ -f "$arq" ] || continue
    restaurar "$arq"
    n=$(contar 'select count(*) from workflow_entity'); [ "${n:-0}" -gt 0 ] 2>/dev/null && { achou_n8n=1; res "restauracao2 ok n8n fluxos=$n avisos=$avisos"; log "restauração n8n OK: $n fluxos"; }
    for e in $(contar "select quote_ident(schemaname) from pg_tables where tablename='Instance'"); do
      n=$(contar "select count(*) from $e.\"Instance\""); c=$(contar "select count(*) from $e.\"Session\"")
      [ "${n:-0}" -gt 0 ] 2>/dev/null && { achou_evo=1; res "restauracao2 ok evolution numeros=$n sessoes=${c:-0} avisos=$avisos"; log "restauração Evolution OK: $n números, ${c:-0} sessões"; }
    done
  done
  for arq in "$S"/n8n--*.sqlite.gz; do
    [ -f "$arq" ] || continue
    gunzip -c "$arq" > "$T/n8n.sqlite"
    n=$(python3 -c 'import sqlite3,sys; print(sqlite3.connect(sys.argv[1]).execute("select count(*) from workflow_entity").fetchone()[0])' "$T/n8n.sqlite" 2>>"$LOG"); rm -f "$T/n8n.sqlite"
    [ "${n:-0}" -gt 0 ] 2>/dev/null && { achou_n8n=1; res "restauracao2 ok n8n fluxos=$n"; log "restauração n8n OK: $n fluxos"; }
  done
  [ "$achou_n8n" = 1 ] || { res "restauracao2 erro n8n nada-restaurado"; log "restauração n8n: ERRO"; }
  [ "$achou_evo" = 1 ] || { res "restauracao2 erro evolution nada-restaurado"; log "restauração Evolution: ERRO"; }
  fechar_teste
}

# Cópia externa: últimos bancos dos 3 projetos + n8n e Evolution + anexos do People, criptografados com a chave do Mario, no Storage do Hub.
copia_externa() {
  dia=$(date +%Y-%m-%d)
  W=/backups/externo-tmp; rm -rf "$W"; mkdir -p "$W/pacote"
  for p in hub crm people; do
    ult=$(ls -1t /backups/$p/banco/*.dump 2>/dev/null | head -1)
    [ -n "$ult" ] && cp "$ult" "$W/pacote/$p-$(basename "$ult")"
  done
  ult=$(ls -1d /backups/servidor/20??-??-?? 2>/dev/null | tail -1)
  [ -n "$ult" ] && tar -C /backups/servidor -cf "$W/pacote/servidor-n8n-evolution.tar" "$(basename "$ult")"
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
copiar crm "$CRM_REF" "$CRM_DB_SENHA" "$CRM_SERVICE_KEY" aws-0-sa-east-1.pooler.supabase.com "-n private -n ig_consultoria -n supabase_migrations"
# o People foi criado depois e ficou no servidor aws-1 do Supabase (Hub e CRM estão no aws-0)
copiar people "$PEOPLE_REF" "$PEOPLE_DB_SENHA" "$PEOPLE_SERVICE_KEY" aws-1-sa-east-1.pooler.supabase.com
# semanal: domingo, ou se ainda não existe teste/cópia externa registrados
if [ "$(date +%u)" = "7" ] || [ ! -f "$ST/restauracao.json" ] || [ ! -f "$ST/externo.json" ] || [ ! -f "$ST/restauracao2.json" ]; then
  testar_restauracao
  copia_externa
fi
res "disco $(df -k /backups | tail -1 | awk '{print $4" "$2}')"
python3 /scripts/status.py "$RES" "$ST" >> "$LOG" 2>&1
log "fim · espaço em disco: $(df -h /backups | tail -1 | awk '{print $4" livres de "$2}')"
# o painel (CRM) mostra e confere a última cópia: só datas, tamanhos e contagens, nada de cliente
python3 /scripts/avisar_painel.py "$ST/ultimo.json" >> "$LOG" 2>&1
