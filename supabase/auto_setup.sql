-- Atualização automática do banco a partir do GitHub (a cada hora)
create table if not exists public.migracoes (nome text primary key, aplicada_em timestamptz not null default now());
create table if not exists public.migracao_req (id int primary key default 1, req bigint, processado bigint);
alter table public.migracoes enable row level security;
alter table public.migracao_req enable row level security;
insert into public.migracao_req (id) values (1) on conflict (id) do nothing;

create or replace function public.migracao_buscar() returns void
language plpgsql security definer set search_path = public, extensions as $$
begin
  update public.migracao_req
     set req = net.http_get('https://raw.githubusercontent.com/Shirleyaliare/painel-farmer/main/supabase/auto.sql?t=' || extract(epoch from now())::bigint,
                            timeout_milliseconds := 60000)
   where id = 1;
end $$;

create or replace function public.migracao_aplicar() returns text
language plpgsql security definer set search_path = public, extensions as $$
declare q record; r record; blocos text[]; b text; v_nome text; v_corpo text; n int := 0; i int;
begin
  select * into q from public.migracao_req where id = 1;
  if q.req is null or q.req is not distinct from q.processado then return 'Nada novo'; end if;
  select status_code, content into r from net._http_response where id = q.req;
  if not found then return 'Aguardando o GitHub'; end if;
  update public.migracao_req set processado = q.req where id = 1;
  if r.status_code is distinct from 200 then
    insert into public.integracao_log (mensagem) values ('Falha ao buscar atualizações do banco: ' || coalesce(r.status_code::text, 'sem resposta'));
    return 'Falha ao buscar';
  end if;
  blocos := regexp_split_to_array(replace(r.content, E'\r', ''), E'\n-- @migracao ');
  for i in 2..coalesce(array_length(blocos, 1), 1) loop
    b := blocos[i];
    v_nome := trim(split_part(b, E'\n', 1));
    v_corpo := substr(b, length(split_part(b, E'\n', 1)) + 2);
    if v_nome = '' or exists (select 1 from public.migracoes m where m.nome = v_nome) then continue; end if;
    begin
      execute v_corpo;
      insert into public.migracoes (nome) values (v_nome);
      insert into public.integracao_log (mensagem) values ('Banco atualizado automaticamente: ' || v_nome);
      n := n + 1;
    exception when others then
      insert into public.integracao_log (mensagem) values ('Falha na atualização automática ' || v_nome || ': ' || sqlerrm);
      return 'Erro em ' || v_nome;
    end;
  end loop;
  return n || ' atualizações aplicadas';
end $$;

revoke all on function public.migracao_buscar() from public, anon, authenticated;
revoke all on function public.migracao_aplicar() from public, anon, authenticated;
select cron.schedule('painel-auto-atualizar-buscar',  '0 * * * *',  'select public.migracao_buscar()');
select cron.schedule('painel-auto-atualizar-aplicar', '10 * * * *', 'select public.migracao_aplicar()');
select public.migracao_buscar();
