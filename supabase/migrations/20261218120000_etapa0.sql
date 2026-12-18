-- Etapa 0 · correções técnicas (0.1, 0.3, 0.4 e 0.5)
-- Reexecutável: pode rodar mais de uma vez sem problema.

-- Controle das migrações aplicadas (usado pelo GitHub Actions)
create table if not exists public.migracoes (nome text primary key, aplicada_em timestamptz not null default now());
alter table public.migracoes enable row level security;

-- 0.1 · Desliga as migrações automáticas lidas do GitHub
do $$ begin perform cron.unschedule('painel-auto-atualizar-buscar');  exception when others then null; end $$;
do $$ begin perform cron.unschedule('painel-auto-atualizar-aplicar'); exception when others then null; end $$;
drop function if exists public.migracao_buscar();
drop function if exists public.migracao_aplicar();
drop table if exists public.migracao_req;

-- 0.3 · Regra de status do sistema num lugar só
create or replace function public.status_do_sistema(status_projeto text, status_proposta text, data_encerramento text)
returns text language sql immutable as $$
  select case
    when public.dt(data_encerramento) is not null
      or (coalesce(status_projeto, '') || ' ' || coalesce(status_proposta, '')) ~* 'encerrad|conclu' then 'Concluída'
    when (coalesce(status_projeto, '') || ' ' || coalesce(status_proposta, '')) ~* 'especifica' then 'Análise de desenvolvimento'
    when (coalesce(status_projeto, '') || ' ' || coalesce(status_proposta, '')) ~* 'projeto aprovado|aberto|andamento' then 'Em execução'
    else 'Recebida' end
$$;

-- 0.4 · Chamados guardam histórico (não são mais apagados a cada leitura)
alter table public.chamados add column if not exists visto_em timestamptz;

-- 0.5 · Histórico de mudanças das demandas
create table if not exists public.demandas_hist (
  id         bigserial primary key,
  demanda_id uuid not null references public.demandas(id) on delete cascade,
  campo      text not null,
  de         text,
  para       text,
  quando     timestamptz not null default now(),
  por        text
);
create index if not exists demandas_hist_demanda on public.demandas_hist (demanda_id, quando desc);
create index if not exists demandas_hist_quando on public.demandas_hist (quando desc);
alter table public.demandas_hist enable row level security;
drop policy if exists ler on public.demandas_hist;
create policy ler on public.demandas_hist for select using (public.meu_papel() is not null);
grant select on public.demandas_hist to authenticated;

create or replace function public.registra_hist_demanda() returns trigger
language plpgsql security definer set search_path = public as $$
declare v_por text := coalesce(nullif(auth.jwt() ->> 'email', ''), 'Integração automática');
begin
  if new.status     is distinct from old.status     then insert into public.demandas_hist (demanda_id, campo, de, para, por) values (new.id, 'status',     old.status,           new.status,           v_por); end if;
  if new.prazo      is distinct from old.prazo      then insert into public.demandas_hist (demanda_id, campo, de, para, por) values (new.id, 'prazo',      old.prazo::text,      new.prazo::text,      v_por); end if;
  if new.golive     is distinct from old.golive     then insert into public.demandas_hist (demanda_id, campo, de, para, por) values (new.id, 'golive',     old.golive::text,     new.golive::text,     v_por); end if;
  if new.horas_cons is distinct from old.horas_cons then insert into public.demandas_hist (demanda_id, campo, de, para, por) values (new.id, 'horas_cons', old.horas_cons::text, new.horas_cons::text, v_por); end if;
  if new.gp         is distinct from old.gp         then insert into public.demandas_hist (demanda_id, campo, de, para, por) values (new.id, 'gp',         old.gp,               new.gp,               v_por); end if;
  if new.status_sistema is distinct from old.status_sistema then insert into public.demandas_hist (demanda_id, campo, de, para, por) values (new.id, 'status_sistema', old.status_sistema, new.status_sistema, v_por); end if;
  return new;
end $$;
drop trigger if exists trg_hist_demanda on public.demandas;
create trigger trg_hist_demanda after update on public.demandas for each row execute function public.registra_hist_demanda();

