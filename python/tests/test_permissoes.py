import os

import pytest

from rag.permissoes import provar
from rag.postgres import buscar, conectar
from rag.provedores import EmbedderBrinquedo


def test_usuario_vazio_nao_libera_a_busca():
    with pytest.raises(ValueError, match="vazio"):
        buscar(None, "c", "p", EmbedderBrinquedo(384), usuario_id="  ")


def test_prova_de_permissao():
    url = os.environ.get("DATABASE_URL")
    if not url:
        pytest.skip("defina DATABASE_URL para rodar a prova da lição 08")
    conn = conectar(url)
    try:
        resultado = provar(conn)
    finally:
        conn.close()
    assert resultado.falhas == [], "\n".join(resultado.linhas)
