# Manda o resumo do backup (datas, tamanhos e contagens, nada de cliente) para o painel: tabela sys_backup do CRM.
import json, os, sys, urllib.request

with open(sys.argv[1]) as f:
    status = json.load(f)
ref, chave = os.environ["CRM_REF"], os.environ["CRM_SERVICE_KEY"]
corpo = json.dumps({"id": 1, "fim": status["fim"], "ok": status["ok"], "resumo": status}).encode()
req = urllib.request.Request(
    f"https://{ref}.supabase.co/rest/v1/sys_backup?on_conflict=id", data=corpo, method="POST",
    headers={"apikey": chave, "Authorization": "Bearer " + chave, "Content-Type": "application/json",
             "Prefer": "resolution=merge-duplicates,return=minimal"})
try:
    urllib.request.urlopen(req, timeout=30).read()
    print("painel avisado do backup")
except Exception as e:
    print("painel não foi avisado do backup:", str(e)[:120])
