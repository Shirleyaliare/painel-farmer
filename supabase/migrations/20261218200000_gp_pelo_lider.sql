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
select 'Pronto: projetos de outros líderes removidos' as resultado;
