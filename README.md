# painelbs-infra

Configuração dos sistemas internos da Bartender Store que rodam na VPS (painelbs.com.br).

- `apps/<nome>/compose.yml`: como cada sistema roda (imagem do GHCR + endereço no Traefik).
- `apps/<nome>/env.age`: segredos **criptografados** — só a VPS abre. **Nunca coloque senha em texto aqui.**
- `atualizar.sh`: roda na VPS a cada 2 minutos (cron) e aplica o que estiver neste repositório.
- `instalar.sh`: instalação única na VPS.
