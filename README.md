# Painel Farmer

Painel de demandas da carteira Farmer (base instalada) da Agrosys.

- **Site:** https://shirleyaliare.github.io/painel-farmer/ (GitHub Pages, publica sozinho a cada commit na `main`)
- **Banco:** Supabase, projeto `painel-farmer` (região São Paulo)

## Como está organizado

| Arquivo | O que é |
|---|---|
| `index.html` | O site inteiro (HTML, CSS e JS, sem framework) |
| `config.js` | Endereço e chave **pública** do Supabase (pode ficar no repositório) |
| `supabase/banco.sql` | Estrutura base: `membros`, `demandas`, `movimentos`, `escopo`, segurança por papel |
| `supabase/integracao.sql` | Integração com os extratores do sistema de chamados (`pg_net` + `pg_cron`), com os endereços como `COLE_URL_...` |
| `supabase/migrations/` | Mudanças no banco, uma por arquivo, aplicadas pelo GitHub Actions |
| `.github/workflows/migracoes.yml` | Aplica as migrações novas no Supabase, com aprovação manual |

Os endereços reais dos extratores (com as chaves de acesso) ficam **só no banco**, na tabela privada `integracao_fontes`. Nunca coloque chaves, senhas ou endereços com chave neste repositório: ele é público.

## Telas

- **Visão geral** (`#visao`): indicadores consolidados das duas carteiras, com filtros por GP, gerente de conta, consultor, cliente, etapa, risco e período; gargalos (projetos por etapa e tempo médio na etapa) e pontos de atenção (análise vencida, go-live vencido, sem atualização há mais de 7 dias, bloqueios).
- **Projetos – Shirley** (`#shirley`) e **Projetos – Rafael** (`#rafael`): Kanban com 11 etapas, arrastar e soltar (SortableJS), semáforo de criticidade clicável e filtros próprios de cada carteira. A carteira é definida pelo campo `gp` do projeto. Também há o modo Lista.
- Ficha do projeto (painel lateral): Resumo (todos os campos editáveis), Movimentos, Escopo, Chamados e Histórico (`demandas_hist`).

Campos do Kanban em `demandas`: `etapa`, `ordem`, `semaforo`, `pendencia`, `prox_resp`, `prox_analise`, `perc_conclusao`, `etapa_desde`, `concluido_em`. Go-live e consultor editados no painel não são sobrescritos pela integração (`golive_sistema` e `consultor_sistema` guardam o que veio do sistema).

## Atualização dos dados

- A cada 30 minutos, em dias úteis das 7h às 20h (Brasília), o Supabase busca os extratos de projetos, alocações, clientes, usuários e chamados (`integracao_disparar`) e, 5 minutos depois, aplica no painel (`integracao_processar` → `integracao_aplicar`).
- A regra de status do sistema fica numa função só: `public.status_do_sistema(status_projeto, status_proposta, data_encerramento)`.
- A importação manual do site usa a mesma regra: envia cada CSV para `importar_extrato` e depois chama `importar_aplicar` (só `admin` e `editor`).
- Os chamados não são apagados: cada leitura atualiza ou inclui (`visto_em` guarda a última vez que apareceram no extrato).
- Mudanças de `status`, `prazo`, `golive`, `horas_cons`, `gp` e `status_sistema` ficam em `demandas_hist`.
- Tudo o que acontece fica em `integracao_log`, que o site mostra na faixa de sincronização.

## Como criar uma migração nova

1. Crie um arquivo em `supabase/migrations/` com o nome `AAAAMMDDHHMMSS_descricao.sql` (a ordem é a do nome).
2. Escreva o SQL de forma reexecutável: `create ... if not exists`, `create or replace function`, `drop policy if exists` antes de `create policy`.
3. Toda tabela nova tem RLS: leitura com `public.meu_papel() is not null`, escrita com `public.meu_papel() in ('admin','editor')`.
4. Faça o commit na `main`. O workflow **Migrações do banco** começa e espera aprovação no ambiente `producao` (aba *Actions* do GitHub → abrir a execução → *Review deployments* → *Approve*).
5. O workflow aplica só os arquivos que ainda não estão na tabela `public.migracoes`, cada um numa transação.

### Configuração do workflow (uma vez só)

1. No Supabase: *Project Settings → Database → Reset database password* e guarde a senha.
2. No Supabase: botão *Connect* → *Session pooler* → copie o endereço `postgresql://...` e troque `[YOUR-PASSWORD]` pela senha.
3. No GitHub: *Settings → Environments → New environment* com o nome `producao`. Marque *Required reviewers* e escolha quem aprova.
4. No mesmo ambiente: *Add environment secret* com o nome `SUPABASE_DB_URL` e o endereço do passo 2.

## Papéis

- `admin`: tudo, inclusive *Equipe e acessos*.
- `editor`: altera demandas, movimentos, escopo e importa extratos.
- `leitor`: só visualiza.
