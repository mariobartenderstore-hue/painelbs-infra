"""Leads da newsletter -> Listmonk.

A cada INTERVALO_SEG lê (sem marcar como lido) a caixa IMAP, procura avisos com assunto
"Newsletter" (popup da loja: corpo "email: fulano@...") e inscreve cada e-mail na lista
LEADS_LISTA do Listmonk (cria a lista se não existir). Quem já está na base só entra na lista;
quem está bloqueado continua bloqueado. Guarda o último UID lido em /dados/estado.json e um
resumo em /dados/status.json. Só biblioteca padrão.
"""
import email, imaplib, json, os, re, ssl, sys, time, urllib.error, urllib.parse, urllib.request
from email.header import decode_header

E = os.environ.get
IMAP_HOST = E("IMAP_HOST", "mail.bartenderstore.com.br")
IMAP_PORT = int(E("IMAP_PORT", "993"))
IMAP_USER = E("IMAP_USER", "newsletter@bartenderstore.com.br")
IMAP_PASS = E("IMAP_PASS", "")
PASTA = E("IMAP_PASTA", "INBOX")
ASSUNTO = E("LEADS_ASSUNTO", "Newsletter")
LISTA = E("LEADS_LISTA", "Newsletter site")
LM_URL = (E("LISTMONK_URL") or "https://listmonk.bartenderstore.com.br").rstrip("/")
LM_AUTH = "token %s:%s" % (E("LISTMONK_API_USER") or "claude", E("LISTMONK_TOKEN", ""))
INTERVALO = int(E("INTERVALO_SEG", "300"))
DADOS = "/dados"
IGNORAR = ("@bartenderstore.com.br",)
RE_LEAD = re.compile(r"e-?mail\s*:\s*([^\s<>\"',;]+@[^\s<>\"',;]+\.[a-z]{2,})", re.I)


def log(*a):
    print(time.strftime("[%F %T]"), *a, flush=True)


def ler_json(nome, padrao):
    try:
        with open(os.path.join(DADOS, nome)) as f:
            return json.load(f)
    except Exception:
        return padrao


def gravar_json(nome, dados):
    os.makedirs(DADOS, exist_ok=True)
    tmp = os.path.join(DADOS, nome + ".tmp")
    with open(tmp, "w") as f:
        json.dump(dados, f, ensure_ascii=False, indent=1)
    os.replace(tmp, os.path.join(DADOS, nome))


def lm(metodo, caminho, corpo=None):
    req = urllib.request.Request(
        LM_URL + caminho,
        method=metodo,
        data=None if corpo is None else json.dumps(corpo).encode(),
        headers={"Authorization": LM_AUTH, "Content-Type": "application/json"},
    )
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            txt = r.read().decode()
            return r.status, (json.loads(txt).get("data") if txt else None)
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode()[:300]


def id_da_lista():
    st, d = lm("GET", "/api/lists?per_page=all&minimal=true")
    if st != 200:
        raise RuntimeError("Listmonk listas %s: %s" % (st, d))
    itens = d if isinstance(d, list) else (d or {}).get("results", [])
    for l in itens:
        if l.get("name", "").strip().lower() == LISTA.strip().lower():
            return l["id"]
    st, d = lm("POST", "/api/lists", {"name": LISTA, "type": "private", "optin": "single", "tags": ["leads", "site"]})
    if st != 200:
        raise RuntimeError("Listmonk criar lista %s: %s" % (st, d))
    log("lista criada no Listmonk:", LISTA, d["id"])
    return d["id"]


def inscrever(addr, lista):
    """Retorna 'novo', 'na_lista' ou 'bloqueado'."""
    st, d = lm("POST", "/api/subscribers", {
        "email": addr, "name": addr.split("@")[0], "status": "enabled",
        "lists": [lista], "preconfirm_subscriptions": True, "attribs": {"origem": "popup newsletter loja"},
    })
    if st == 200:
        return "novo"
    if st != 409:
        raise RuntimeError("Listmonk inscrever %s: %s" % (st, d))
    q = urllib.parse.quote("subscribers.email = '%s'" % addr.replace("'", "''"))
    st, d = lm("GET", "/api/subscribers?per_page=1&query=" + q)
    sub = ((d or {}).get("results") or [None])[0] if st == 200 else None
    if not sub:
        raise RuntimeError("Listmonk buscar %s: %s" % (st, d))
    if sub.get("status") == "blocklisted":
        return "bloqueado"
    st, d = lm("PUT", "/api/subscribers/lists", {"ids": [sub["id"]], "action": "add", "target_list_ids": [lista], "status": "confirmed"})
    if st != 200:
        raise RuntimeError("Listmonk adicionar à lista %s: %s" % (st, d))
    return "na_lista"


