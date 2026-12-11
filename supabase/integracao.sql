-- Painel Farmer · integração automática com os extratores do sistema de chamados
-- O Supabase busca os extratos (CSV), lê os projetos e atualiza a tabela de demandas.
-- Rode depois do banco.sql. Os endereços dos extratores ficam numa tabela privada (troque os valores COLE_...).

create extension if not exists pg_net;
create extension if not exists pg_cron;

-- Endereços dos extratores (privado: o site não enxerga esta tabela)
create table if not exists public.integracao_fontes (
  nome              text primary key,
  url               text not null,
  ultimo_req        bigint,
  ultimo_processado bigint
);
-- Conteúdo lido de cada extrato (privado)
create table if not exists public.integracao_extrato (nome text not null, dados jsonb not null);
create index if not exists integracao_extrato_nome on public.integracao_extrato (nome);
-- GPs da carteira Farmer (usuário do sistema → nome no painel)
create table if not exists public.integracao_gp (usuario text primary key, nome text not null);
-- Gerentes de contas (usuário do sistema → nome no painel)
create table if not exists public.integracao_am (usuario text primary key, nome text not null);
-- Chamados de suporte dos clientes (visível para a equipe)
create table if not exists public.chamados (
  chamado      text primary key,
  cliente_id   text,
  cliente      text,
  titulo       text,
  data_abre    date,
  situacao     text,
  com_quem     text,        -- Agrosys | Cliente | Encerrado
  detalhe      text,
  area         text,
  responsavel  text,
  data_prev    date,
  data_ult_ret date,
  data_enc     date,
  hrs_orc      numeric,
  hrs_efe      numeric
);
create index if not exists chamados_cliente on public.chamados (cliente_id);
alter table public.chamados enable row level security;
drop policy if exists ler on public.chamados;
create policy ler on public.chamados for select using (public.meu_papel() is not null);
grant select on public.chamados to authenticated;
alter table public.demandas add column if not exists cliente_id text;

-- Histórico das sincronizações (visível para a equipe)
create table if not exists public.integracao_log (id bigserial primary key, quando timestamptz not null default now(), mensagem text not null);

alter table public.integracao_fontes  enable row level security;
alter table public.integracao_extrato enable row level security;
alter table public.integracao_gp      enable row level security;
alter table public.integracao_am      enable row level security;
alter table public.integracao_log     enable row level security;
drop policy if exists ler on public.integracao_log;
create policy ler on public.integracao_log for select using (public.meu_papel() is not null);
grant select on public.integracao_log to authenticated;

insert into public.integracao_gp values ('shirleys','Shirley'), ('rafaels','Rafael') on conflict (usuario) do update set nome = excluded.nome;
insert into public.integracao_am values ('srocha','Sara'), ('leonardor','Leonardo'), ('atavares','Adriano'), ('andresa','Andresa'), ('diego.lazzari','Diego')
  on conflict (usuario) do update set nome = excluded.nome;

-- {INICIO_MES} no endereço vira o 1º dia do mês atual; {HA_90_DIAS} vira a data de 90 dias atrás (dd/mm/aaaa)
insert into public.integracao_fontes (nome, url) values
  ('projetos',  'COLE_URL_PROJETOS'),
  ('alocacoes', 'COLE_URL_ALOCACOES'),
  ('clientes',  'COLE_URL_CLIENTES'),
  ('usuarios',  'COLE_URL_USUARIOS'),
  ('chamados',  'COLE_URL_CHAMADOS')
on conflict (nome) do update set url = excluded.url;

-- Conversões
create or replace function public.hr(t text) returns numeric language sql immutable as $$
  select case when coalesce(t,'') ~ '^\d+(:\d+)?$'
              then round(split_part(t,':',1)::numeric + coalesce(nullif(split_part(t,':',2),''),'0')::numeric / 60, 1)
              else 0 end
$$;
create or replace function public.dt(t text) returns date language sql immutable as $$
  select case when coalesce(t,'') ~ '^\d{2}/\d{2}/\d{4}$' then to_date(t, 'DD/MM/YYYY') end
