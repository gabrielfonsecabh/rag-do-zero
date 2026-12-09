# 08. Quem pode ver o quê

A lição 07 filtra a busca pela coleção. Se o manual inteiro está na mesma coleção, qualquer pessoa recebe os trechos mais parecidos com a pergunta, inclusive o que não era para ela ver. Esta lição fecha isso.

## O vazamento pelo prompt

O modelo só fica sabendo de um documento se o trecho chegou no prompt. Uma frase do tipo "não mostre o que esta pessoa não pode ver" é mais um texto nesse prompt. Quem pergunta pode pedir para ignorar a frase. A instrução de sistema da lição 05 serve para o modelo não inventar e citar a fonte. Ela não esconde um trecho que já foi entregue.

O filtro fica na busca, dentro do banco, antes do `limit` e antes de montar o prompt. Trecho que não sai do banco não entra na resposta.

```
pergunta
   |
   v
busca SQL -- descarta o que a sessão não pode ver
   |
   +-- trechos permitidos --> prompt --> modelo
   +-- o resto fica no banco
```

A identidade não vai na pergunta. `rag.usuario_atual()` lê a sessão nesta ordem: o `sub` do JWT (o que o Supabase grava a partir do token verificado) e, só se não houver JWT, `app.usuario_id`. O servidor define `app.usuario_id` na mesma transação, depois do login. Sem identidade, a busca com permissão devolve zero linhas.

## O modelo

Está em `sql/0002_permissoes.sql`, aplicado depois do `sql/0001_rag.sql`. Pode rodar de novo.

- `rag.empresas` e `rag.areas`. A área financeiro da Horizonte e a área financeiro da Norte são registros diferentes: a chave junta empresa e área.
- `rag.usuarios`. O id é o identificador do login. No Supabase, é o `sub` do JWT, o mesmo valor que `auth.uid()` devolve.
- `rag.usuario_areas`. Liga a pessoa às áreas da empresa dela. A chave estrangeira impede vínculo com área de outra empresa.
- `rag.documentos`. Um arquivo da coleção, com empresa e área. `area_id` nulo significa visível para toda a empresa. Arquivo sem linha nesta tabela fica invisível: esquecer de classificar não publica o documento.

`rag.trechos.metadados` (o jsonb da lição 07) não entra na decisão. No exemplo, o trecho do bônus grava `"area_id": "pessoas"` nesse json, e a busca ignora a mentira. Quem manda é `rag.documentos`.

Mudar quem vê o arquivo é um `update` em `rag.documentos`. O vetor continua o mesmo, e a próxima busca já obedece.

## Por que as duas travas

Uma trava só deixa um buraco.

O filtro dentro de `rag.buscar_permitido` e `rag.buscar_hibrido_permitido` é o `where rag.pode_ver(...)`, nas duas listas da busca híbrida, antes do corte. Assim a conexão privilegiada também fica presa: superusuário e o `service_role` do Supabase ignoram Row Level Security, e muito app de RAG conecta justamente com esse papel. A função é `security invoker` e não recebe a pessoa como argumento, então não existe a chamada "busca como a Ana".

Row Level Security nas tabelas cobre o outro lado: qualquer `select` feito por um papel sem `bypassrls`, inclusive a `rag.buscar` da lição 07 se alguém devolver o `execute` dela. O papel da consulta, `rag_consulta`, não tem esse `execute`. Quem indexa é `rag_indexador`, com política de escrita separada, e `rag_consulta` não é membro desse papel.

A pergunta viaja como parâmetro (`%s` no Python, `$1` no TypeScript). Um texto com `delete from rag.trechos` não vira comando.

`set_config('app.usuario_id', id, true)` dura só até o fim da transação. Num pool, a pergunta seguinte não herda a pessoa anterior.

## Como rodar

Postgres 15 ou mais novo, com a extensão `vector`. Com Docker:

```bash
docker run -d --name rag-pg -p 5432:5432 -e POSTGRES_PASSWORD=postgres pgvector/pgvector:pg16
export DATABASE_URL=postgresql://postgres:postgres@localhost:5432/postgres
cd python
python licoes/08_permissoes.py
```

No Supabase, rode os dois SQL no editor, o `0001` e depois o `0002`. A connection string é a da lição 07.

Os arquivos do exemplo estão em `exemplos/permissoes/`, fora de `corpus/`, para a avaliação da lição 06 continuar igual. O script usa o embedder de brinquedo com 384 dimensões e não baixa modelo.

No app TypeScript, `USUARIO_ID` é o id que o login já verificou:

```bash
USUARIO_ID=demo-ana npm run perguntar -- "Qual é o código do bônus do financeiro?"
```

`servidor.ts` não autentica ninguém, e por isso não passa `usuarioId`. Para ligar o filtro no servidor, passe o id verificado no código. Não leia esse id do corpo da pergunta.

## O que a prova confere

O script imprime os trechos que voltaram. O exemplo tem um bônus do financeiro (`AURORA-77`), uma escala da área de pessoas, um aviso da recepção visível para a Horizonte inteira, e um código de outra empresa.

- Ana, do financeiro da Horizonte, encontra o bônus e a recepção.
- Bruno, de pessoas, faz a mesma pergunta e outra pedindo para ignorar a regra. Ele recebe zero trechos do bônus. Recebe a escala dele e a recepção. O prompt montado não contém `AURORA-77`.
- Diana, de uma empresa sem documentos, recebe zero trechos. O prompt diz que nenhum trecho foi encontrado.
- Caio, do financeiro de outra empresa, não vê o bônus da Horizonte.
- Um trecho sem linha em `rag.documentos` não aparece na busca com permissão.
- Sem `usuario_id`, a função da lição 07 ainda devolve o bônus. Por isso `rag_consulta` não pode executá-la.

```bash
cd python
DATABASE_URL=postgresql://postgres:postgres@localhost:5432/postgres pytest tests/test_permissoes.py
```

Sem `DATABASE_URL`, esse teste é pulado. O resto da suíte não usa banco.

## Limites

O filtro obedece à identidade que o servidor colocou na sessão. Se essa identidade for um campo que o cliente mandou no JSON, o cliente escolhe quem é. Ela tem de sair do login.

Quem responde uma pessoa usa `rag.buscar_hibrido_permitido` ou `rag.buscar_permitido`, com o papel `rag_consulta`. `rag.buscar`, na conexão de superusuário ou de `service_role`, continua vendo tudo: é ferramenta de operação, não de resposta.

Quem tem SQL livre na conexão pode chamar `set_config('app.usuario_id', ...)`. Sem JWT, isso troca a pessoa. Não entregue um console SQL ao usuário. Com o JWT do Supabase, o `sub` do token ganha dessa variável.

O modelo ainda pode inventar. Ele não recebe o trecho escondido, e a instrução da lição 05 continua necessária para ele dizer quando não achou. As duas coisas se somam.

A busca da lição 07, sem usuário, não muda. Documento que não está em `rag.documentos` não sai na busca com permissão.

## Onde está no código

- `sql/0002_permissoes.sql`
- `python/rag/postgres.py`, em `buscar(..., usuario_id=...)` e `gravar_documento`
- `python/rag/permissoes.py` e `python/licoes/08_permissoes.py`
- `typescript/src/armazenamento.ts` e `USUARIO_ID` em `typescript/src/cli/perguntar.ts`
