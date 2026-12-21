-- Painel Farmer · aplica de uma vez todas as atualizações do banco (pode rodar mais de uma vez).
-- Gerado a partir de supabase/migrations/. Ordem: Etapa 0, Atualizar agora, GP pelo líder, Kanban.

-- ===== 20261218120000_etapa0.sql =====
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
insert into public.migracoes (nome) values ('20261218120000_etapa0.sql') on conflict (nome) do nothing;

-- ===== 20261218150000_atualizar_agora.sql =====
-- Botão "Atualizar agora" do painel: busca os extratos no sistema e aplica, sem precisar de SQL.
-- Reexecutável.

-- 1) Dispara a busca de todos os extratos (só admin e editor)
create or replace function public.atualizar_agora() returns text
language plpgsql security definer set search_path = public, extensions as $$
begin
  if coalesce(public.meu_papel(), '') not in ('admin', 'editor') then raise exception 'Sem permissão para atualizar'; end if;
  perform public.integracao_disparar();
  return 'Busca iniciada';
end $$;

-- 2) Aplica o que já chegou e diz quantos extratos ainda estão a caminho
create or replace function public.processar_agora() returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare v_msg text; v_pend int;
begin
  if coalesce(public.meu_papel(), '') not in ('admin', 'editor') then raise exception 'Sem permissão para atualizar'; end if;
  v_msg := public.integracao_processar();
  select count(*) into v_pend from public.integracao_fontes
   where url not like 'COLE_%' and ultimo_req is not null and ultimo_req is distinct from ultimo_processado;
  return jsonb_build_object('mensagem', v_msg, 'pendentes', v_pend);
end $$;

revoke all on function public.atualizar_agora() from public, anon;
revoke all on function public.processar_agora() from public, anon;
grant execute on function public.atualizar_agora() to authenticated;
grant execute on function public.processar_agora() to authenticated;
insert into public.migracoes (nome) values ('20261218150000_atualizar_agora.sql') on conflict (nome) do nothing;

-- ===== 20261218200000_gp_pelo_lider.sql =====
-- O GP do projeto passa a ser definido pelo líder de implantação do sistema.
-- A alocação feita pela GP só vale quando o projeto ainda não tem líder ("a definir").
-- Remove do painel os projetos que tinham entrado só pela alocação e têm outro líder no sistema
-- (apenas os que não têm movimentos nem solicitações de escopo registrados). Reexecutável.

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
         coalesce(g1.nome, case when coalesce(p.d->>'id_usuario_lidimp', '') in ('', 'adefinir') then ga.nome end) gp,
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
    and coalesce(g1.nome, case when coalesce(p.d->>'id_usuario_lidimp', '') in ('', 'adefinir') then ga.nome end) is not null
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


revoke all on function public.integracao_aplicar(text, text) from public, anon, authenticated;

delete from public.demandas d
 using public.integracao_extrato x
 where x.nome = 'projetos'
   and x.dados->>'id_projeto' = d.codigo
   and coalesce(x.dados->>'id_usuario_lidimp', '') not in ('', 'adefinir')
   and not exists (select 1 from public.integracao_gp g where g.usuario = x.dados->>'id_usuario_lidimp')
   and not exists (select 1 from public.movimentos m where m.demanda_id = d.id)
   and not exists (select 1 from public.escopo e where e.demanda_id = d.id);

insert into public.migracoes (nome) values ('20261218200000_gp_pelo_lider.sql') on conflict (nome) do nothing;
insert into public.migracoes (nome) values ('20261218200000_gp_pelo_lider.sql') on conflict (nome) do nothing;

-- ===== 20261221090000_kanban.sql =====
-- Kanban das carteiras: etapa, ordem no quadro, semáforo de criticidade e campos de acompanhamento.
-- Reexecutável.

