-- 0002: permissão por empresa e área (lição 08).
--
-- Rode sql/0001_rag.sql antes. Pode rodar este arquivo de novo sem erro.
--
-- Quem pode ver um documento não mora no prompt nem em rag.trechos.metadados.
-- Mora em rag.documentos: a empresa e, se houver, a área. Área nula significa
-- visível para toda a empresa. Arquivo sem linha em rag.documentos fica
-- invisível para a busca com permissão.
--
-- Há duas travas, e as duas leem rag.usuario_atual():
--   1. o WHERE de rag.buscar_permitido e rag.buscar_hibrido_permitido, que
--      vale mesmo para um papel que ignora RLS (superuser, service_role);
--   2. Row Level Security nas tabelas, que vale para qualquer SELECT feito
--      por um papel sem bypassrls, inclusive rag.buscar da lição 07.
--
-- A identidade é a sessão, nunca um argumento da função. No Supabase, o sub
-- do JWT (request.jwt.claim.sub) ganha de app.usuario_id. Sem JWT, o servidor
-- define app.usuario_id na mesma transação, depois do login. Sem identidade,
-- a busca com permissão devolve zero linhas.

create extension if not exists vector;

create schema if not exists rag;

do $do$
begin
  if to_regclass('rag.trechos') is null or to_regclass('rag.colecoes') is null then
    raise exception 'Rode sql/0001_rag.sql antes de sql/0002_permissoes.sql';
  end if;
end
$do$;

do $do$
begin
  if not exists (select 1 from pg_roles where rolname = 'rag_consulta') then
    create role rag_consulta nologin nobypassrls;
  end if;
  if not exists (select 1 from pg_roles where rolname = 'rag_indexador') then
    create role rag_indexador nologin nobypassrls;
  end if;
end
$do$;

alter role rag_consulta nologin nobypassrls;
alter role rag_indexador nologin nobypassrls;

create table if not exists rag.empresas (
  id    text primary key,
  nome  text not null,
  constraint empresas_id_nao_vazio check (id <> '')
);

create table if not exists rag.areas (
  empresa_id  text not null references rag.empresas (id) on delete cascade,
  id          text not null,
  nome        text not null,
  primary key (empresa_id, id),
  constraint areas_id_nao_vazio check (id <> '')
);

create table if not exists rag.usuarios (
  id          text primary key,
  empresa_id  text not null references rag.empresas (id),
  nome        text not null,
  unique (id, empresa_id),
  constraint usuarios_id_nao_vazio check (id <> '')
);

create table if not exists rag.usuario_areas (
  usuario_id  text not null,
  empresa_id  text not null,
  area_id     text not null,
  primary key (usuario_id, empresa_id, area_id),
  foreign key (usuario_id, empresa_id) references rag.usuarios (id, empresa_id) on delete cascade,
  foreign key (empresa_id, area_id) references rag.areas (empresa_id, id) on delete cascade
);

-- Catálogo da permissão. A busca com permissão só devolve trecho cujo arquivo
-- está aqui. area_id nulo: toda a empresa. A coluna metadados do trecho não
-- entra nessa decisão.
create table if not exists rag.documentos (
  colecao     text not null references rag.colecoes (id) on delete cascade,
  arquivo     text not null,
  empresa_id  text not null references rag.empresas (id),
  area_id     text,
  primary key (colecao, arquivo),
  foreign key (empresa_id, area_id) references rag.areas (empresa_id, id),
  constraint documentos_arquivo_nao_vazio check (arquivo <> '')
);

-- A PK de usuarios começa por id, então não serve para o cascade de empresas.
create index if not exists usuarios_empresa_idx on rag.usuarios (empresa_id);
-- Cascade ao apagar uma área, e o filtro por empresa + área.
create index if not exists usuario_areas_area_idx on rag.usuario_areas (empresa_id, area_id);
create index if not exists documentos_empresa_area_idx on rag.documentos (empresa_id, area_id);
create index if not exists trechos_colecao_arquivo_idx on rag.trechos (colecao, arquivo);

-- Identidade de quem está perguntando. O JWT do Supabase, quando existe,
-- ganha da variável que o servidor define. Os dois são da sessão: a pergunta
-- não chega aqui.
create or replace function rag.usuario_atual()
returns text
language sql
stable
security invoker
set search_path = ''
as $$
  select coalesce(
    nullif(pg_catalog.current_setting('request.jwt.claim.sub', true), ''),
    (nullif(pg_catalog.current_setting('request.jwt.claims', true), ''))::pg_catalog.json ->> 'sub',
    nullif(pg_catalog.current_setting('app.usuario_id', true), '')
  );
$$;