-- Integração dividida em duas partes: ler as respostas do sistema e aplicar os extratos no painel
create or replace function public.integracao_aplicar(lidos text, origem text default 'Sincronização') returns text
language plpgsql security definer set search_path = public, extensions as $$
declare novos int := 0; atual int := 0; nch int := 0; msg text;
begin
  if coalesce(trim(lidos), '') = '' then return 'Nada novo para processar'; end if;

  -- Chamados: atualiza ou inclui, sem apagar os que saíram do extrato
  if position('chamados' in lidos) > 0 then
    insert into public.chamados (chamado, cliente_id, cliente, titulo, data_abre, situacao, com_quem, detalhe, area, responsavel, data_prev, data_ult_ret, data_enc, hrs_orc, hrs_efe, visto_em)
    select distinct on (d->>'chamado')
           d->>'chamado', d->>'id_cliente', d->>'logomarca', d->>'titulo', public.dt(left(d->>'data_abre', 10)),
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
           public.hr(d->>'hrs_orc'), public.hr(d->>'hrs_efe'), now()
      from (select dados d from public.integracao_extrato where nome = 'chamados') x
     where coalesce(d->>'chamado', '') <> ''
    on conflict (chamado) do update set
           cliente_id = excluded.cliente_id, cliente = excluded.cliente, titulo = excluded.titulo, data_abre = excluded.data_abre,
           situacao = excluded.situacao, com_quem = excluded.com_quem, detalhe = excluded.detalhe, area = excluded.area,
           responsavel = excluded.responsavel, data_prev = excluded.data_prev, data_ult_ret = excluded.data_ult_ret,
           data_enc = excluded.data_enc, hrs_orc = excluded.hrs_orc, hrs_efe = excluded.hrs_efe, visto_em = excluded.visto_em;
    get diagnostics nch = row_count;
  end if;

  if position('projetos' in lidos) = 0 and position('alocacoes' in lidos) = 0 then
    msg := format('%s concluída: %s (extratos lidos: %s)', origem,
                  case when nch > 0 then nch || ' chamados atualizados' else 'extratos guardados' end, trim(lidos));
    insert into public.integracao_log (mensagem) values (msg);
    return msg;
  end if;
  if not exists (select 1 from public.integracao_extrato where nome = 'projetos') then
    msg := origem || ': aguardando o extrato de projetos';
    insert into public.integracao_log (mensagem) values (msg);
    return msg;
  end if;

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
  p as (select dados d from public.integracao_extrato where nome = 'projetos')
  select p.d->>'id_projeto' codigo,
         p.d->>'id_cliente' cliente_id,
         coalesce(g1.nome, ga.nome) gp,
         coalesce(nullif(cl.descricao, ''), p.d->>'logomarca', 'Cliente ' || (p.d->>'id_cliente')) cliente,
         (p.d->>'id_projeto') || ' · ' || (p.d->>'descricao_projeto') proposta,
         coalesce(public.dt(p.d->>'data_aprovacao_proposta'), public.dt(p.d->>'data_inclusao_proposta')) entrada,
         coalesce(public.dt(p.d->>'data_previsao_implantacao'), public.dt(p.d->>'data_golive')) prazo,
         public.status_do_sistema(p.d->>'status_projeto', p.d->>'status_proposta', p.d->>'data_encerramento') status,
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

  msg := format('%s concluída: %s projetos novos, %s atualizados%s (extratos lidos: %s)', origem, novos, atual,
                case when nch > 0 then format(', %s chamados', nch) else '' end, trim(lidos));
  insert into public.integracao_log (mensagem) values (msg);
  delete from public.integracao_log where quando < now() - interval '30 days';
  return msg;
end $$;

create or replace function public.integracao_processar() returns text
language plpgsql security definer set search_path = public, extensions as $$
declare f record; r record; lidos text := '';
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
  return public.integracao_aplicar(lidos, 'Sincronização');
end $$;

-- Importação manual pelo site: grava o extrato enviado e aplica pela mesma regra da integração
create or replace function public.importar_extrato(p_nome text, p_conteudo text) returns integer
language plpgsql security definer set search_path = public, extensions as $$
declare n int;
begin
  if public.meu_papel() not in ('admin', 'editor') then raise exception 'Sem permissão para importar extratos'; end if;
  if p_nome not in ('projetos', 'alocacoes', 'clientes', 'usuarios', 'chamados') then raise exception 'Extrato desconhecido: %', p_nome; end if;
  delete from public.integracao_extrato where nome = p_nome;
  insert into public.integracao_extrato (nome, dados) select p_nome, j from public.csv_para_jsonb(p_conteudo) j;
  get diagnostics n = row_count;
  return n;
end $$;

create or replace function public.importar_aplicar(p_nomes text[]) returns text
language plpgsql security definer set search_path = public, extensions as $$
begin
  if public.meu_papel() not in ('admin', 'editor') then raise exception 'Sem permissão para importar extratos'; end if;
  return public.integracao_aplicar(array_to_string(p_nomes, ' '), 'Importação manual');
end $$;

revoke all on function public.integracao_aplicar(text, text) from public, anon, authenticated;
revoke all on function public.integracao_processar() from public, anon, authenticated;
revoke all on function public.importar_extrato(text, text) from public, anon;
revoke all on function public.importar_aplicar(text[]) from public, anon;
grant execute on function public.importar_extrato(text, text) to authenticated;
grant execute on function public.importar_aplicar(text[]) to authenticated;