alter table public.demandas add column if not exists etapa        text;
alter table public.demandas add column if not exists ordem        double precision;
alter table public.demandas add column if not exists semaforo     text;
alter table public.demandas add column if not exists pendencia    text;   -- pendência ou bloqueio
alter table public.demandas add column if not exists prox_resp    text;   -- responsável pela próxima ação
alter table public.demandas add column if not exists prox_analise date;   -- data da próxima análise
alter table public.demandas add column if not exists perc_conclusao int;  -- percentual de conclusão (opcional)
alter table public.demandas add column if not exists etapa_desde timestamptz;   -- desde quando está na etapa atual
alter table public.demandas add column if not exists concluido_em timestamptz;  -- quando foi concluído
alter table public.demandas add column if not exists golive_sistema date;       -- go-live que veio do sistema
alter table public.demandas add column if not exists consultor_sistema text;    -- consultores que vieram do sistema
alter table public.demandas drop constraint if exists demandas_perc_chk;
alter table public.demandas add constraint demandas_perc_chk check (perc_conclusao is null or perc_conclusao between 0 and 100);
update public.demandas set golive_sistema = golive where golive_sistema is null and sincronizado_em is not null;
update public.demandas set consultor_sistema = consultor where consultor_sistema is null and sincronizado_em is not null;

alter table public.demandas drop constraint if exists demandas_etapa_chk;
alter table public.demandas add constraint demandas_etapa_chk check (etapa is null or etapa in (
  'Backlog','Planejamento','Aguardando agendamento','Em implantação','Aguardando cliente','Aguardando Produto',
  'Homologação','Go-live','Estabilização','Encerramento','Concluído'));
alter table public.demandas drop constraint if exists demandas_semaforo_chk;
alter table public.demandas add constraint demandas_semaforo_chk check (semaforo is null or semaforo in ('Verde','Amarelo','Vermelho','Azul','Cinza'));

-- Etapa inicial a partir do status antigo
create or replace function public.etapa_do_status(p_status text) returns text language sql immutable as $$
  select case p_status
    when 'Recebida' then 'Backlog'
    when 'Análise de desenvolvimento' then 'Planejamento'
    when 'Alocação de consultor' then 'Aguardando agendamento'
    when 'Aguardando produto' then 'Aguardando Produto'
    when 'Em execução' then 'Em implantação'
    when 'Pausada' then 'Aguardando cliente'
    when 'Concluída' then 'Concluído'
    else 'Backlog' end
$$;

-- Preenche quem ainda não tem etapa, semáforo e ordem
update public.demandas set etapa = public.etapa_do_status(status) where etapa is null;
update public.demandas set semaforo = case
    when status = 'Pausada' then 'Cinza'
    when status = 'Concluída' then 'Verde'
    when prazo < current_date then 'Vermelho'
    when horas_est > 0 and horas_cons >= horas_est * 0.9 then 'Amarelo'
    else 'Verde' end
  where semaforo is null;
update public.demandas set etapa_desde = now() where etapa_desde is null;
update public.demandas d set ordem = x.n * 1000
  from (select id, row_number() over (partition by gp, etapa order by coalesce(golive, prazo) nulls last, cliente) n from public.demandas) x
 where d.id = x.id and d.ordem is null;

-- Regras automáticas: etapa e semáforo padrão; projeto concluído no sistema vai para Encerramento
create or replace function public.ajusta_kanban() returns trigger language plpgsql as $$
begin
  if new.etapa is null then new.etapa := public.etapa_do_status(new.status); end if;
  if new.semaforo is null then new.semaforo := case when new.status = 'Pausada' then 'Cinza' else 'Verde' end; end if;
  if new.ordem is null then new.ordem := extract(epoch from now()) * 1000; end if;
  if tg_op = 'UPDATE' and new.status = 'Concluída' and old.status is distinct from 'Concluída'
     and new.etapa = old.etapa and new.etapa not in ('Encerramento', 'Concluído') then
    new.etapa := 'Encerramento';
  end if;
  if tg_op = 'INSERT' or new.etapa is distinct from old.etapa then new.etapa_desde := now(); end if;
  if new.etapa = 'Concluído' and (tg_op = 'INSERT' or old.etapa is distinct from 'Concluído') then new.concluido_em := now(); end if;
  if new.etapa is distinct from 'Concluído' then new.concluido_em := null; end if;
  return new;
