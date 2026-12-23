"""Ponto (Sólides/Tangerino) -> alertas no WhatsApp do RH.

Lê as batidas na Sólides só nas janelas de mais movimento (8h-10h, 11h30-16h, 18h-19h, a cada 30 min)
e uma leitura completa às 23h. Às 9h30 e às 18h45 (seg-sáb, fora feriado) manda um resumo pelo
número do RH (Evolution, instância "rh"):
  9h30  - sem entrada até agora, entrada com atraso acima da tolerância (CLT: 10 min no dia);
  18h45 - sem batida de saída, saiu e não voltou, almoço menor que 1h, sem batida de almoço, sem nenhuma batida.
O horário de cada pessoa vem do Hub People (função ponto_pessoas, com chave própria). Ausências lançadas
na Sólides (folga, férias, atestado...) tiram a pessoa da lista; o motivo nunca vai na mensagem.
Não usa IA. Só biblioteca padrão. Dados em /dados (SQLite). Status (sem nomes) no Hub People (ponto_status).
"""
import json, os, re, sqlite3, sys, time, unicodedata, urllib.error, urllib.parse, urllib.request
from datetime import date, datetime, timedelta, timezone

VERSAO = "1.3"
BRT = timezone(timedelta(hours=-3))  # Brasil sem horário de verão desde 2019
E = os.environ.get
TG_AUTH = E("TANGERINO_AUTH", "")
TG_EMPLOYER = "https://employer.tangerino.com.br"
TG_PUNCH = "https://apis.tangerino.com.br/punch/"
PEOPLE_URL = (E("PEOPLE_URL") or "https://dffysvjdsqppkpiavdry.supabase.co").rstrip("/")
PEOPLE_KEY = E("PEOPLE_KEY", "")
CHAVE = E("PONTO_CHAVE", "")
EVO_URL = (E("EVOLUTION_URL") or "http://127.0.0.1:8080").rstrip("/")
EVO_INST = E("EVOLUTION_INSTANCIA", "rh")
EVO_TOKEN = E("EVOLUTION_TOKEN", "")
DESTINOS = [re.sub(r"\D", "", n) for n in (E("DESTINOS") or "").split(",") if re.sub(r"\D", "", n)]
ERROS_PARA = re.sub(r"\D", "", E("ALERTA_ERROS") or (DESTINOS[0] if DESTINOS else ""))
TOLERANCIA = int(E("ATRASO_MIN", "10"))
TESTE = E("PONTO_TESTE", "")  # "AAAA-MM-DDTHH:MM": manda uma vez um resumo de teste a partir desse horário
DRY = E("DRY_RUN", "") == "1"
# folgas da empresa que não estão no calendário de feriados da Sólides (AAAA-MM-DD, separadas por vírgula)
FOLGAS = {d.strip() for d in (E("FOLGAS_EMPRESA") or "").split(",") if d.strip()}
AGORA_FIXO = E("PONTO_AGORA", "")  # só para testes locais
DADOS = E("PONTO_DADOS", "/dados")
BACKUP_STATUS = E("BACKUP_STATUS", "/backup-status/ultimo.json")  # gravado pelo app de backup (sem dados pessoais)

LEITURAS = ["08:00", "08:30", "09:00", "09:30", "10:00", "11:30", "12:00", "12:30", "13:00", "13:30", "14:00",
            "14:30", "15:00", "15:30", "16:00", "18:00", "18:30", "18:45", "19:00"]
ALERTAS = {"09:30": "manha", "18:45": "tarde"}
COMPLETA = "23:00"
JANELA_ATRASO = 15  # minutos de folga para rodar um horário que passou (ex.: reinício do container)
DIAS = ["segunda", "terça", "quarta", "quinta", "sexta", "sábado", "domingo"]
DIAS_CURTO = ["seg", "ter", "qua", "qui", "sex", "sáb", "dom"]

cache = {}
status = {"versao": VERSAO, "envio_configurado": bool(EVO_TOKEN and DESTINOS), "destinos": len(DESTINOS)}


def log(*a):
    print(agora().strftime("[%F %T]"), *a, flush=True)


def agora():
    if AGORA_FIXO:
        return datetime.fromisoformat(AGORA_FIXO).replace(tzinfo=BRT)
    return datetime.now(BRT)


def ms_brt(d, hh=0, mm=0, ss=0):
    return int(datetime(d.year, d.month, d.day, hh, mm, ss, tzinfo=BRT).timestamp() * 1000)