def texto_da_mensagem(msg):
    partes = []
    for p in msg.walk():
        if p.get_content_maintype() != "text":
            continue
        try:
            t = p.get_payload(decode=True).decode(p.get_content_charset() or "utf-8", "replace")
        except Exception:
            continue
        if p.get_content_subtype() == "html":
            t = re.sub(r"<[^>]+>", " ", t).replace("&nbsp;", " ")
        partes.append(t)
    return "\n".join(partes)


def assunto(msg):
    out = ""
    for t, cs in decode_header(msg.get("Subject", "")):
        out += t.decode(cs or "utf-8", "replace") if isinstance(t, bytes) else t
    return out


def rodada():
    estado = ler_json("estado.json", {"uidvalidity": None, "ultimo_uid": 0, "total": {}})
    lista = id_da_lista()
    im = imaplib.IMAP4_SSL(IMAP_HOST, IMAP_PORT, ssl_context=ssl.create_default_context(), timeout=60)
    try:
        im.login(IMAP_USER, IMAP_PASS)
        typ, _ = im.select(PASTA, readonly=True)
        if typ != "OK":
            raise RuntimeError("não abriu a pasta " + PASTA)
        uv = im.response("UIDVALIDITY")[1][0]
        uv = uv.decode() if isinstance(uv, bytes) else str(uv)
        if estado["uidvalidity"] != uv:
            estado.update(uidvalidity=uv, ultimo_uid=0)
        desde = int(estado["ultimo_uid"]) + 1
        typ, d = im.uid("SEARCH", None, "UID %d:*" % desde, "SUBJECT", '"%s"' % ASSUNTO)
        uids = sorted(int(x) for x in (d[0] or b"").split() if int(x) >= desde)
        cont = {"novo": 0, "na_lista": 0, "bloqueado": 0, "sem_email": 0}
        for uid in uids:
            typ, d = im.uid("FETCH", str(uid), "(BODY.PEEK[])")
            bruto = next((x[1] for x in d if isinstance(x, tuple)), None)
            if bruto:
                msg = email.message_from_bytes(bruto)
                achados = {m.lower() for m in RE_LEAD.findall(texto_da_mensagem(msg))} if ASSUNTO.lower() in assunto(msg).lower() else set()
                achados = {a for a in achados if not a.endswith(IGNORAR)}
                if not achados:
                    cont["sem_email"] += 1
                for a in achados:
                    r = inscrever(a, lista)
                    cont[r] += 1
                    log(r, a)
            estado["ultimo_uid"] = uid
            gravar_json("estado.json", estado)
        for k, v in cont.items():
            estado["total"][k] = estado["total"].get(k, 0) + v
        gravar_json("estado.json", estado)
        return len(uids), cont
    finally:
        try:
            im.logout()
        except Exception:
            pass


def main():
    if not IMAP_PASS or "LISTMONK_TOKEN" not in os.environ:
        log("faltam segredos (IMAP_PASS / LISTMONK_TOKEN); aguardando")
    while True:
        st = {"em": time.strftime("%F %T"), "ok": False}
        try:
            if not IMAP_PASS:
                raise RuntimeError("IMAP_PASS vazio")
            n, cont = rodada()
            st.update(ok=True, avisos_lidos=n, **cont)
            if n:
                log("rodada:", n, "avisos", cont)
        except Exception as e:
            st["erro"] = str(e)[:300]
            log("ERRO:", st["erro"])
        gravar_json("status.json", st)
        time.sleep(INTERVALO)


if __name__ == "__main__":
    main()