end $$;
drop trigger if exists trg_ajusta_kanban on public.demandas;
create trigger trg_ajusta_kanban before insert or update on public.demandas for each row execute function public.ajusta_kanban();

-- Histórico: passa a registrar também etapa e semáforo (data, hora e usuário)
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
  if new.etapa      is distinct from old.etapa      then insert into public.demandas_hist (demanda_id, campo, de, para, por) values (new.id, 'etapa',      old.etapa,            new.etapa,            v_por); end if;
  if new.semaforo   is distinct from old.semaforo   then insert into public.demandas_hist (demanda_id, campo, de, para, por) values (new.id, 'semaforo',   old.semaforo,         new.semaforo,         v_por); end if;
  return new;
end $$;

-- Integração: go-live e consultor editados no painel não são mais sobrescritos pelo sistema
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
         coalesce(g1.nome, case when coalesce(p.d->>'id_usuario_lidimp', '') in ('', 'adefinir') then ga.nome end) gp,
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
    and coalesce(g1.nome, case when coalesce(p.d->>'id_usuario_lidimp', '') in ('', 'adefinir') then ga.nome end) is not null
    and not (coalesce(p.d->>'status_proposta', '') ~* 'rejeitad|inativ|descart' and coalesce(p.d->>'status_projeto', '') = '');

  -- Projetos que já estão no painel: atualiza só o que vem do sistema (status e prazo da GP são mantidos)
  update public.demandas t set
         horas_est = c.horas_est, horas_cons = c.horas_cons, status_sistema = c.status_sistema,
         golive = case when t.golive is null or t.golive is not distinct from t.golive_sistema then c.golive else t.golive end,
         golive_sistema = c.golive,
         prazo_produto = c.prazo_produto, bancada = coalesce(c.bancada, t.bancada),
         consultor = case when t.consultor is null or t.consultor is not distinct from t.consultor_sistema then coalesce(c.consultor, t.consultor) else t.consultor end,
         consultor_sistema = c.consultor,
         consultoria = t.consultoria or c.consultor is not null,
         status = case when c.status = 'Concluída' then 'Concluída' else t.status end,
         cliente_id = c.cliente_id,
         sincronizado_em = now()
    from _cand c where t.codigo = c.codigo;
  get diagnostics atual = row_count;

  -- Projetos novos (em aberto) entram no painel
  insert into public.demandas (codigo, cliente_id, cliente, proposta, entrada, prazo, status, gp, gerente, bancada, dev, prazo_produto,
                               consultoria, consultor, consultor_sistema, horas_est, horas_cons, status_sistema, golive, golive_sistema, sincronizado_em, atualizado_em, atualizado_por)
  select codigo, cliente_id, cliente, proposta, entrada, prazo, status, gp, gerente, bancada, dev, prazo_produto,
         consultor is not null, consultor, consultor, horas_est, horas_cons, status_sistema, golive, golive, now(), now(), 'Integração automática'
    from _cand c
   where c.status <> 'Concluída' and not exists (select 1 from public.demandas t where t.codigo = c.codigo);
  get diagnostics novos = row_count;

  msg := format('%s concluída: %s projetos novos, %s atualizados%s (extratos lidos: %s)', origem, novos, atual,
                case when nch > 0 then format(', %s chamados', nch) else '' end, trim(lidos));
  insert into public.integracao_log (mensagem) values (msg);
  delete from public.integracao_log where quando < now() - interval '30 days';
  return msg;
end $$;


revoke all on function public.integracao_aplicar(text, text) from public, anon, authenticated;

insert into public.migracoes (nome) values ('20261221090000_kanban.sql') on conflict (nome) do nothing;
insert into public.migracoes (nome) values ('20261221090000_kanban.sql') on conflict (nome) do nothing;

-- Avisa a API do Supabase sobre as colunas novas
notify pgrst, 'reload schema';
select 'Pronto: todas as atualizações aplicadas' as resultado;