-- True só se o usuário da sessão é da empresa e, quando o documento tem área,
-- está vinculado a ela. Sem usuário, ou usuário desconhecido, devolve false.
create or replace function rag.pode_ver(p_empresa text, p_area text)
returns boolean
language sql
stable
security invoker
set search_path = ''
as $$
  select exists (
    select 1
      from rag.usuarios u
     where u.id = (select rag.usuario_atual())
       and u.empresa_id = p_empresa
       and (
         p_area is null
         or exists (
           select 1
             from rag.usuario_areas ua
            where ua.usuario_id = u.id
              and ua.empresa_id = p_empresa
              and ua.area_id = p_area
         )
       )
  );
$$;

-- Busca semântica já filtrada. O filtro entra antes do limit: um trecho
-- proibido não ocupa vaga de um trecho permitido.
create or replace function rag.buscar_permitido(
  p_colecao   text,
  p_embedding vector(384),
  p_k         int default 4
)
returns table (id bigint, arquivo text, secao text, texto text, similaridade float)
language sql
stable
security invoker
set search_path = public, extensions
as $$
  select t.id, t.arquivo, t.secao, t.texto, 1 - (t.embedding <=> p_embedding)
    from rag.trechos t
    join rag.documentos d on d.colecao = t.colecao and d.arquivo = t.arquivo
   where t.colecao = p_colecao
     and rag.pode_ver(d.empresa_id, d.area_id)
   order by t.embedding <=> p_embedding
   limit p_k;
$$;

-- Igual a rag.buscar_hibrido, com o mesmo filtro nas duas listas (semântica
-- e palavra-chave) antes de cortar os candidatos.
create or replace function rag.buscar_hibrido_permitido(
  p_colecao   text,
  p_texto     text,
  p_embedding vector(384),
  p_k         int default 4,
  p_rrf_k     int default 60
)
returns table (id bigint, arquivo text, secao text, texto text, score float)
language sql
stable
security invoker
set search_path = public, extensions
as $$
  with permitidos as (
    select t.id, t.arquivo, t.secao, t.texto, t.embedding, t.fts
      from rag.trechos t
      join rag.documentos d on d.colecao = t.colecao and d.arquivo = t.arquivo
     where t.colecao = p_colecao
       and rag.pode_ver(d.empresa_id, d.area_id)
  ),
  semantica as (
    select p.id, p.arquivo, p.secao, p.texto,
           row_number() over (order by p.embedding <=> p_embedding) as pos
      from permitidos p
     order by p.embedding <=> p_embedding
     limit p_k * 4
  ),
  consulta as (
    select websearch_to_tsquery('portuguese', p_texto) as q
  ),
  lexica as (
    select p.id, p.arquivo, p.secao, p.texto,
           row_number() over (order by ts_rank_cd(p.fts, c.q) desc) as pos
      from permitidos p, consulta c
     where p.fts @@ c.q
     order by ts_rank_cd(p.fts, c.q) desc
     limit p_k * 4
  )
  select coalesce(s.id, l.id),
         coalesce(s.arquivo, l.arquivo),
         coalesce(s.secao, l.secao),
         coalesce(s.texto, l.texto),
         coalesce(1.0 / (p_rrf_k + s.pos), 0) + coalesce(1.0 / (p_rrf_k + l.pos), 0) as score
    from semantica s
    full outer join lexica l on l.id = s.id
   order by score desc
   limit p_k;
$$;

-- RLS: qualquer SELECT de um papel sem bypass passa por aqui. As funções de
-- busca continuam security invoker, então o RLS também vale dentro delas.
alter table rag.empresas enable row level security;
alter table rag.empresas force row level security;
alter table rag.areas enable row level security;
alter table rag.areas force row level security;
alter table rag.usuarios enable row level security;
alter table rag.usuarios force row level security;
alter table rag.usuario_areas enable row level security;
alter table rag.usuario_areas force row level security;
alter table rag.documentos enable row level security;
alter table rag.documentos force row level security;
alter table rag.trechos enable row level security;
alter table rag.trechos force row level security;

drop policy if exists empresas_select_da_propria on rag.empresas;
create policy empresas_select_da_propria on rag.empresas
  for select
  using (
    id = (
      select u.empresa_id
        from rag.usuarios u
       where u.id = (select rag.usuario_atual())
    )
  );

drop policy if exists areas_select_da_propria on rag.areas;
create policy areas_select_da_propria on rag.areas
  for select
  using (
    empresa_id = (
      select u.empresa_id
        from rag.usuarios u
       where u.id = (select rag.usuario_atual())
    )
  );