$$;

-- O sistema envia os arquivos em Windows-1252 (acentos): converte para UTF-8
create or replace function public.texto_utf8(t text) returns text language plpgsql immutable as $$
begin
  return convert_from(textsend(t), 'UTF8');
exception when others then
  begin
    return convert_from(textsend(t), 'WIN1252');
  exception when others then
    return convert_from(textsend(t), 'LATIN1');
  end;
end $$;

-- CSV separado por ; → uma linha jsonb por registro
create or replace function public.csv_para_jsonb(conteudo text) returns setof jsonb language plpgsql as $$
declare linhas text[]; cab text[]; c text[]; i int;
begin
  linhas := string_to_array(replace(public.texto_utf8(conteudo), E'\r', ''), E'\n');
  if coalesce(array_length(linhas, 1), 0) < 2 then return; end if;
  cab := string_to_array(linhas[1], ';');
  for i in 2..array_length(linhas, 1) loop
    if position(';' in linhas[i]) = 0 then continue; end if;
    c := string_to_array(linhas[i], ';');
    return next (select jsonb_object_agg(trim(h), trim(coalesce(c[n], '')))
                 from unnest(cab) with ordinality as x(h, n) where trim(h) <> '');
  end loop;
end $$;

-- 1) Pede os extratos ao sistema (a resposta chega em segundo plano)
create or replace function public.integracao_disparar() returns void
language plpgsql security definer set search_path = public, extensions as $$
declare f record;
begin
  for f in select * from public.integracao_fontes where url not like 'COLE_%' loop
    update public.integracao_fontes
       set ultimo_req = net.http_get(replace(replace(f.url, '{INICIO_MES}', to_char(date_trunc('month', now()), 'DD/MM/YYYY')), '{HA_90_DIAS}', to_char(now() - interval '90 days', 'DD/MM/YYYY')),
                                     timeout_milliseconds := 120000)
     where nome = f.nome;
  end loop;
end $$;

