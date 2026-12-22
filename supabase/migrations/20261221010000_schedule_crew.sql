-- Name-only crew on the schedule: a shift belongs to a login account (staff_id)
-- or to a crew member without a login (crew_id), never both. Same as schema.sql 8c.
create table if not exists public.crew (
  id          uuid primary key default gen_random_uuid(),
  full_name   text not null check (length(trim(full_name)) between 1 and 80),
  created_at  timestamptz not null default now()
);
alter table public.crew enable row level security;
drop policy if exists "crew read" on public.crew;
drop policy if exists "crew write" on public.crew;
create policy "crew read" on public.crew for select to authenticated using (public.is_staff());
create policy "crew write" on public.crew for all to authenticated using (public.is_manager()) with check (public.is_manager());
grant select, insert, update, delete on public.crew to authenticated;

alter table public.shifts alter column staff_id drop not null;
alter table public.shifts add column if not exists crew_id uuid references public.crew(id) on delete cascade;
alter table public.shifts drop constraint if exists shifts_one_person;
alter table public.shifts add constraint shifts_one_person check (num_nonnulls(staff_id, crew_id) = 1);
alter table public.shifts drop constraint if exists shifts_no_overlap;
alter table public.shifts add constraint shifts_no_overlap exclude using gist (
  coalesce(staff_id, crew_id) with =,
  tsrange(shift_date + start_time, shift_date + end_time) with &&
);
