-- DUELS COMMUNITY CUP: SQL adicional para bracket + panel administrador.
-- Pegar completo en Supabase > SQL Editor y ejecutar una vez.

-- Políticas públicas de lectura (idempotentes)
drop policy if exists "Public can view tournaments" on public.tournaments;
create policy "Public can view tournaments" on public.tournaments for select to anon, authenticated using (true);
drop policy if exists "Public can view registrations" on public.registrations;
create policy "Public can view registrations" on public.registrations for select to anon, authenticated using (true);
grant select on public.tournaments, public.registrations to anon, authenticated;

-- Estado de torneo admite closed/started/completed además de open
alter table public.tournaments drop constraint if exists tournaments_status_check;

-- Admins autorizados: la lista es privada y se mantiene desde SQL Editor.
create table if not exists public.tournament_admins (
  user_id uuid primary key references auth.users(id) on delete cascade,
  added_at timestamptz not null default now()
);
alter table public.tournament_admins enable row level security;
revoke all on public.tournament_admins from anon, authenticated;

create or replace function public.is_tournament_admin()
returns boolean
language sql stable security definer set search_path=public
as $$ select exists(select 1 from public.tournament_admins where user_id=auth.uid()); $$;
revoke all on function public.is_tournament_admin() from public;
grant execute on function public.is_tournament_admin() to authenticated;

-- Enfrentamientos: bye (player2_id NULL) también se guarda como match completado.
create table if not exists public.matches (
  id uuid primary key default gen_random_uuid(),
  tournament_id uuid not null references public.tournaments(id) on delete cascade,
  round_number integer not null,
  round_name text not null,
  match_number integer not null,
  match_type text not null default 'main' check (match_type in ('main','third')),
  player1_id uuid references public.registrations(id) on delete set null,
  player2_id uuid references public.registrations(id) on delete set null,
  winner_id uuid references public.registrations(id) on delete set null,
  status text not null default 'pending' check (status in ('pending','completed')),
  created_at timestamptz not null default now(),
  unique(tournament_id,round_number,match_type,match_number)
);
alter table public.matches enable row level security;
drop policy if exists "Public can view matches" on public.matches;
create policy "Public can view matches" on public.matches for select to anon, authenticated using (true);
grant select on public.matches to anon, authenticated;

-- Cierre de inscripción (solo admin)
create or replace function public.admin_close_registration(p_slug text)
returns json language plpgsql security definer set search_path=public
as $$
declare t public.tournaments%rowtype;
begin
  if not public.is_tournament_admin() then raise exception 'No autorizado'; end if;
  select * into t from public.tournaments where slug=p_slug for update;
  if not found then raise exception 'Torneo no encontrado'; end if;
  if t.status <> 'open' then raise exception 'El torneo ya no está abierto'; end if;
  update public.tournaments set status='closed' where id=t.id;
  return json_build_object('success',true,'message','Inscripciones cerradas');
end; $$;
revoke all on function public.admin_close_registration(text) from public;
grant execute on function public.admin_close_registration(text) to authenticated;

-- Inicia y sortea: todos los inscritos registrados participan; los excedentes waitlist no.
create or replace function public.admin_start_tournament(p_slug text)
returns json language plpgsql security definer set search_path=public
as $$
declare
  t public.tournaments%rowtype;
  ids uuid[];
  n integer;
  target integer;
  byes integer;
  prelim_players integer;
  prelim_matches integer;
  i integer;
  j integer;
  tmp uuid;
  round_name text;
  match_no integer:=0;
begin
  if not public.is_tournament_admin() then raise exception 'No autorizado'; end if;
  select * into t from public.tournaments where slug=p_slug for update;
  if not found then raise exception 'Torneo no encontrado'; end if;
  if t.status not in ('open','closed') then raise exception 'El torneo ya comenzó'; end if;
  select array_agg(id order by created_at) into ids from public.registrations where tournament_id=t.id and status='registered';
  n:=coalesce(array_length(ids,1),0);
  if n<2 then raise exception 'Se necesitan al menos 2 titulares para comenzar'; end if;
  if n>20 then raise exception 'Hay más de 20 titulares; revisa la lista'; end if;
  -- Fisher-Yates shuffle
  for i in reverse n..2 loop
    j:=floor(random()*i)::integer+1;
    tmp:=ids[i]; ids[i]:=ids[j]; ids[j]:=tmp;
  end loop;
  target:=1;
  while target*2<=n loop target:=target*2; end loop;
  byes:=2*target-n;
  prelim_players:=n-byes;
  prelim_matches:=prelim_players/2;
  if prelim_matches>0 then round_name:='Ronda preliminar'; else round_name:=case target when 2 then 'Final' when 4 then 'Semifinales' when 8 then 'Cuartos de final' when 16 then 'Octavos de final' else 'Primera ronda' end; end if;
  delete from public.matches where tournament_id=t.id;
  -- Matches preliminares (parejas) primero
  for i in 1..prelim_matches loop
    match_no:=match_no+1;
    insert into public.matches(tournament_id,round_number,round_name,match_number,match_type,player1_id,player2_id,status)
    values(t.id,0,round_name,match_no,'main',ids[(i*2)-1],ids[i*2],'pending');
  end loop;
  -- Byes: entran directo a la siguiente fase, se guardan como match completado sin rival.
  for i in (prelim_players+1)..n loop
    match_no:=match_no+1;
    insert into public.matches(tournament_id,round_number,round_name,match_number,match_type,player1_id,player2_id,winner_id,status)
    values(t.id,0,round_name,match_no,'main',ids[i],null,ids[i],'completed');
  end loop;
  update public.tournaments set status='started' where id=t.id;
  -- Si no hay preliminares, la ronda inicial ya está lista y se puede jugar.
  return json_build_object('success',true,'message',format('Torneo iniciado con %s participantes. %s bye(s) y %s duelo(s) en la ronda inicial.',n,byes,prelim_matches));
