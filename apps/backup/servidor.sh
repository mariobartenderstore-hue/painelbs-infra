#!/bin/bash
# Cópia diária do que mora no próprio servidor e não está no Supabase: n8n (fluxos e credenciais) e Evolution (conexões do WhatsApp).
# Roda no servidor (não em container), chamado pelo atualizar.sh a cada 2 min: só trabalha uma vez por dia, a partir das 02h20,
# antes do backup das 03h, que confere o resultado, testa a restauração e leva a cópia criptografada para fora.
# Só lê: não reinicia nem altera nenhum serviço. Guarda 7 dias. Para rodar de novo na hora, suba VERSAO.
set -uo pipefail
VERSAO=1
B=${PAINELBS_BACKUPS:-/opt/painelbs-backups}; ST=$B/status; DEST=$B/servidor; LOG=$B/backup.log
hoje=$(TZ=America/Sao_Paulo date +%F); hora=$(TZ=America/Sao_Paulo date +%H%M)
marca="$hoje v$VERSAO"
mkdir -p "$ST" "$DEST"; chmod 700 "$DEST"
exec 9>"$ST/.servidor.lock"; flock -n 9 || exit 0
feito=$(cat "$ST/.servidor.feito" 2>/dev/null || true)
[ "$feito" = "$marca" ] && exit 0
# mesma versão e ainda não deu a hora: espera
if [ "${feito##* }" = "v$VERSAO" ] && [ "$hora" -lt 0220 ]; then exit 0; fi
echo "$marca" > "$ST/.servidor.feito"
umask 077
log() { echo "[$(TZ=America/Sao_Paulo date '+%F %T')] servidor: $*" >> "$LOG"; }
R=$(mktemp); problema() { echo "problema|$*" >> "$R"; log "ERRO: $*"; }
P="$DEST/$hoje"; T="$DEST/.$hoje.tmp"; rm -rf "$T"; mkdir -p "$T"

livre=$(df -k "$B" | tail -1 | awk '{print $4}')
if [ "$livre" -lt 5242880 ]; then
  problema "menos de 5 GB livres, cópia do n8n e da Evolution não foi feita"
