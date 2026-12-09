"""Lição 08: cada pessoa só recebe trechos dos documentos que pode ver.

O filtro acontece no Postgres, antes de o trecho entrar no prompt. A pergunta
não escolhe quem está perguntando.

    docker run -d --name rag-pg -p 5432:5432 -e POSTGRES_PASSWORD=postgres pgvector/pgvector:pg16
    export DATABASE_URL=postgresql://postgres:postgres@localhost:5432/postgres
    python licoes/08_permissoes.py

O script aplica sql/0001_rag.sql e sql/0002_permissoes.sql, indexa os arquivos
de exemplos/permissoes/ e confere Ana, Bruno, Caio e Diana. Sai com erro se
algum check falhar. Usa o embedder de brinquedo (384 dimensões), então não
baixa modelo.
"""
import os
import sys

import _base  # noqa: F401
from _base import titulo

from rag.permissoes import provar
from rag.postgres import conectar

url = os.environ.get("DATABASE_URL")
if not url:
    sys.exit(
        "Defina DATABASE_URL com a conexão do Postgres (lição 08).\n"
        "Exemplo com Docker: docker run -d --name rag-pg -p 5432:5432 "
        "-e POSTGRES_PASSWORD=postgres pgvector/pgvector:pg16\n"
        "export DATABASE_URL=postgresql://postgres:postgres@localhost:5432/postgres"
    )

conn = conectar(url)
try:
    resultado = provar(conn)
finally:
    conn.close()

titulo("Permissão na busca")
for linha in resultado.linhas:
    print(linha)
if resultado.falhas:
    sys.exit(1)
