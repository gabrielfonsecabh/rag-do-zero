/**
 * Onde os vetores moram. Duas implementações com a mesma interface:
 *
 * - ArmazenamentoJson: um arquivo local. Zero instalação, bom para aprender.
 * - ArmazenamentoPostgres: Postgres com pgvector (Supabase serve). É o de
 *   produção, com busca híbrida (semântica + palavra-chave).
 *
 * `criarArmazenamento()` escolhe pelo DATABASE_URL: definido, usa Postgres.
 * Com `usuarioId`, a busca no Postgres usa a permissão da lição 08. Sem ele,
 * vale a busca da lição 07, sem filtro por pessoa.
 *
 * Os dois gravam o nome do embedder que indexou e recusam buscar com outro.
 * Vetores de modelos diferentes não se comparam, e sem essa trava a busca
 * devolveria lixo sem erro nenhum.
 */
import { existsSync, readFileSync, writeFileSync } from 'node:fs'
import { readFile } from 'node:fs/promises'
import pg from 'pg'

import type { Trecho } from './chunking.js'
import type { Vetor } from './provedores.js'

export interface Achado {
  trecho: Trecho
  score: number
}

export interface Armazenamento {
  gravar(colecao: string, embedder: string, trechos: Trecho[], vetores: Vetor[]): Promise<void>
  buscar(colecao: string, embedder: string, pergunta: string, vetor: Vetor, k: number, usuarioId?: string | null): Promise<Achado[]>
  fechar(): Promise<void>
}

export class IndiceIncompativel extends Error {}

function conferir(colecao: string, gravado: string | undefined, pedido: string) {
  if (gravado === undefined) throw new IndiceIncompativel(`A coleção '${colecao}' não existe. Rode "npm run indexar" primeiro.`)
  if (gravado !== pedido) {
    throw new IndiceIncompativel(
      `A coleção '${colecao}' foi indexada com '${gravado}' e a busca está usando '${pedido}'. Reindexe com o modelo novo.`,
    )
  }
}

const produtoInterno = (a: Vetor, b: Vetor) => a.reduce((s, x, i) => s + x * (b[i] ?? 0), 0)

interface ArquivoJson {
  [colecao: string]: { embedder: string; trechos: Trecho[]; vetores: Vetor[] }
}

export class ArmazenamentoJson implements Armazenamento {
  constructor(private readonly caminho: string) {}

  private ler(): ArquivoJson {
    return existsSync(this.caminho) ? JSON.parse(readFileSync(this.caminho, 'utf8')) : {}
  }

  async gravar(colecao: string, embedder: string, trechos: Trecho[], vetores: Vetor[]) {
    const dados = this.ler()
    dados[colecao] = { embedder, trechos, vetores: vetores.map((v) => v.map((x) => Math.round(x * 1e6) / 1e6)) }
    writeFileSync(this.caminho, JSON.stringify(dados))
  }

  async buscar(colecao: string, embedder: string, _pergunta: string, vetor: Vetor, k: number, usuarioId?: string | null) {
    if (usuarioId != null) {
      if (!usuarioId.trim()) {
        throw new Error('usuarioId vazio. Passe o id autenticado ou, só para operação, omita o argumento.')
      }
      throw new Error('O índice JSON não aplica permissão por pessoa. Use Postgres com sql/0002_permissoes.sql (lição 08).')
    }
    const c = this.ler()[colecao]
    conferir(colecao, c?.embedder, embedder)
    return c!.trechos
      .map((trecho, i) => ({ trecho, score: produtoInterno(c!.vetores[i]!, vetor) }))
      .sort((a, b) => b.score - a.score)
      .slice(0, k)
  }

  async fechar() {}
}

const vetorSql = (v: Vetor) => `[${v.map((x) => x.toFixed(6)).join(',')}]`

export class ArmazenamentoPostgres implements Armazenamento {
  private readonly pool: pg.Pool
  constructor(url: string, private readonly hibrida = true) {
    this.pool = new pg.Pool({ connectionString: url })
  }

  /** Roda um arquivo SQL (vários comandos). Pode rodar de novo quando o arquivo permite. */
  async aplicarSql(caminhoSql: string) {
    await this.pool.query(await readFile(caminhoSql, 'utf8'))
  }

  /** Cria o esquema de sql/0001_rag.sql. Pode rodar de novo sem erro. */
  async criarEsquema(caminhoSql: string) {
    await this.aplicarSql(caminhoSql)
  }

