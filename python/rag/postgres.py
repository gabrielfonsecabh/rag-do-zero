"""Armazenamento em Postgres com pgvector (lições 07 e 08).

Usa psycopg e manda o vetor como texto ('[0.1,0.2,...]'::vector), sem
dependência extra. O esquema da lição 07 está em sql/0001_rag.sql. A
permissão por empresa e área está em sql/0002_permissoes.sql.
"""

from __future__ import annotations

import json
from pathlib import Path

from .chunking import Trecho
from .indice import IndiceIncompativel
from .provedores import Embedder

ARQUIVO_SQL = Path(__file__).resolve().parents[2] / "sql" / "0001_rag.sql"
ARQUIVO_SQL_PERMISSOES = Path(__file__).resolve().parents[2] / "sql" / "0002_permissoes.sql"


def _vetor_sql(v: list[float]) -> str:
    return "[" + ",".join(f"{x:.6f}" for x in v) + "]"


def conectar(url: str):
    try:
        import psycopg
    except ImportError as e:
        raise RuntimeError("Instale o driver: pip install 'psycopg[binary]'") from e
    return psycopg.connect(url, autocommit=True)


def criar_esquema(conn) -> None:
    conn.execute(ARQUIVO_SQL.read_text(encoding="utf-8"))


def criar_esquema_permissoes(conn) -> None:
    """Aplica a lição 07 e a permissão da lição 08. Pode rodar de novo."""
    criar_esquema(conn)
    conn.execute(ARQUIVO_SQL_PERMISSOES.read_text(encoding="utf-8"))


def _dimensao_da_tabela(conn) -> int:
    linha = conn.execute(
        """select atttypmod from pg_attribute
            where attrelid = 'rag.trechos'::regclass and attname = 'embedding'"""
    ).fetchone()
    return int(linha[0])


def indexar(conn, colecao: str, trechos: list[Trecho], embedder: Embedder) -> int:
    vetores = embedder.embed_documentos([t.texto_para_embedding for t in trechos])
    dim = len(vetores[0]) if vetores else 0
    if vetores and dim != _dimensao_da_tabela(conn):
        raise IndiceIncompativel(
            f"O modelo gera {dim} dimensões e a tabela foi criada com "
            f"{_dimensao_da_tabela(conn)}. Ajuste vector(N) em sql/0001_rag.sql e recrie."
        )
    with conn.transaction():
        conn.execute("delete from rag.colecoes where id = %s", (colecao,))
        conn.execute(
            "insert into rag.colecoes (id, embedder, dimensao) values (%s, %s, %s)",
            (colecao, embedder.nome, dim),
        )
        with conn.cursor() as cur:
            cur.executemany(
                """insert into rag.trechos (colecao, arquivo, secao, texto, embedding)
                   values (%s, %s, %s, %s, %s::vector)""",
                [(colecao, t.arquivo, t.secao, t.texto, _vetor_sql(v)) for t, v in zip(trechos, vetores)],
            )
    return len(trechos)


def conferir(conn, colecao: str, embedder: Embedder) -> None:
    linha = conn.execute("select embedder from rag.colecoes where id = %s", (colecao,)).fetchone()
    if linha is None:
        raise IndiceIncompativel(f"A coleção '{colecao}' não existe. Indexe primeiro.")
    if linha[0] != embedder.nome:
        raise IndiceIncompativel(
            f"A coleção '{colecao}' foi indexada com '{linha[0]}' e a busca está usando "
            f"'{embedder.nome}'. Reindexe com o modelo novo."
        )


