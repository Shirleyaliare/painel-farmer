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
