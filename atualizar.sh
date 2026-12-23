#!/bin/bash
# Roda a cada 2 min pelo cron: para cada app em apps/, abre os segredos e sobe a versão mais nova da imagem.
set -uo pipefail
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
cd /opt/painelbs
for d in apps/*/; do
  app=$(basename "$d")
  [ -f "$d/compose.yml" ] || continue
  if [ -f "$d/env.age" ]; then
    age -d -i /root/.painelbs/age.key -o "/opt/painelbs-segredos/$app.env.tmp" "$d/env.age" || echo "[$(date +%F' '%T)] $app: ERRO ao abrir env.age"
    [ -s "/opt/painelbs-segredos/$app.env.tmp" ] && mv "/opt/painelbs-segredos/$app.env.tmp" "/opt/painelbs-segredos/$app.env" && chmod 600 "/opt/painelbs-segredos/$app.env"
  fi
  touch "/opt/painelbs-segredos/$app.env"
  # segredos extras (opcional): env.extra.age -> $app.extra.env, somado ao env principal pelo compose
  if [ -f "$d/env.extra.age" ]; then
    age -d -i /root/.painelbs/age.key -o "/opt/painelbs-segredos/$app.extra.env.tmp" "$d/env.extra.age" || echo "[$(date +%F' '%T)] $app: ERRO ao abrir env.extra.age"
    [ -s "/opt/painelbs-segredos/$app.extra.env.tmp" ] && mv "/opt/painelbs-segredos/$app.extra.env.tmp" "/opt/painelbs-segredos/$app.extra.env" && chmod 600 "/opt/painelbs-segredos/$app.extra.env"
  fi
  touch "/opt/painelbs-segredos/$app.extra.env"
  # outros segredos (opcional): env.<nome>.age -> $app.<nome>.env (ex.: central/env.listmonk.age -> central.listmonk.env)
  for f in "$d"env.*.age; do
    [ -f "$f" ] || continue
    nome=$(basename "$f" .age); nome=${nome#env.}
    [ "$nome" = "extra" ] && continue
    age -d -i /root/.painelbs/age.key -o "/opt/painelbs-segredos/$app.$nome.env.tmp" "$f" || echo "[$(date +%F' '%T)] $app: ERRO ao abrir env.$nome.age"
    [ -s "/opt/painelbs-segredos/$app.$nome.env.tmp" ] && mv "/opt/painelbs-segredos/$app.$nome.env.tmp" "/opt/painelbs-segredos/$app.$nome.env" && chmod 600 "/opt/painelbs-segredos/$app.$nome.env"
    touch "/opt/painelbs-segredos/$app.$nome.env"
  done
  docker compose -p "$app" -f "$d/compose.yml" pull -q 2>&1 | grep -v "^$" || true
  docker compose -p "$app" -f "$d/compose.yml" up -d --remove-orphans 2>&1 | grep -vE "Running|Up-to-date|^$" | sed "s/^/[$(date +%F' '%T)] $app: /" || true
done
# cópia diária do n8n e da Evolution (só trabalha uma vez por dia; roda em segundo plano para não atrasar as publicações)
setsid nohup bash apps/backup/servidor.sh >> /var/log/painelbs.log 2>&1 < /dev/null &
# limpa imagens antigas uma vez por dia (madrugada)
[ "$(date +%H%M)" = "0400" ] && docker image prune -af --filter "until=72h" >/dev/null 2>&1
exit 0