drop policy if exists usuarios_select_de_si on rag.usuarios;
create policy usuarios_select_de_si on rag.usuarios
  for select
  using (id = (select rag.usuario_atual()));

drop policy if exists usuario_areas_select_de_si on rag.usuario_areas;
create policy usuario_areas_select_de_si on rag.usuario_areas
  for select
  using (usuario_id = (select rag.usuario_atual()));

drop policy if exists documentos_select_permitido on rag.documentos;
create policy documentos_select_permitido on rag.documentos
  for select
  using (rag.pode_ver(empresa_id, area_id));

drop policy if exists trechos_select_permitido on rag.trechos;
create policy trechos_select_permitido on rag.trechos
  for select
  using (
    exists (
      select 1
        from rag.documentos d
       where d.colecao = trechos.colecao
         and d.arquivo = trechos.arquivo
         and rag.pode_ver(d.empresa_id, d.area_id)
    )
  );

-- O job que indexa não é o papel que responde. using (true) aqui não alcança
-- rag_consulta: a política só vale para quem é membro de rag_indexador.
drop policy if exists empresas_indexador on rag.empresas;
create policy empresas_indexador on rag.empresas
  for all to rag_indexador
  using (true) with check (true);

drop policy if exists areas_indexador on rag.areas;
create policy areas_indexador on rag.areas
  for all to rag_indexador
  using (true) with check (true);

drop policy if exists usuarios_indexador on rag.usuarios;
create policy usuarios_indexador on rag.usuarios
  for all to rag_indexador
  using (true) with check (true);

drop policy if exists usuario_areas_indexador on rag.usuario_areas;
create policy usuario_areas_indexador on rag.usuario_areas
  for all to rag_indexador
  using (true) with check (true);

drop policy if exists documentos_indexador on rag.documentos;
create policy documentos_indexador on rag.documentos
  for all to rag_indexador
  using (true) with check (true);

drop policy if exists trechos_indexador on rag.trechos;
create policy trechos_indexador on rag.trechos
  for all to rag_indexador
  using (true) with check (true);

grant usage on schema rag to rag_consulta, rag_indexador;

grant select on
  rag.empresas,
  rag.areas,
  rag.usuarios,
  rag.usuario_areas,
  rag.documentos,
  rag.trechos,
  rag.colecoes
to rag_consulta;

grant select, insert, update, delete on
  rag.empresas,
  rag.areas,
  rag.usuarios,
  rag.usuario_areas,
  rag.documentos,
  rag.trechos,
  rag.colecoes
to rag_indexador;

grant usage, select on all sequences in schema rag to rag_indexador;

-- rag.buscar e rag.buscar_hibrido (lição 07) não filtram por pessoa. Quem
-- responde uma pergunta não pode chamá-las. O dono do banco continua podendo:
-- é o caminho de operação, não o caminho do usuário.
do $do$
declare
  funcao record;
  papel text;
begin
  for funcao in
    select p.oid::regprocedure as nome
      from pg_proc p
      join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'rag'
       and p.proname in ('buscar', 'buscar_hibrido')
  loop
    -- PUBLIC não aparece em pg_roles. Sem este revoke, todo papel executa a busca sem filtro.
    execute format('revoke all on function %s from public', funcao.nome);
    foreach papel in array array['anon', 'authenticated', 'service_role', 'rag_consulta']
    loop
      if exists (select 1 from pg_roles where rolname = papel) then
        execute format('revoke all on function %s from %I', funcao.nome, papel);
      end if;
    end loop;
  end loop;

  for funcao in
    select p.oid::regprocedure as nome
      from pg_proc p
      join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'rag'
       and p.proname in (
         'usuario_atual',
         'pode_ver',
         'buscar_permitido',
         'buscar_hibrido_permitido'
       )
  loop
    execute format('revoke all on function %s from public', funcao.nome);
    foreach papel in array array['anon', 'service_role']
    loop
      if exists (select 1 from pg_roles where rolname = papel) then
        execute format('revoke all on function %s from %I', funcao.nome, papel);
      end if;
    end loop;
    foreach papel in array array['rag_consulta', 'authenticated']
    loop
      if exists (select 1 from pg_roles where rolname = papel) then
        execute format('grant execute on function %s to %I', funcao.nome, papel);
      end if;
    end loop;
  end loop;
end
$do$;

do $do$
begin
  if exists (select 1 from pg_roles where rolname = 'authenticated') then
    grant usage on schema rag to authenticated;
    grant select on
      rag.empresas,
      rag.areas,
      rag.usuarios,
      rag.usuario_areas,
      rag.documentos,
      rag.trechos,
      rag.colecoes
    to authenticated;
  end if;
end
$do$;