def de_ms(ms):
    return datetime.fromtimestamp(ms / 1000, BRT) if ms else None


def hm(dt_):
    return dt_.strftime("%H:%M") if dt_ else "--"


def norm(s):
    s = unicodedata.normalize("NFKD", s or "").encode("ascii", "ignore").decode().lower()
    return re.sub(r"\s+", " ", s).strip()


def nome_curto(n):
    partes = [p for p in (n or "").split() if p.lower() not in ("da", "de", "do", "das", "dos", "e")]
    return " ".join(p.capitalize() if p.isupper() or p.islower() else p for p in partes[:2]) or (n or "?")


def http(metodo, url, corpo=None, cab=None, tentativas=2, timeout=60):
    ultimo = None
    for i in range(tentativas):
        req = urllib.request.Request(url, method=metodo, data=None if corpo is None else json.dumps(corpo).encode(),
                                     headers={"Content-Type": "application/json", "Accept": "application/json", **(cab or {})})
        try:
            with urllib.request.urlopen(req, timeout=timeout) as r:
                txt = r.read().decode()
                return r.status, (json.loads(txt) if txt.strip() else None)
        except urllib.error.HTTPError as e:
            ultimo = (e.code, e.read().decode(errors="replace")[:300])
            if e.code < 500:
                break
        except Exception as e:  # rede, timeout
            ultimo = (0, str(e)[:300])
        time.sleep(3 * (i + 1))
    return ultimo


def conteudo(d):
    if isinstance(d, list):
        return d
    if isinstance(d, dict):
        if isinstance(d.get("content"), list):
            return d["content"]
        it = d.get("item")
        if isinstance(it, dict) and isinstance(it.get("content"), list):
            return it["content"]
        if isinstance(it, list):
            return it
    return []


def tg_get(url):
    st, d = http("GET", url, cab={"Authorization": TG_AUTH})
    if st != 200:
        raise RuntimeError(f"Sólides {st}: {str(d)[:120]}")
    return d


# ---------------------------------------------------------------- banco local
def db():
    con = sqlite3.connect(os.path.join(DADOS, "ponto.db"))
    con.execute("create table if not exists batidas (id integer primary key, emp integer not null, dia text not null,"
                " entrada integer, saida integer, situacao text)")
    con.execute("create index if not exists batidas_dia on batidas(dia)")
    return con


def ler_estado():
    try:
        with open(os.path.join(DADOS, "estado.json")) as f:
            return json.load(f)
    except Exception:
        return {}


def gravar_estado(e):
    tmp = os.path.join(DADOS, "estado.json.tmp")
    with open(tmp, "w") as f:
        json.dump(e, f, ensure_ascii=False)
    os.replace(tmp, os.path.join(DADOS, "estado.json"))


def baixar_batidas(d1, d2):
    """Baixa as batidas de d1 a d2 (inclusive) e substitui esses dias no banco local."""
    regs, pagina = [], 0
    while True:
        d = tg_get(f"{TG_PUNCH}?startDate={ms_brt(d1)}&endDate={ms_brt(d2, 23, 59, 59)}&page={pagina}&size=500")
        regs += conteudo(d)
        if not isinstance(d, dict) or d.get("last", True) or pagina > 40:
            break
        pagina += 1
    linhas = []
    for r in regs:
        if r.get("excluded") or str(r.get("status") or "").upper() in ("REPROVED", "REJECTED", "REPROVADO", "CANCELED"):
            continue
        dia = r.get("date") or (de_ms(r.get("dateIn")).date().isoformat() if r.get("dateIn") else None)
        if not dia or not r.get("employeeId"):
            continue
        linhas.append((r["id"], r["employeeId"], dia, r.get("dateIn"), r.get("dateOut"), r.get("status")))
    con = db()
    with con:
        con.execute("delete from batidas where dia between ? and ?", (d1.isoformat(), d2.isoformat()))
        con.executemany("insert or replace into batidas values (?,?,?,?,?,?)", linhas)
    con.close()
    status["ultima_leitura"] = agora().isoformat(timespec="seconds")
    status["ultima_leitura_registros"] = len(linhas)
    return len(linhas)


def batidas_do_dia(dia):
    con = db()
    out = {}
    for emp, ent, sai in con.execute("select emp, entrada, saida from batidas where dia=? order by entrada", (dia.isoformat(),)):
        out.setdefault(emp, []).append((de_ms(ent), de_ms(sai)))
    con.close()
    return out


def dias_com_dados():
    con = db()
    n = con.execute("select count(distinct dia) from batidas").fetchone()[0]
    con.close()
    return n


