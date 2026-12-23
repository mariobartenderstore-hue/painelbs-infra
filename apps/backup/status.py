# Junta o resultado da cópia (linhas de /tmp/resultado.txt) em /backups/status/*.json — sem dados pessoais.
import json, os, sys, datetime

res, pasta = sys.argv[1], sys.argv[2]
agora = datetime.datetime.now().astimezone().isoformat(timespec="seconds")
projetos, problemas, extra, testes = {}, [], {}, []


def gravar(nome, dados):
    tmp = os.path.join(pasta, nome + ".tmp")
    with open(tmp, "w") as f:
        json.dump(dados, f, ensure_ascii=False, indent=1)
    os.replace(tmp, os.path.join(pasta, nome))


def ler(nome):
    try:
        with open(os.path.join(pasta, nome)) as f:
            return json.load(f)
    except Exception:
        return None


for linha in open(res, encoding="utf-8"):
    p = linha.split()
    if not p:
        continue
    if p[0] == "banco":
        projetos.setdefault(p[1], {})["banco"] = p[2]
        projetos[p[1]]["banco_kb"] = int(p[3]) if len(p) > 3 and p[3].isdigit() else 0
        if p[2] != "ok":
            problemas.append(f"cópia do banco {p[1]} falhou")
    elif p[0] == "anexos":
        d = projetos.setdefault(p[1], {})
        d["anexos"] = p[2]
        d["anexos_novos"] = int(p[3]) if len(p) > 3 and p[3].isdigit() else 0
        d["anexos_erros"] = int(p[4]) if len(p) > 4 and p[4].isdigit() else 0
        if p[2] != "ok":
            problemas.append(f"lista de anexos do {p[1]} falhou")
        elif d["anexos_erros"]:
            problemas.append(f"{d['anexos_erros']} anexo(s) do {p[1]} não baixaram")
    elif p[0] == "restauracao":
        r = {"quando": agora, "ok": p[1] == "ok"}
        if r["ok"] and len(p) >= 8:
            r.update(arquivo=p[2], pessoas=int(p[3]), vinculos=int(p[4]), ocorrencias=int(p[5]), tabelas=int(p[6]), avisos=int(p[7]))
        else:
            r["motivo"] = " ".join(p[2:])
        gravar("restauracao.json", r)
    elif p[0] == "restauracao2" and len(p) >= 3:
        testes.append({"o_que": p[2], "ok": p[1] == "ok", "detalhe": " ".join(p[3:])})
    elif p[0] == "externo":
        e = {"quando": agora, "ok": p[1] == "ok"}
        if e["ok"] and len(p) >= 5:
            e.update(pasta=p[2], partes=int(p[3]), mb=round(int(p[4]) / 1024, 1))
        else:
            e["motivo"] = " ".join(p[2:])
        gravar("externo.json", e)
    elif p[0] == "disco" and len(p) >= 3:
        extra["disco_livre_gb"] = round(int(p[1]) / 1048576, 1)
        extra["disco_total_gb"] = round(int(p[2]) / 1048576, 1)

for nome in ("hub", "crm", "people"):
    if nome not in projetos:
        problemas.append(f"projeto {nome} não rodou")

if testes:
    gravar("restauracao2.json", {"quando": agora, "ok": all(t["ok"] for t in testes), "testes": testes})
for t in (ler("restauracao2.json") or {}).get("testes", []):
    if not t["ok"]:
        problemas.append(f"teste de restauração do {t['o_que']} falhou")

# cópia do n8n e da Evolution, feita antes pelo servidor.sh
serv = ler("servidor.json")
if not serv:
    problemas.append("cópia do n8n e da Evolution nunca rodou")
else:
    problemas += serv.get("problemas") or []
    idade = datetime.datetime.now().astimezone() - datetime.datetime.fromisoformat(serv["fim"])
    if idade > datetime.timedelta(hours=27):
        problemas.append("cópia do n8n e da Evolution está atrasada")

rest, ext = ler("restauracao.json"), ler("externo.json")
if rest and not rest.get("ok"):
    problemas.append("teste de restauração do People falhou")
if ext and not ext.get("ok"):
    problemas.append("cópia externa falhou")
if extra.get("disco_livre_gb") is not None and extra["disco_livre_gb"] < 5:
    problemas.append(f"disco da VPS com {extra['disco_livre_gb']} GB livres")

status = {"fim": agora, "ok": not problemas, "problemas": problemas, "projetos": projetos, **extra,
          "restauracao": rest, "restauracao2": ler("restauracao2.json"), "servidor": serv, "externo": ext}
gravar("ultimo.json", status)
print(f"[{agora}] status: {'OK' if not problemas else 'PROBLEMAS: ' + '; '.join(problemas)}")