def gravar_documento(
    conn,
    colecao: str,
    arquivo: str,
    trechos: list[Trecho],
    embedder: Embedder,
    *,
    empresa_id: str,
    area_id: str | None,
    metadados: dict | None = None,
) -> int:
    """Grava os trechos de um arquivo e a linha de rag.documentos que define quem vê.

    area_id None deixa o arquivo visível para toda a empresa. metadados vai
    para a coluna jsonb e não participa da permissão.
    """
    if not trechos:
        raise ValueError(f"o arquivo '{arquivo}' não gerou trechos")
    if any(t.arquivo != arquivo for t in trechos):
        raise ValueError("todos os trechos precisam ser do mesmo arquivo")
    vetores = embedder.embed_documentos([t.texto_para_embedding for t in trechos])
    dim = len(vetores[0])
    tabela = _dimensao_da_tabela(conn)
    if dim != tabela:
        raise IndiceIncompativel(
            f"O modelo gera {dim} dimensões e a tabela foi criada com {tabela}. "
            "Ajuste vector(N) em sql/0001_rag.sql e em sql/0002_permissoes.sql e recrie."
        )
    existente = conn.execute("select embedder from rag.colecoes where id = %s", (colecao,)).fetchone()
    if existente and existente[0] != embedder.nome:
        raise IndiceIncompativel(
            f"A coleção '{colecao}' foi indexada com '{existente[0]}' e a gravação está usando "
            f"'{embedder.nome}'. Reindexe com o modelo novo."
        )
    meta = json.dumps(metadados or {}, ensure_ascii=False)
    with conn.transaction():
        conn.execute(
            """insert into rag.colecoes (id, embedder, dimensao) values (%s, %s, %s)
               on conflict (id) do update set embedder = excluded.embedder, dimensao = excluded.dimensao""",
            (colecao, embedder.nome, dim),
        )
        conn.execute("delete from rag.trechos where colecao = %s and arquivo = %s", (colecao, arquivo))
        conn.execute(
            """insert into rag.documentos (colecao, arquivo, empresa_id, area_id)
               values (%s, %s, %s, %s)
               on conflict (colecao, arquivo) do update
                 set empresa_id = excluded.empresa_id, area_id = excluded.area_id""",
            (colecao, arquivo, empresa_id, area_id),
        )
        with conn.cursor() as cur:
            cur.executemany(
                """insert into rag.trechos (colecao, arquivo, secao, texto, metadados, embedding)
                   values (%s, %s, %s, %s, %s::jsonb, %s::vector)""",
                [
                    (colecao, arquivo, t.secao, t.texto, meta, _vetor_sql(v))
                    for t, v in zip(trechos, vetores)
                ],
            )
    return len(trechos)


def buscar(
    conn,
    colecao: str,
    pergunta: str,
    embedder: Embedder,
    k: int = 4,
    hibrida: bool = True,
    usuario_id: str | None = None,
):
    """Busca trechos. Com usuario_id, só devolve o que essa pessoa pode ver.

    O id tem de ser o que o login já verificou. Ele é gravado na transação
    como app.usuario_id; a função SQL não recebe a pessoa como argumento, e
    a pergunta não escolhe quem está perguntando. Sem usuario_id, usa a busca
    da lição 07, sem filtro: caminho de operação, não de resposta a usuário.
    """
    if usuario_id is not None:
        usuario_id = usuario_id.strip()
        if not usuario_id:
            raise ValueError(
                "usuario_id vazio. Passe o id autenticado ou, só para operação, omita o argumento."
            )
    conferir(conn, colecao, embedder)
    v = _vetor_sql(embedder.embed_pergunta(pergunta))
    if usuario_id is None:
        if hibrida:
            sql = "select arquivo, secao, texto, score from rag.buscar_hibrido(%s, %s, %s::vector, %s)"
            params = (colecao, pergunta, v, k)
        else:
            sql = "select arquivo, secao, texto, similaridade from rag.buscar(%s, %s::vector, %s)"
            params = (colecao, v, k)
        linhas = conn.execute(sql, params).fetchall()
    else:
        if hibrida:
            sql = "select arquivo, secao, texto, score from rag.buscar_hibrido_permitido(%s, %s, %s::vector, %s)"
            params = (colecao, pergunta, v, k)
        else:
            sql = "select arquivo, secao, texto, similaridade from rag.buscar_permitido(%s, %s::vector, %s)"
            params = (colecao, v, k)
        # set_config(..., true) dura só esta transação, para não vazar num pool.
        with conn.transaction():
            conn.execute("select set_config('app.usuario_id', %s, true)", (usuario_id,))
            linhas = conn.execute(sql, params).fetchall()
    return [
        (Trecho(id=f"{a}#pg", arquivo=a, secao=s, texto=t), float(score))
        for a, s, t, score in linhas
    ]