  /**
   * Grava um arquivo e a linha de rag.documentos que define quem pode vê-lo.
   * areaId null deixa o arquivo visível para toda a empresa. metadados vai
   * para a coluna jsonb e não participa da permissão.
   */
  async gravarDocumento(
    colecao: string,
    embedder: string,
    arquivo: string,
    trechos: Trecho[],
    vetores: Vetor[],
    permissao: { empresaId: string; areaId: string | null; metadados?: Record<string, unknown> },
  ) {
    if (!trechos.length) throw new Error(`o arquivo '${arquivo}' não gerou trechos`)
    const dim = vetores[0]?.length ?? 0
    const { rows } = await this.pool.query(
      `select atttypmod as dim from pg_attribute where attrelid = 'rag.trechos'::regclass and attname = 'embedding'`,
    )
    if (dim && rows[0]?.dim !== dim) {
      throw new IndiceIncompativel(
        `O modelo gera ${dim} dimensões e a tabela foi criada com ${rows[0]?.dim}. Ajuste vector(N) em sql/0001_rag.sql e em sql/0002_permissoes.sql e recrie.`,
      )
    }
    const existente = await this.pool.query('select embedder from rag.colecoes where id = $1', [colecao])
    if (existente.rows[0] && existente.rows[0].embedder !== embedder) {
      throw new IndiceIncompativel(
        `A coleção '${colecao}' foi indexada com '${existente.rows[0].embedder}' e a gravação está usando '${embedder}'. Reindexe com o modelo novo.`,
      )
    }
    const meta = JSON.stringify(permissao.metadados ?? {})
    const cliente = await this.pool.connect()
    try {
      await cliente.query('begin')
      await cliente.query(
        `insert into rag.colecoes (id, embedder, dimensao) values ($1, $2, $3)
         on conflict (id) do update set embedder = excluded.embedder, dimensao = excluded.dimensao`,
        [colecao, embedder, dim],
      )
      await cliente.query('delete from rag.trechos where colecao = $1 and arquivo = $2', [colecao, arquivo])
      await cliente.query(
        `insert into rag.documentos (colecao, arquivo, empresa_id, area_id) values ($1, $2, $3, $4)
         on conflict (colecao, arquivo) do update set empresa_id = excluded.empresa_id, area_id = excluded.area_id`,
        [colecao, arquivo, permissao.empresaId, permissao.areaId],
      )
      for (const [i, t] of trechos.entries()) {
        await cliente.query(
          'insert into rag.trechos (colecao, arquivo, secao, texto, metadados, embedding) values ($1, $2, $3, $4, $5::jsonb, $6::vector)',
          [colecao, arquivo, t.secao, t.texto, meta, vetorSql(vetores[i]!)],
        )
      }
      await cliente.query('commit')
    } catch (erro) {
      await cliente.query('rollback')
      throw erro
    } finally {
      cliente.release()
    }
  }

  async gravar(colecao: string, embedder: string, trechos: Trecho[], vetores: Vetor[]) {
    const dim = vetores[0]?.length ?? 0
    const { rows } = await this.pool.query(
      `select atttypmod as dim from pg_attribute where attrelid = 'rag.trechos'::regclass and attname = 'embedding'`,
    )
    if (dim && rows[0]?.dim !== dim) {
      throw new IndiceIncompativel(
        `O modelo gera ${dim} dimensões e a tabela foi criada com ${rows[0]?.dim}. Ajuste vector(N) em sql/0001_rag.sql e recrie.`,
      )
    }
    const cliente = await this.pool.connect()
    try {
      await cliente.query('begin')
      await cliente.query('delete from rag.colecoes where id = $1', [colecao])
      await cliente.query('insert into rag.colecoes (id, embedder, dimensao) values ($1, $2, $3)', [colecao, embedder, dim])
      for (const [i, t] of trechos.entries()) {
        await cliente.query(
          'insert into rag.trechos (colecao, arquivo, secao, texto, embedding) values ($1, $2, $3, $4, $5::vector)',
          [colecao, t.arquivo, t.secao, t.texto, vetorSql(vetores[i]!)],
        )
      }
      await cliente.query('commit')
    } catch (erro) {
      await cliente.query('rollback')
      throw erro
    } finally {
      cliente.release()
    }
  }

  async buscar(colecao: string, embedder: string, pergunta: string, vetor: Vetor, k: number, usuarioId?: string | null) {
    if (usuarioId != null && !usuarioId.trim()) {
      throw new Error('usuarioId vazio. Passe o id autenticado ou, só para operação, omita o argumento.')
    }
    const { rows: c } = await this.pool.query('select embedder from rag.colecoes where id = $1', [colecao])
    conferir(colecao, c[0]?.embedder, embedder)
    const vetorTexto = vetorSql(vetor)
    const ler = async (sql: string, params: unknown[]) => {
      if (!usuarioId) {
        const { rows } = await this.pool.query(sql, params)
        return rows
      }
      // set_config no terceiro argumento true dura só esta transação.
      const cliente = await this.pool.connect()
      try {
        await cliente.query('begin')
        await cliente.query("select set_config('app.usuario_id', $1, true)", [usuarioId])
        const { rows } = await cliente.query(sql, params)
        await cliente.query('commit')
        return rows
      } catch (erro) {
        await cliente.query('rollback')
        throw erro
      } finally {
        cliente.release()
      }
    }
    const rows = usuarioId
      ? this.hibrida
        ? await ler('select arquivo, secao, texto, score from rag.buscar_hibrido_permitido($1, $2, $3::vector, $4)', [
            colecao,
            pergunta,
            vetorTexto,
            k,
          ])
        : await ler('select arquivo, secao, texto, similaridade as score from rag.buscar_permitido($1, $2::vector, $3)', [
            colecao,
            vetorTexto,
            k,
          ])
      : this.hibrida
        ? await ler('select arquivo, secao, texto, score from rag.buscar_hibrido($1, $2, $3::vector, $4)', [
            colecao,
            pergunta,
            vetorTexto,
            k,
          ])
        : await ler('select arquivo, secao, texto, similaridade as score from rag.buscar($1, $2::vector, $3)', [
            colecao,
            vetorTexto,
            k,
          ])
    return rows.map((r, i) => ({
      trecho: { id: `${r.arquivo}#${i}`, arquivo: r.arquivo, secao: r.secao, texto: r.texto },
      score: Number(r.score),
    }))
  }

  async fechar() {
    await this.pool.end()
  }
}

export function criarArmazenamento(env: Record<string, string | undefined> = process.env): Armazenamento {
  return env.DATABASE_URL
    ? new ArmazenamentoPostgres(env.DATABASE_URL, env.BUSCA_HIBRIDA !== 'nao')
    : new ArmazenamentoJson(env.INDICE_JSON ?? 'indice.json')
}
