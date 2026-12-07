-- DRL Field Memo: shared storage for projects and memos.
-- Paste all of this into Supabase > SQL Editor > New query, then press Run. Safe to run again.

create table if not exists public.records (
  kind text not null,
  id text not null,
  data jsonb not null default '{}'::jsonb,
  deleted boolean not null default false,
  mod bigint not null default 0,            -- when the phone made the change (ms)
  updated_by text,                          -- email of the signed-in foreman
  seq bigint not null default 0,            -- increases on every change; phones pull everything after the last seq they saw
  updated_at timestamptz not null default now(),
  primary key (kind, id)
);
-- kinds of record: projects, memos, company settings, and employee time entries
alter table public.records drop constraint if exists records_kind_check;
alter table public.records add constraint records_kind_check check (kind in ('job', 'ticket', 'settings', 'hours'));
create index if not exists records_seq_idx on public.records (seq);
create sequence if not exists public.records_seq;

-- Who is who. Add one row per person in Table Editor > team: their sign-in email, name, and role
-- (employee, foreman, pm or office). Anyone signed in who is not listed is treated as an employee.
-- Employees only see and enter their own time. Only pm and office can sign off memos.
-- An employee's time is approved by the foreman they pick, or by any pm or office account.
create table if not exists public.team (
  email text primary key,
  name text not null default '',
  role text not null default 'employee'
);
alter table public.team alter column role set default 'employee';
alter table public.team drop constraint if exists team_role_check;
alter table public.team add constraint team_role_check check (role in ('employee', 'foreman', 'pm', 'office'));

create or replace function public.my_role() returns text
language sql stable security definer set search_path = public as $$
  select coalesce((select role from public.team where lower(email) = lower(auth.jwt() ->> 'email')), 'employee')
$$;
alter table public.team enable row level security;
drop policy if exists "team can read team" on public.team;
create policy "team can read team" on public.team for select to authenticated using (true);
revoke all on public.team from anon;
grant select on public.team to authenticated;

-- Newest change wins. A phone that was offline with an older edit cannot overwrite a newer one.
create or replace function public.records_stamp() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'UPDATE' and new.mod < old.mod then
    new.data := old.data; new.deleted := old.deleted; new.mod := old.mod; new.updated_by := old.updated_by;
  else
    new.updated_by := coalesce(auth.jwt() ->> 'email', new.updated_by);
    -- only a pm or office account can approve or send back a memo, and time can also be approved by the foreman
    -- the employee picked (never by the employee themselves); anyone else's attempt is ignored
    if new.kind in ('ticket', 'hours')
       and coalesce(new.data #>> '{approval,status}', '') in ('approved', 'returned')
       and (case when tg_op = 'INSERT'
                 -- an upsert of an existing record is checked by the update step that follows, against the stored copy
                 then not exists (select 1 from public.records r where r.kind = new.kind and r.id = new.id)
                 else (new.data -> 'approval') is distinct from (old.data -> 'approval') end)
       and public.my_role() not in ('pm', 'office')
       and not (new.kind = 'hours' and public.my_role() = 'foreman'
                and lower(coalesce(new.data ->> 'foremanEmail', '')) = lower(auth.jwt() ->> 'email')
                and lower(coalesce(new.data ->> 'email', '')) <> lower(auth.jwt() ->> 'email')) then
      if tg_op = 'INSERT' then new.data := new.data - 'approval';
      else new.data := jsonb_set(new.data, '{approval}', coalesce(old.data -> 'approval', 'null'::jsonb)); end if;
      new.mod := new.mod + 1; -- so the phone that sent it picks up the corrected copy
    end if;
    -- an employee who changes time that was already approved sends it back for approval
    if new.kind = 'hours' and tg_op = 'UPDATE' and not new.deleted
       and coalesce(old.data #>> '{approval,status}', '') = 'approved'
       and coalesce(new.data #>> '{approval,status}', '') = 'approved'
       and (new.data - 'approval') is distinct from (old.data - 'approval')
       and public.my_role() not in ('pm', 'office')
       and lower(coalesce(new.data ->> 'foremanEmail', '')) <> lower(auth.jwt() ->> 'email') then
      new.data := jsonb_set(new.data, '{approval}', jsonb_build_object('status', 'sent', 'sentAt', (extract(epoch from now()) * 1000)::bigint));
      new.mod := new.mod + 1;
    end if;
  end if;
  new.seq := nextval('public.records_seq');
  new.updated_at := now();
  return new;
end $$;

drop trigger if exists records_stamp on public.records;
create trigger records_stamp before insert or update on public.records
  for each row execute function public.records_stamp();

-- Only signed-in people can read or write. Nobody can hard-delete (deletes are flagged and synced).
-- Foremen, PMs and the office see everything. Employees see the projects list and only their own time.
alter table public.records enable row level security;
drop policy if exists "team can read" on public.records;
drop policy if exists "team can add" on public.records;
drop policy if exists "team can change" on public.records;
create policy "team can read" on public.records for select to authenticated using (
  public.my_role() <> 'employee' or kind in ('job', 'settings') or (deleted and data = '{}'::jsonb)
  or (kind = 'hours' and lower(data ->> 'email') = lower(auth.jwt() ->> 'email')));
create policy "team can add" on public.records for insert to authenticated with check (
  public.my_role() <> 'employee'
  or (kind = 'hours' and (lower(data ->> 'email') = lower(auth.jwt() ->> 'email') or (deleted and data = '{}'::jsonb))));
create policy "team can change" on public.records for update to authenticated
  using (public.my_role() <> 'employee' or (kind = 'hours' and lower(data ->> 'email') = lower(auth.jwt() ->> 'email')))
  with check (public.my_role() <> 'employee'
    or (kind = 'hours' and (lower(data ->> 'email') = lower(auth.jwt() ->> 'email') or (deleted and data = '{}'::jsonb))));

revoke all on public.records from anon;
grant select, insert, update on public.records to authenticated;