end; $$;
revoke all on function public.admin_start_tournament(text) from public;
grant execute on function public.admin_start_tournament(text) to authenticated;

-- Reporta ganador y automáticamente crea la ronda siguiente.
create or replace function public.admin_report_match(p_match_id uuid,p_winner_id uuid)
returns json language plpgsql security definer set search_path=public
as $$
declare
  m public.matches%rowtype;
  t public.tournaments%rowtype;
  pending_count integer;
  winner_ids uuid[];
  loser_ids uuid[];
  total_winners integer;
  next_round integer;
  next_match_count integer;
  next_name text;
  k integer;
  final_round integer;
begin
  if not public.is_tournament_admin() then raise exception 'No autorizado'; end if;
  select * into m from public.matches where id=p_match_id for update;
  if not found then raise exception 'Duelo no encontrado'; end if;
  select * into t from public.tournaments where id=m.tournament_id for update;
  if m.status='completed' then raise exception 'Este resultado ya está confirmado'; end if;
  if p_winner_id is null or (p_winner_id <> m.player1_id and p_winner_id <> m.player2_id) then raise exception 'El ganador debe ser uno de los participantes del duelo'; end if;
  update public.matches set winner_id=p_winner_id,status='completed' where id=m.id;
  if m.match_type='third' then
    return json_build_object('success',true,'message','Tercer puesto confirmado');
  end if;
  select count(*) into pending_count from public.matches where tournament_id=m.tournament_id and round_number=m.round_number and match_type='main' and status<>'completed';
  if pending_count>0 then return json_build_object('success',true,'message','Resultado guardado. Quedan duelos en esta ronda.'); end if;
  select array_agg(winner_id order by match_number) into winner_ids from public.matches where tournament_id=m.tournament_id and round_number=m.round_number and match_type='main' and winner_id is not null;
  total_winners:=coalesce(array_length(winner_ids,1),0);
  next_round:=m.round_number+1;
  if total_winners=1 then
    update public.tournaments set status='completed' where id=m.tournament_id;
    return json_build_object('success',true,'message','¡Campeón definido! Torneo finalizado.');
  elsif total_winners=2 then
    -- Crear la final. Solo si la ronda anterior era semifinales se crea el tercer puesto.
    insert into public.matches(tournament_id,round_number,round_name,match_number,match_type,player1_id,player2_id,status)
      values(m.tournament_id,next_round,'Final',1,'main',winner_ids[1],winner_ids[2],'pending');
    if m.round_name='Semifinales' then
      select array_agg(case when winner_id=player1_id then player2_id else player1_id end order by match_number)
        into loser_ids from public.matches where tournament_id=m.tournament_id and round_number=m.round_number and match_type='main';
      if array_length(loser_ids,1)=2 and loser_ids[1] is not null and loser_ids[2] is not null then
        insert into public.matches(tournament_id,round_number,round_name,match_number,match_type,player1_id,player2_id,status)
          values(m.tournament_id,next_round,'Tercer puesto',1,'third',loser_ids[1],loser_ids[2],'pending');
      end if;
      return json_build_object('success',true,'message','¡Semifinales listas! Se creó la final y el duelo por tercer puesto.');
    end if;
    return json_build_object('success',true,'message','Final generada.');
  else
    next_match_count:=total_winners/2;
    next_name:=case next_match_count when 1 then 'Final' when 2 then 'Semifinales' when 4 then 'Cuartos de final' when 8 then 'Octavos de final' when 16 then '16avos de final' else format('%s enfrentamientos',next_match_count) end;
    for k in 1..next_match_count loop
      insert into public.matches(tournament_id,round_number,round_name,match_number,match_type,player1_id,player2_id,status)
      values(m.tournament_id,next_round,next_name,k,'main',winner_ids[(k*2)-1],winner_ids[k*2],'pending');
    end loop;
    return json_build_object('success',true,'message',format('¡Ronda completada! Se generaron %s: %s duelos.',next_name,next_match_count));
  end if;
end; $$;
revoke all on function public.admin_report_match(uuid,uuid) from public;
grant execute on function public.admin_report_match(uuid,uuid) to authenticated;
