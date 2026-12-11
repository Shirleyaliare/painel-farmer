-- Painel Farmer · estrutura do banco de dados
-- Cole tudo no SQL Editor do Supabase e clique em Run. Pode rodar mais de uma vez sem problema.

-- Equipe com acesso ao painel
create table if not exists public.membros (
  email     text primary key,
  nome      text,
  papel     text not null default 'leitor' check (papel in ('admin','editor','leitor')),
  criado_em timestamptz not null default now()
);

-- Papel de quem está logado (nulo = sem acesso)
create or replace function public.meu_papel() returns text
language sql stable security definer set search_path = public as $$
  select papel from public.membros where email = lower(auth.jwt() ->> 'email')
$$;

-- Projetos / demandas
create table if not exists public.demandas (
  id             uuid primary key default gen_random_uuid(),
  cliente        text not null,
  proposta       text,
  entrada        date,
  prazo          date,
  status         text not null default 'Recebida',
  gp             text,
  gerente        text,
  bancada        text,
  dev            boolean not null default false,
  prazo_produto  date,
  consultoria    boolean not null default false,
  consultor      text,
  horas_est      numeric not null default 0,
  horas_cons     numeric not null default 0,
  obs            text,
  atualizado_em  timestamptz not null default now(),
  atualizado_por text
);

-- Status report / movimentos de cada projeto
create table if not exists public.movimentos (
  id         uuid primary key default gen_random_uuid(),
  demanda_id uuid not null references public.demandas(id) on delete cascade,
  data       date not null default current_date,
  texto      text not null,
  horas      numeric not null default 0,
  autor      text,
  criado_em  timestamptz not null default now()
);

-- Solicitações do cliente avaliadas contra o escopo
create table if not exists public.escopo (
  id         uuid primary key default gen_random_uuid(),
  demanda_id uuid not null references public.demandas(id) on delete cascade,
  data       date not null default current_date,
  texto      text not null,
  decisao    text not null default 'Em análise' check (decisao in ('Em análise','Dentro do escopo','Fora do escopo')),
  autor      text,
  criado_em  timestamptz not null default now()
);

-- Horas lançadas num movimento somam (ou subtraem) no consumo do projeto
create or replace function public.ajusta_horas() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    update public.demandas set horas_cons = horas_cons + coalesce(new.horas,0), atualizado_em = now() where id = new.demanda_id;
    return new;
  else
    update public.demandas set horas_cons = greatest(horas_cons - coalesce(old.horas,0), 0), atualizado_em = now() where id = old.demanda_id;
    return old;
  end if;
end $$;
drop trigger if exists trg_ajusta_horas on public.movimentos;
create trigger trg_ajusta_horas after insert or delete on public.movimentos
  for each row execute function public.ajusta_horas();

-- Segurança: só quem está na equipe vê; só admin e editor alteram
alter table public.membros    enable row level security;
alter table public.demandas   enable row level security;
alter table public.movimentos enable row level security;
alter table public.escopo     enable row level security;

drop policy if exists ler on public.membros;
drop policy if exists admin on public.membros;
create policy ler   on public.membros for select using (public.meu_papel() is not null);
create policy admin on public.membros for all using (public.meu_papel() = 'admin') with check (public.meu_papel() = 'admin');

do $$
declare t text;
begin
  foreach t in array array['demandas','movimentos','escopo'] loop
    execute format('drop policy if exists ler on public.%I', t);
    execute format('drop policy if exists editar on public.%I', t);
    execute format('create policy ler on public.%I for select using (public.meu_papel() is not null)', t);
    execute format('create policy editar on public.%I for all using (public.meu_papel() in (''admin'',''editor'')) with check (public.meu_papel() in (''admin'',''editor''))', t);
  end loop;
end $$;

-- Atualização ao vivo entre usuários
do $$
declare t text;
begin
  foreach t in array array['demandas','movimentos','escopo'] loop
    begin
      execute format('alter publication supabase_realtime add table public.%I', t);
    exception when others then null;
    end;
  end loop;
end $$;

-- Primeira administradora
insert into public.membros (email, nome, papel)
values ('shirley.silva@aliare.co', 'Shirley Silva', 'admin')
on conflict (email) do update set papel = 'admin';

-- Permissões de acesso pelo site (usuários logados)
grant usage on schema public to authenticated;
grant select, insert, update, delete on public.membros, public.demandas, public.movimentos, public.escopo to authenticated;
grant execute on function public.meu_papel() to authenticated;

-- Integração com os extratos do sistema de chamados
alter table public.demandas add column if not exists codigo text;
alter table public.demandas add column if not exists status_sistema text;
alter table public.demandas add column if not exists golive date;
alter table public.demandas add column if not exists sincronizado_em timestamptz;
create unique index if not exists demandas_codigo_key on public.demandas (codigo);
