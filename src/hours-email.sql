-- DRL Field Memo: email the foreman when an employee submits time, and email the employee when time is sent back.
-- Optional. Needs a free Resend account (resend.com) with the company domain verified, so mail can come from it.
-- 1. Run this whole file once in Supabase > SQL Editor.
-- 2. Then run the line below with your own values (the key starts with re_):
--      insert into private.mail_settings (id, resend_key, mail_from, app_url) values (1, 're_xxx', 'DRL Field Memo <timesheets@drltd.ca>', 'https://bi198826.github.io/drl-field-memo/')
--      on conflict (id) do update set resend_key = excluded.resend_key, mail_from = excluded.mail_from, app_url = excluded.app_url;
-- Until that row exists, nothing is sent. Delete the row to turn emails off.

create extension if not exists pg_net;
create schema if not exists private;
revoke all on schema private from anon, authenticated;
create table if not exists private.mail_settings (
  id int primary key check (id = 1),
  resend_key text not null,
  mail_from text not null,
  app_url text not null default 'https://bi198826.github.io/drl-field-memo/'
);
revoke all on private.mail_settings from anon, authenticated;

create or replace function public.hours_mail() returns trigger
language plpgsql security definer set search_path = public, private as $$
declare
  cfg private.mail_settings;
  st text := coalesce(new.data #>> '{approval,status}', '');
  old_st text := case when tg_op = 'UPDATE' then coalesce(old.data #>> '{approval,status}', '') else '' end;
  mins int; hrs text; day text; to_addr text; subj text; body text;
begin
  if new.kind <> 'hours' or new.deleted then return new; end if;
  select * into cfg from private.mail_settings where id = 1;
  if cfg is null then return new; end if;

  begin
    mins := extract(epoch from ((new.data ->> 'finish')::time - (new.data ->> 'start')::time))::int / 60;
    if mins < 0 then mins := mins + 1440; end if;
    mins := greatest(0, mins - coalesce((new.data ->> 'brk')::numeric, 0)::int);
  exception when others then mins := 0; end;
  hrs := trim(trailing '.' from trim(trailing '0' from to_char(mins / 60.0, 'FM990.00')));
  day := to_char((new.data ->> 'date')::date, 'Dy Mon FMDD');

  if st = 'sent' and (old_st <> 'sent' or (old.data #>> '{approval,sentAt}') is distinct from (new.data #>> '{approval,sentAt}')) then
    to_addr := new.data ->> 'foremanEmail';
    subj := format('Time to approve: %s, %s hrs on %s', new.data ->> 'name', hrs, day);
    body := format(E'%s submitted time for you to approve.\n\nDate: %s\nJob: %s\nTime: %s to %s, %s min unpaid break\nHours: %s%s\n\nApprove or send it back in the app:\n%s',
      new.data ->> 'name', day, new.data ->> 'job', new.data ->> 'start', new.data ->> 'finish', coalesce(new.data ->> 'brk', '0'), hrs,
      case when coalesce(new.data ->> 'note', '') <> '' then E'\nNote: ' || (new.data ->> 'note') else '' end, cfg.app_url);
  elsif st = 'returned' and old_st <> 'returned' then
    to_addr := new.data ->> 'email';
    subj := format('Your time for %s was sent back', day);
    body := format(E'%s sent back your time for %s (%s).\n\nNote: %s\n\nFix it and resubmit in the app:\n%s',
      new.data #>> '{approval,name}', day, new.data ->> 'job', coalesce(new.data #>> '{approval,note}', ''), cfg.app_url);
  else
    return new;
  end if;
  if coalesce(to_addr, '') = '' then return new; end if;

  perform net.http_post(
    url := 'https://api.resend.com/emails',
    headers := jsonb_build_object('Authorization', 'Bearer ' || cfg.resend_key, 'Content-Type', 'application/json'),
    body := jsonb_build_object('from', cfg.mail_from, 'to', jsonb_build_array(to_addr), 'subject', subj, 'text', body));
  return new;
exception when others then
  return new; -- an email problem must never stop time from saving
end $$;

drop trigger if exists hours_mail on public.records;
create trigger hours_mail after insert or update on public.records
  for each row when (new.kind = 'hours') execute function public.hours_mail();