-- 2) Lê as respostas que chegaram e atualiza o painel
create or replace function public.integracao_processar() returns text
language plpgsql security definer set search_path = public, extensions as $$
declare f record; r record; lidos text := ''; novos int := 0; atual int := 0; msg text;
begin
  for f in select * from public.integracao_fontes where ultimo_req is not null and ultimo_req is distinct from ultimo_processado loop
    select status_code, content, error_msg, timed_out into r from net._http_response where id = f.ultimo_req;
    if not found then continue; end if;  -- ainda aguardando o sistema
    if r.status_code = 200 and position(';' in coalesce(r.content, '')) > 0 then
      delete from public.integracao_extrato where nome = f.nome;
      insert into public.integracao_extrato (nome, dados) select f.nome, j from public.csv_para_jsonb(r.content) j;
      lidos := lidos || f.nome || ' ';
    else
      insert into public.integracao_log (mensagem)
      values (format('Falha ao ler %s: %s %s', f.nome, coalesce(r.status_code::text, 'sem resposta'), coalesce(r.error_msg, '')));
    end if;
    update public.integracao_fontes set ultimo_processado = f.ultimo_req where nome = f.nome;
  end loop;

  if lidos = '' then return 'Nada novo para processar'; end if;

  -- Chamados: situação e com quem está
  if position('chamados' in lidos) > 0 then
    delete from public.chamados;
    insert into public.chamados (chamado, cliente_id, cliente, titulo, data_abre, situacao, com_quem, detalhe, area, responsavel, data_prev, data_ult_ret, data_enc, hrs_orc, hrs_efe)
    select d->>'chamado', d->>'id_cliente', d->>'logomarca', d->>'titulo', public.dt(left(d->>'data_abre', 10)),
           case when d->>'tipo' = '1' then 'Encerrado'
                when coalesce(d->>'data_enc_agro', '') <> '' then 'Respondido pela Agrosys, aguardando validação do cliente'
                when d->>'sta_ativ' = 'Para Aprovar' then 'Orçamento aguardando aprovação do cliente'
                when d->>'sta_ativ' = 'Em Execução' then 'Em desenvolvimento'
                when d->>'sta_ativ' = 'Aguardando' then 'Na fila de desenvolvimento'
                when d->>'sta_ativ' = 'Concluído' then 'Desenvolvimento concluído, em liberação'
                else 'Em atendimento pelo suporte' end,
           case when d->>'tipo' = '1' then 'Encerrado'
                when coalesce(d->>'data_enc_agro', '') <> '' or d->>'sta_ativ' = 'Para Aprovar' then 'Cliente'
                else 'Agrosys' end,
           nullif(concat_ws(' · ',
                  case when d->>'chat_cli_pend' = '1' then 'mensagem do cliente sem resposta' end,
                  case when d->>'chat_int_pend' = '1' then 'mensagem interna pendente' end), ''),
           nullif(d->>'area_atend', ''), nullif(coalesce(nullif(d->>'user_suporte', ''), d->>'consultor'), ''),
           public.dt(left(d->>'data_prev', 10)),
           nullif(public.dt(left(d->>'data_ult_ret', 10)), date '2000-01-01'),
           coalesce(public.dt(left(d->>'data_enc_cli', 10)), case when d->>'tipo' = '1' then public.dt(left(d->>'data_enc_agro', 10)) end),
           public.hr(d->>'hrs_orc'), public.hr(d->>'hrs_efe')
      from (select dados d from public.integracao_extrato where nome = 'chamados') x
     where coalesce(d->>'chamado', '') <> ''
    on conflict (chamado) do nothing;
  end if;

  if position('projetos' in lidos) = 0 and position('alocacoes' in lidos) = 0 then
    msg := format('Chamados atualizados (extratos lidos: %s)', trim(lidos));
    insert into public.integracao_log (mensagem) values (msg);
    return msg;
  end if;
  if not exists (select 1 from public.integracao_extrato where nome = 'projetos') then return 'Aguardando o extrato de projetos'; end if;

  drop table if exists pg_temp._cand;
  create temp table _cand as
  with gpu as (select usuario, nome from public.integracao_gp),
  alo as (select dados d from public.integracao_extrato where nome = 'alocacoes' and coalesce(dados->>'id_projeto', '0') <> '0'),
  gpalo as (select distinct on (a.d->>'id_projeto') a.d->>'id_projeto' id, g.nome
            from alo a join gpu g on g.usuario in (a.d->>'usuario_inclusao', a.d->>'usuario_aprovador')),
  cons as (select a.d->>'id_projeto' id,
                  string_agg(distinct coalesce(nullif(u.dados->>'apelido', ''), nullif(u.dados->>'nome', ''), a.d->>'usuario'), ', ') nomes
           from alo a
           left join public.integracao_extrato u on u.nome = 'usuarios' and u.dados->>'usuario' = a.d->>'usuario'
           where a.d->>'usuario' not in (select usuario from gpu)
           group by 1),
  cli as (select dados->>'id_cliente' id, dados->>'descricao' descricao, dados->>'conta' conta
          from public.integracao_extrato where nome = 'clientes'),
  p as (select dados d, coalesce(dados->>'status_projeto', '') || ' ' || coalesce(dados->>'status_proposta', '') st
        from public.integracao_extrato where nome = 'projetos')
  select p.d->>'id_projeto' codigo,
         p.d->>'id_cliente' cliente_id,
         coalesce(g1.nome, ga.nome) gp,
         coalesce(nullif(cl.descricao, ''), p.d->>'logomarca', 'Cliente ' || (p.d->>'id_cliente')) cliente,
         (p.d->>'id_projeto') || ' · ' || (p.d->>'descricao_projeto') proposta,
         coalesce(public.dt(p.d->>'data_aprovacao_proposta'), public.dt(p.d->>'data_inclusao_proposta')) entrada,
         coalesce(public.dt(p.d->>'data_previsao_implantacao'), public.dt(p.d->>'data_golive')) prazo,
         case when public.dt(p.d->>'data_encerramento') is not null or p.st ~* 'encerrad|conclu' then 'Concluída'
              when p.st ~* 'especifica' then 'Análise de desenvolvimento'
              when p.st ~* 'projeto aprovado|aberto|andamento' then 'Em execução'
              else 'Recebida' end status,
         am.nome gerente,
         nullif(p.d->>'bancada', '') bancada,
         (public.hr(p.d->>'horas_estimadas_produto') > 0 or public.dt(p.d->>'data_entrega_produto') is not null) dev,
         public.dt(p.d->>'data_entrega_produto') prazo_produto,
         cs.nomes consultor,
         public.hr(p.d->>'horas_comercializadas') horas_est,
         greatest(public.hr(p.d->>'horas_executadas'),
                  (select coalesce(sum(public.hr(value)), 0) from jsonb_each_text(p.d) where key like 'horas\_executadas\_%')) horas_cons,
         nullif(concat_ws(' / ', nullif(p.d->>'status_projeto', ''), nullif(p.d->>'status_proposta', '')), '') status_sistema,
         public.dt(p.d->>'data_golive') golive
  from p
  left join gpu g1 on g1.usuario = p.d->>'id_usuario_lidimp'
  left join gpalo ga on ga.id = p.d->>'id_projeto'
  left join cli cl on cl.id = p.d->>'id_cliente'
  left join public.integracao_am am on am.usuario = cl.conta
  left join cons cs on cs.id = p.d->>'id_projeto'
  where upper(coalesce(p.d->>'origem_venda', '')) <> 'HUNTER'
    and coalesce(g1.nome, ga.nome) is not null
    and not (coalesce(p.d->>'status_proposta', '') ~* 'rejeitad|inativ|descart' and coalesce(p.d->>'status_projeto', '') = '');

  -- Projetos que já estão no painel: atualiza só o que vem do sistema (status e prazo da GP são mantidos)
  update public.demandas t set
         horas_est = c.horas_est, horas_cons = c.horas_cons, status_sistema = c.status_sistema,
         golive = c.golive, prazo_produto = c.prazo_produto, bancada = coalesce(c.bancada, t.bancada),
         consultor = coalesce(c.consultor, t.consultor), consultoria = t.consultoria or c.consultor is not null,
         status = case when c.status = 'Concluída' then 'Concluída' else t.status end,
         cliente_id = c.cliente_id,
         sincronizado_em = now()
    from _cand c where t.codigo = c.codigo;
  get diagnostics atual = row_count;

  -- Projetos novos (em aberto) entram no painel
  insert into public.demandas (codigo, cliente_id, cliente, proposta, entrada, prazo, status, gp, gerente, bancada, dev, prazo_produto,
                               consultoria, consultor, horas_est, horas_cons, status_sistema, golive, sincronizado_em, atualizado_em, atualizado_por)
  select codigo, cliente_id, cliente, proposta, entrada, prazo, status, gp, gerente, bancada, dev, prazo_produto,
         consultor is not null, consultor, horas_est, horas_cons, status_sistema, golive, now(), now(), 'Integração automática'
    from _cand c
   where c.status <> 'Concluída' and not exists (select 1 from public.demandas t where t.codigo = c.codigo);
  get diagnostics novos = row_count;

  msg := format('Sincronização concluída: %s projetos novos, %s atualizados (extratos lidos: %s)', novos, atual, trim(lidos));
  insert into public.integracao_log (mensagem) values (msg);
  delete from public.integracao_log where quando < now() - interval '30 days';
  return msg;
end $$;

revoke all on function public.integracao_disparar() from public, anon, authenticated;
revoke all on function public.integracao_processar() from public, anon, authenticated;

-- Agenda: busca a cada 30 min em dias úteis, das 7h às 20h (Brasília = UTC-3); processa a cada 5 min
select cron.schedule('painel-buscar-extratos',    '*/30 10-23 * * 1-5', 'select public.integracao_disparar()');
select cron.schedule('painel-processar-extratos', '*/5 * * * *',        'select public.integracao_processar()');

-- Primeira busca agora
select public.integracao_disparar();
