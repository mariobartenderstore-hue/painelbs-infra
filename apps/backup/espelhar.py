# Baixa do Supabase Storage os arquivos que ainda não estão na cópia (ou mudaram de tamanho).
import os, sys, urllib.parse, urllib.request, datetime
ref, chave, lista, destino = sys.argv[1:]
novos = erros = 0
for linha in open(lista, encoding="utf-8"):
    linha = linha.rstrip("\n")
    if not linha:
        continue
    bucket, nome, tam = linha.split("|", 2)
    caminho = os.path.join(destino, bucket, nome)
    if os.path.exists(caminho) and (not tam or str(os.path.getsize(caminho)) == tam):
        continue
    os.makedirs(os.path.dirname(caminho), exist_ok=True)
    url = "https://%s.supabase.co/storage/v1/object/authenticated/%s/%s" % (ref, bucket, urllib.parse.quote(nome))
    try:
        req = urllib.request.Request(url, headers={"Authorization": "Bearer " + chave, "apikey": chave})
        dados = urllib.request.urlopen(req, timeout=120).read()
        with open(caminho + ".tmp", "wb") as f:
            f.write(dados)
        os.replace(caminho + ".tmp", caminho)
        novos += 1
    except Exception as e:
        erros += 1
        print("[%s] erro no anexo %s/%s: %s" % (datetime.datetime.now().strftime("%F %T"), bucket, nome, e))
print("[%s] %s: anexos novos %d, erros %d" % (datetime.datetime.now().strftime("%F %T"), destino, novos, erros))