# ---------------------------------------------------------------- cadastros
def funcionarios():
    c = cache.get("func")
    if c and time.time() - c[0] < 6 * 3600:
        return c[1]
    # escalas "Não registra ponto" (ex.: diretoria) ficam de fora
    sem_ponto = {w.get("id") for w in conteudo(tg_get(f"{TG_EMPLOYER}/work-schedule?size=500"))
                 if "nao registra ponto" in norm(w.get("name"))}
    lst = [x for x in conteudo(tg_get(f"{TG_EMPLOYER}/employee/find-all?size=500"))
           if not x.get("fired") and x.get("recordsPunch", True)
           and (x.get("currentWorkSchedule") or {}).get("id") not in sem_ponto]
    cache["func"] = (time.time(), lst)
    return lst


def pessoas_hub():
    st, d = http("POST", f"{PEOPLE_URL}/rest/v1/rpc/ponto_pessoas", {"p_chave": CHAVE}, {"apikey": PEOPLE_KEY})
    if st != 200 or not isinstance(d, list):
        raise RuntimeError(f"Hub People {st}: {str(d)[:120]}")
    return d


def ausencias(dia):
    """ids de quem tem ausência de dia inteiro lançada na Sólides nesse dia (folga, férias, atestado...)."""
    desde = int((time.time() - 200 * 86400) * 1000)
    regs, pagina = [], 0
    while True:
        d = tg_get(f"{TG_EMPLOYER}/adjustment/find-all?lastUpdate={desde}&size=500&page={pagina}")
        regs += conteudo(d)
        if not isinstance(d, dict) or d.get("last", True) or pagina > 20:
            break
        pagina += 1
    ids = set()
    for a in regs:
        if not a.get("fullDay") or str(a.get("status") or "").upper() in ("REPROVADO", "REJECTED", "CANCELADO"):
            continue
        ini, fim = de_ms(a.get("startDate")), de_ms(a.get("endDate") or a.get("startDate"))
        emp = (a.get("employeeDTO") or {}).get("id")
        if ini and fim and emp and ini.date() <= dia <= fim.date():
            ids.add(emp)
    return ids


def feriados(ano):
    c = cache.get(("fer", ano))
    if c and time.time() - c[0] < 12 * 3600:
        return c[1]
    dias = set()
    for cal in conteudo(tg_get(f"{TG_EMPLOYER}/holiday-calendar/?year={ano}")):
        for h in cal.get("holidays") or []:
            if h.get("date"):
                dias.add(h["date"])
    cache[("fer", ano)] = (time.time(), dias)
    return dias


def horario(txt):
    hs = [(int(h), int(m)) for h, m in re.findall(r"(\d{1,2})\s*[:hH]\s*(\d{2})", txt or "") if int(h) < 24 and int(m) < 60]
    ini = hs[0] if hs else None
    fim = hs[1] if len(hs) > 1 else None
    return ini, fim


def montar_pessoas(dia):
    hub = pessoas_hub()
    por_email = {norm(h["email"]): h for h in hub if h.get("email")}
    por_nome = {norm(h["nome"]): h for h in hub}
    pessoas = []
    for f in funcionarios():
        h = por_email.get(norm(f.get("email"))) or por_nome.get(norm(f.get("name")))
        if not h:
            p = norm(f.get("name")).split()
            cand = [x for x in hub if p and norm(x["nome"]).split()[:1] == p[:1] and norm(x["nome"]).split()[-1:] == p[-1:]]
            h = cand[0] if len(cand) == 1 else None
        ini, fim = horario(h["horario"]) if h else (None, None)
        pessoas.append({
            "id": f["id"], "nome": nome_curto(h["nome"] if h else f.get("name")),
            "ini": datetime(dia.year, dia.month, dia.day, *ini, tzinfo=BRT) if ini else None,
            "fim": datetime(dia.year, dia.month, dia.day, *fim, tzinfo=BRT) if fim else None,
            "no_hub": bool(h),
        })
    pessoas.sort(key=lambda p: norm(p["nome"]))
    return pessoas


def veio_no_ultimo(dia, emp, fer):
    """A pessoa bateu ponto no mesmo dia da semana anterior (pulando feriado)? None se não há dado."""
    for semanas in (1, 2):
        d = dia - timedelta(days=7 * semanas)
        if d.isoformat() in fer:
            continue
        b = cache.get(("dia", d))
        if b is None:
            b = batidas_do_dia(d)
            cache[("dia", d)] = b
        if not b:
            continue  # dia sem nenhum dado (loja fechada ou histórico incompleto)
        return bool(b.get(emp))
    return None


