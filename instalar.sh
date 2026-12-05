#!/bin/bash
# Instalação única da publicação automática na VPS (painelbs).
# Rode como root:  bash instalar.sh
# Não mexe em n8n, Evolution, Listmonk nem no Traefik: só adiciona /opt/painelbs e uma tarefa no cron.
set -euo pipefail
echo "== 1/5 Login no GitHub Container Registry (token read:packages)"
if ! grep -q ghcr.io /root/.docker/config.json 2>/dev/null; then
  read -rsp "Cole o token do GitHub (não aparece na tela) e aperte Enter: " GHTOKEN; echo
  echo "$GHTOKEN" | docker login ghcr.io -u mariobartenderstore-hue --password-stdin
  unset GHTOKEN
else
  echo "   já logado"
fi
echo "== 2/5 Ferramenta de criptografia (age)"
if ! command -v age >/dev/null; then
  curl -fsSL -o /tmp/age.tgz https://github.com/FiloSottile/age/releases/download/v1.2.1/age-v1.2.1-linux-amd64.tar.gz
  tar -xzf /tmp/age.tgz -C /tmp && install -m 755 /tmp/age/age /tmp/age/age-keygen /usr/local/bin/ && rm -rf /tmp/age /tmp/age.tgz
fi
echo "== 3/5 Chave da VPS para abrir os segredos"
install -d -m 700 /root/.painelbs /opt/painelbs-segredos
[ -f /root/.painelbs/age.key ] || age-keygen -o /root/.painelbs/age.key 2>/dev/null
chmod 600 /root/.painelbs/age.key
echo "== 4/5 Repositório de configuração"
if [ -d /opt/painelbs/.git ]; then git -C /opt/painelbs pull -q; else git clone -q https://github.com/mariobartenderstore-hue/painelbs-infra.git /opt/painelbs; fi
echo "== 5/5 Atualização automática a cada 2 minutos"
cat > /etc/cron.d/painelbs <<'CRON'
*/2 * * * * root cd /opt/painelbs && git pull -q && bash atualizar.sh >> /var/log/painelbs.log 2>&1
CRON
chmod 644 /etc/cron.d/painelbs
echo
echo "================ COPIE TUDO ABAIXO E MANDE PRO CLAUDE ================"
echo "CHAVE_PUBLICA: $(age-keygen -y /root/.painelbs/age.key)"
T=$(docker ps --format '{{.Names}}' | grep -i traefik | head -1)
echo "TRAEFIK_CONTAINER: $T"
echo "TRAEFIK_REDES: $(docker inspect -f '{{range $k,$v := .NetworkSettings.Networks}}{{$k}} {{end}}' "$T")"
echo "TRAEFIK_ARGS:"; docker inspect -f '{{range .Args}}{{println .}}{{end}}' "$T" | grep -iE 'entrypoint|certresolver|acme|provider|exposedbydefault|network' | grep -viE 'email|password|token' || true
N=$(docker ps --format '{{.Names}}' | grep -i n8n | grep -vi traefik | head -1)
echo "N8N_LABELS:"; docker inspect -f '{{range $k,$v := .Config.Labels}}{{println $k "=" $v}}{{end}}' "$N" | grep -i '^traefik' | grep -viE 'basicauth|users' || true
echo "======================================================================"