else
  for nome in $(docker ps --format '{{.Names}}'); do
    img=$(docker inspect -f '{{.Config.Image}}' "$nome" 2>/dev/null)
    proj=$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project"}}' "$nome" 2>/dev/null)
    papel=""
    case "$img" in
      *n8nio/n8n*|*n8n-io/n8n*) papel=n8n ;;
      *evolution-api*|*evolution_api*) papel=evolution ;;
      *postgres*|*pgvector*|*postgis*) [ "$proj" = backup ] || papel=postgres ;;
    esac
    [ -n "$papel" ] || continue
    if [ "$papel" = postgres ]; then
      # um arquivo por banco (n8n, Evolution, Listmonk): o próprio container conhece usuário e senha
      bancos=$(timeout 60 docker exec "$nome" sh -c 'PGPASSWORD="${POSTGRES_PASSWORD:-}" psql -U "${POSTGRES_USER:-postgres}" -d "${POSTGRES_DB:-${POSTGRES_USER:-postgres}}" -At -c "select datname from pg_database where not datistemplate and datname <> '"'postgres'"' or datname = current_database()"' 2>>"$LOG")
      [ -n "$bancos" ] || problema "não consegui listar os bancos de $nome"
      for b in $bancos; do
        arq="$T/banco--$nome--$b.dump"
        if timeout 1500 nice -n 15 docker exec "$nome" sh -c 'PGPASSWORD="${POSTGRES_PASSWORD:-}" pg_dump -U "${POSTGRES_USER:-postgres}" -Fc "$1"' _ "$b" > "$arq" 2>>"$LOG" && [ -s "$arq" ]; then
          echo "arquivo|banco $nome/$b|$(du -k "$arq" | cut -f1)" >> "$R"
        else rm -f "$arq"; problema "cópia do banco $b ($nome) falhou"; fi
      done
      continue
    fi
    # pasta de dados do programa: volumes montados (chave de criptografia do n8n, sessões, arquivos)
    docker inspect -f '{{range .Mounts}}{{.Source}}|{{.Destination}}{{println}}{{end}}' "$nome" | while IFS='|' read -r origem destino; do
      case "$destino" in
        /home/node/.n8n|/evolution/*|/home/node/.n8n/*|/files) ;;
        *) continue ;;
      esac
      [ -e "$origem" ] || continue
      rot=$(echo "$destino" | tr '/' '_')
      if [ -f "$origem/database.sqlite" ]; then
        # banco em arquivo único: cópia consistente com o programa ligado
        if python3 -c 'import sqlite3,sys; a=sqlite3.connect("file:%s?mode=ro"%sys.argv[1],uri=True); b=sqlite3.connect(sys.argv[2]); a.backup(b,pages=2000); b.close()' "$origem/database.sqlite" "$T/$papel--$nome.sqlite" 2>>"$LOG"; then
          gzip -f "$T/$papel--$nome.sqlite"; echo "arquivo|sqlite $nome|$(du -k "$T/$papel--$nome.sqlite.gz" | cut -f1)" >> "$R"
        else rm -f "$T/$papel--$nome.sqlite"; echo "problema|cópia do banco do $papel falhou" >> "$R"; fi
      fi
      arq="$T/$papel--$nome--dados$rot.tar.gz"
      if [ -d "$origem" ]; then
        timeout 900 nice -n 15 tar -C "$origem" --exclude='database.sqlite*' --exclude='./.cache' --exclude='*.log' --warning=no-file-changed -czf "$arq" . 2>>"$LOG"; c=$?
        # 1 = algum arquivo mudou enquanto era lido (normal com o programa ligado)
        if [ "$c" -le 1 ]; then echo "arquivo|dados $nome $destino|$(du -k "$arq" | cut -f1)" >> "$R"
        else rm -f "$arq"; echo "problema|cópia dos dados do $papel falhou" >> "$R"; fi
      fi
    done
    # receita para subir de novo: compose e .env do projeto, e as variáveis do container (arquivos só do root)
    dir=$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project.working_dir"}}' "$nome" 2>/dev/null)
    mkdir -p "$T/receitas/$nome"
    if [ -n "$dir" ] && [ -d "$dir" ]; then
      find "$dir" -maxdepth 1 -type f \( -name '*.yml' -o -name '*.yaml' -o -name '.env*' -o -name '*.env' \) -size -512k -exec cp -p {} "$T/receitas/$nome/" \;
    fi
    docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$nome" > "$T/receitas/$nome/variaveis-do-container.txt"
    docker inspect -f '{{.Config.Image}} {{.Image}}' "$nome" > "$T/receitas/$nome/imagem.txt"
    echo "papel|$papel" >> "$R"
  done
  grep -q '^papel|n8n' "$R" || problema "n8n não encontrado no servidor"
  grep -q '^papel|evolution' "$R" || problema "Evolution não encontrada no servidor"
  rm -rf "$P"; mv "$T" "$P"
  ls -1d "$DEST"/20??-??-?? 2>/dev/null | sort | head -n -7 | xargs -r rm -rf
fi
rm -rf "$T"
# resumo sem segredos: só nomes de banco/pasta e tamanhos
python3 - "$R" "$ST/servidor.json" <<'PY'
import json, os, sys, datetime
arqs, probs = [], []
for l in open(sys.argv[1], encoding="utf-8"):
    p = l.rstrip("\n").split("|")
    if p[0] == "arquivo": arqs.append({"nome": p[1], "kb": int(p[2])})
    elif p[0] == "problema": probs.append(p[1])
d = {"fim": datetime.datetime.now().astimezone().isoformat(timespec="seconds"), "ok": not probs, "problemas": probs, "arquivos": arqs}
tmp = sys.argv[2] + ".tmp"
with open(tmp, "w") as f: json.dump(d, f, ensure_ascii=False, indent=1)
os.chmod(tmp, 0o644); os.replace(tmp, sys.argv[2])
PY
rm -f "$R"
log "cópia do n8n e da Evolution terminada: $(du -sh "$P" 2>/dev/null | cut -f1)"