# ---------------------------------------------------------------- resumos
def resumo(tipo, ref, teste=False):
    dia = ref.date()
    fer = feriados(dia.year) | feriados(dia.year - 1 if dia.month == 1 else dia.year)
    pessoas = montar_pessoas(dia)
    hoje = batidas_do_dia(dia)
    fora = ausencias(dia)
    cab = f"*Ponto · {DIAS_CURTO[dia.weekday()]} {dia.strftime('%d/%m')} · {ref.hour}h{ref.strftime('%M')}*"
    if teste:
        cab = "[TESTE] " + cab
    nome_dia = DIAS[dia.weekday()]
    blocos = []

    def dica(p):
        v = veio_no_ultimo(dia, p["id"], fer)
        artigo = "no último" if dia.weekday() >= 5 else "na última"
        return f" · não veio {artigo} {nome_dia}" if v is False else ""

    if not hoje and len(fora) < len(pessoas):
        return cab + "\n\nNenhuma batida de ninguém registrada na Sólides até agora. Se não for folga geral, confira se o ponto está funcionando."
    if tipo == "manha":
        sem, atraso = [], []
        for p in pessoas:
            if p["id"] in fora:
                continue
            b = hoje.get(p["id"])
            if not b:
                if p["ini"] and p["ini"] > ref - timedelta(minutes=10):
                    continue  # entra mais tarde
                sem.append(f"• {p['nome']}" + (f" (entra {hm(p['ini'])})" if p["ini"] else "") + dica(p))
            elif p["ini"]:
                ent = b[0][0] or b[0][1]
                if ent and ent > p["ini"] + timedelta(minutes=TOLERANCIA):
                    mins = int((ent - p["ini"]).total_seconds() // 60)
                    atraso.append(f"• {p['nome']}: {hm(ent)} (entra {hm(p['ini'])}, +{mins} min)")
        if sem:
            blocos.append(f"*Sem entrada até agora ({len(sem)})*\n" + "\n".join(sem))
        if atraso:
            blocos.append(f"*Atraso acima de {TOLERANCIA} min ({len(atraso)})*\n" + "\n".join(atraso))
        if not blocos:
            blocos.append(f"Todos com entrada registrada e nenhum atraso acima de {TOLERANCIA} min. ✅")
        extra = []
        n_fora = len([p for p in pessoas if p["id"] in fora])
        if n_fora:
            extra.append(f"Ausência lançada na Sólides hoje: {n_fora}")
        sem_hor = len([p for p in pessoas if not p["ini"]])
        if sem_hor:
            extra.append(f"Sem horário no Hub People (atraso não calculado): {sem_hor}")
        if extra:
            blocos.append("\n".join(extra))
    else:
        sem_saida, nao_voltou, almoco_curto, sem_almoco, nenhuma = [], [], [], [], []
        for p in pessoas:
            if p["id"] in fora:
                continue
            b = hoje.get(p["id"])
            if not b:
                nenhuma.append(f"• {p['nome']}{dica(p)}")
                continue
            if p["fim"] and p["fim"] > ref:
                continue  # ainda no horário
            ultima_ent, ultima_sai = b[-1]
            primeira = b[0][0] or b[0][1]
            if ultima_sai is None:
                obs = " · sem batida de almoço" if len(b) == 1 and primeira and (ref - primeira) > timedelta(hours=6) else ""
                sem_saida.append(f"• {p['nome']}" + (f" (sai {hm(p['fim'])})" if p["fim"] else "") + obs)
                continue
            if len(b) == 1:
                ent, sai = b[0]
                if ent and sai:
                    if sai.hour < 16 and (not p["fim"] or (p["fim"] - sai) > timedelta(hours=1)):
                        nao_voltou.append(f"• {p['nome']}: saiu {hm(sai)}" + (f" (sai {hm(p['fim'])})" if p["fim"] else ""))
                    elif (sai - ent) > timedelta(hours=6):
                        sem_almoco.append(f"• {p['nome']}: {hm(ent)} às {hm(sai)} direto")
            else:
                s1, e2 = b[0][1], b[1][0]
                if s1 and e2:
                    intervalo = int((e2 - s1).total_seconds() // 60)
                    if 0 <= intervalo < 60:
                        almoco_curto.append(f"• {p['nome']}: {intervalo} min ({hm(s1)} às {hm(e2)})")
        for titulo, lst in (("Ainda sem batida de saída", sem_saida), ("Saiu e não voltou", nao_voltou),
                            ("Almoço menor que 1h", almoco_curto), ("Sem batida de almoço", sem_almoco),
                            ("Sem nenhuma batida hoje", nenhuma)):
            if lst:
                blocos.append(f"*{titulo} ({len(lst)})*\n" + "\n".join(lst))
        if not blocos:
            blocos.append("Batidas do dia completas, sem pendência. ✅")
    return cab + "\n\n" + "\n\n".join(blocos)


# ---------------------------------------------------------------- envio e status
def enviar(texto, para=None):
    para = para or DESTINOS
    if DRY:
        print("----- (DRY_RUN) para", len(para), "destino(s)\n" + texto + "\n-----", flush=True)
        return len(para)
    if not EVO_TOKEN or not para:
        log("envio não configurado; mensagem não enviada")
        return 0
    ok = 0
    for n in para:
        st, d = http("POST", f"{EVO_URL}/message/sendText/{urllib.parse.quote(EVO_INST)}", {"number": n, "text": texto},
                     {"apikey": EVO_TOKEN}, tentativas=2, timeout=30)
        if st in (200, 201):
            ok += 1
        else:
            log("falha ao enviar:", st, str(d)[:150])
        time.sleep(2)
    return ok


def gravar_status():
    if DRY or not CHAVE:
        return
    st, d = http("POST", f"{PEOPLE_URL}/rest/v1/rpc/ponto_status_gravar", {"p_chave": CHAVE, "p_dados": status},
                 {"apikey": PEOPLE_KEY}, tentativas=1, timeout=20)
    if st not in (200, 204):
        log("status não gravado:", st, str(d)[:120])


def erro(onde, e):
    msg = str(e)[:200]
    log("ERRO", onde, msg)
    status["ultimo_erro"] = {"quando": agora().isoformat(timespec="seconds"), "onde": onde, "msg": msg}
    est = ler_estado()
    ultimo = est.get("ultimo_aviso_erro", 0)
    if ERROS_PARA and time.time() - ultimo > 6 * 3600:
        if enviar(f"⚠️ Alerta de ponto: erro em {onde}. {msg[:120]}", [ERROS_PARA]):
            est["ultimo_aviso_erro"] = time.time()
            gravar_estado(est)


# ---------------------------------------------------------------- backup da VPS
def verificar_backup():
    """Lê o status do backup diário; se falhou ou atrasou, avisa no WhatsApp (uma vez por dia, entre 7h e 22h)."""
    try:
        with open(BACKUP_STATUS) as f:
            b = json.load(f)
    except FileNotFoundError:
        status["backup"] = {"situacao": "sem status ainda"}
        return
    except Exception as e:
        status["backup"] = {"situacao": f"erro ao ler: {str(e)[:80]}"}
        return
    probs = list(b.get("problemas") or [])
    try:
        fim = datetime.fromisoformat(b.get("fim"))
        if agora() - fim > timedelta(hours=27):
            probs.insert(0, f"a última cópia foi em {fim.strftime('%d/%m %H:%M')} (atrasada)")
    except Exception:
        probs.insert(0, "status do backup sem data")
    r, x = b.get("restauracao") or {}, b.get("externo") or {}
    status["backup"] = {"fim": b.get("fim"), "ok": not probs, "problemas": probs[:5], "disco_livre_gb": b.get("disco_livre_gb"),
                        "restauracao": {k: r.get(k) for k in ("quando", "ok", "pessoas", "ocorrencias", "motivo") if k in r},
                        "externo": {k: x.get(k) for k in ("quando", "ok", "partes", "mb", "motivo") if k in x}}
    h = agora()
    if probs and 7 <= h.hour < 22:
        est = ler_estado()
        if est.get("backup_avisado") != h.date().isoformat():
            if enviar("⚠️ Backup da VPS: " + "; ".join(probs[:3]) + ".", [ERROS_PARA]):
                est["backup_avisado"] = h.date().isoformat()
                gravar_estado(est)


# ---------------------------------------------------------------- agenda
def dia_util(d):
    if d.isoformat() in FOLGAS:
        return False
    try:
        return d.weekday() < 6 and d.isoformat() not in feriados(d.year)
    except Exception as e:
        erro("feriados", e)
        return d.weekday() < 6


def rodar(chave_slot, quando, fn):
    est = ler_estado()
    feitos = est.setdefault("feitos", {})
    hoje = quando.date().isoformat()
    if chave_slot in feitos.get(hoje, []):
        return
    agora_ = agora()
    if not (quando <= agora_ < quando + timedelta(minutes=JANELA_ATRASO)):
        return
    try:
        fn()
    except Exception as e:
        erro(chave_slot, e)
    est = ler_estado()
    feitos = est.setdefault("feitos", {})
    feitos.setdefault(hoje, []).append(chave_slot)
    for k in list(feitos):
        if k < (agora_.date() - timedelta(days=3)).isoformat():
            del feitos[k]
    gravar_estado(est)
    gravar_status()


def alerta(tipo, ref, teste=False):
    for k in [k for k in cache if isinstance(k, tuple) and k[0] == "dia"]:
        del cache[k]
    baixar_batidas(ref.date(), ref.date())
    texto = resumo(tipo, ref, teste)
    n = enviar(texto)
    status["ultimo_alerta"] = {"tipo": tipo, "quando": ref.isoformat(timespec="minutes"), "enviados": n,
                               "teste": teste, "linhas": texto.count("\n• ") + texto.startswith("• ")}
    log(f"alerta {tipo}: enviado para {n} de {len(DESTINOS)}")


def ciclo():
    agora_ = agora()
    hoje = agora_.date()
    if time.time() - cache.get("backup_visto", 0) > 600:
        cache["backup_visto"] = time.time()
        antes = json.dumps(status.get("backup"), sort_keys=True)
        verificar_backup()
        if json.dumps(status.get("backup"), sort_keys=True) != antes:
            gravar_status()
    if TESTE:
        try:
            quando = datetime.fromisoformat(TESTE).replace(tzinfo=BRT)
            est = ler_estado()
            if agora_ >= quando and est.get("teste_feito") != TESTE:
                try:
                    alerta("manha", agora_, teste=True)  # o teste usa sempre o resumo da manhã (entradas e atrasos)
                except Exception as e:
                    erro("teste", e)
                est = ler_estado()
                est["teste_feito"] = TESTE
                gravar_estado(est)
                gravar_status()
        except ValueError:
            pass
    if not dia_util(hoje):
        rodar("completa", datetime(hoje.year, hoje.month, hoje.day, 23, 0, tzinfo=BRT),
              lambda: baixar_batidas(hoje - timedelta(days=2), hoje))
        return
    for h in LEITURAS:
        hh, mm = map(int, h.split(":"))
        quando = datetime(hoje.year, hoje.month, hoje.day, hh, mm, tzinfo=BRT)
        if h in ALERTAS:
            rodar("alerta " + h, quando, lambda t=ALERTAS[h], q=quando: alerta(t, q))
        else:
            rodar("leitura " + h, quando, lambda: baixar_batidas(hoje, hoje))
    rodar("completa", datetime(hoje.year, hoje.month, hoje.day, 23, 0, tzinfo=BRT),
          lambda: baixar_batidas(hoje - timedelta(days=2), hoje))


def main():
    os.makedirs(DADOS, exist_ok=True)
    faltando = [n for n, v in (("TANGERINO_AUTH", TG_AUTH), ("PONTO_CHAVE", CHAVE), ("PEOPLE_KEY", PEOPLE_KEY)) if not v]
    if faltando:
        log("faltam segredos:", ", ".join(faltando))
        time.sleep(600)
        sys.exit(1)
    log(f"ponto {VERSAO} iniciado; envio configurado: {status['envio_configurado']} ({len(DESTINOS)} destino(s))")
    try:
        hoje = agora().date()
        if dias_com_dados() < 30:
            n = baixar_batidas(hoje - timedelta(days=63), hoje)
            log(f"histórico carregado: {n} batidas")
        else:
            baixar_batidas(hoje - timedelta(days=2), hoje)
        status["iniciado"] = agora().isoformat(timespec="seconds")
    except Exception as e:
        erro("início", e)
    gravar_status()
    while True:
        try:
            ciclo()
        except Exception as e:
            erro("ciclo", e)
        if AGORA_FIXO:
            break
        time.sleep(20)


if __name__ == "__main__":
    if len(sys.argv) > 1 and sys.argv[1] in ("manha", "tarde"):  # teste local: python3 ponto.py manha
        os.makedirs(DADOS, exist_ok=True)
        ref = agora()
        if dias_com_dados() < 30:
            baixar_batidas(ref.date() - timedelta(days=63), ref.date())
        else:
            baixar_batidas(ref.date(), ref.date())
        print(resumo(sys.argv[1], ref))
    else:
        main()
