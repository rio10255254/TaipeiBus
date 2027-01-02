-- Live arrivals outside Taipei and railway delays (supabase/functions/live): what was last answered for each
-- question, and how much of the free TDX account a month has used. Nothing about who asked is stored.
-- Only the Edge Function (service role) reads or writes these tables.

create table if not exists public.live_answers (
  key text primary key,
  body jsonb,
  fetched_at timestamptz,
  asked_at timestamptz not null default now()
);
create table if not exists public.live_calls (
  asked_at timestamptz not null default now(),
  units numeric not null default 1
);
create index if not exists live_calls_asked_at on public.live_calls (asked_at);
create table if not exists public.live_account (
  only_one boolean primary key default true check (only_one),
  token text not null,
  expires_at timestamptz not null
);
alter table public.live_answers enable row level security;
alter table public.live_calls enable row level security;
alter table public.live_account enable row level security;

-- One step decides for a question: 'fresh' (the kept answer will do), 'busy' (somebody is asking right now),
-- 'spent' (no calls left this minute, today or this month) or 'go' (this caller asks, and it is counted).
create or replace function public.take_live_call(p_key text, p_ttl integer, p_month numeric, p_minute integer)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  kept live_answers%rowtype;
  month_start timestamptz := date_trunc('month', now() at time zone 'Asia/Taipei') at time zone 'Asia/Taipei';
  day_start timestamptz := date_trunc('day', now() at time zone 'Asia/Taipei') at time zone 'Asia/Taipei';
  days_left numeric;
  before_today numeric;
  today numeric;
  verdict text;
begin
  perform pg_advisory_xact_lock(711001);
  select * into kept from live_answers where key = p_key;
  if kept.fetched_at > now() - make_interval(secs => p_ttl) then verdict := 'fresh';
  elsif kept.asked_at > now() - interval '15 seconds' then verdict := 'busy';
  else
    select coalesce(sum(units) filter (where asked_at < day_start), 0), coalesce(sum(units) filter (where asked_at >= day_start), 0)
      into before_today, today from live_calls where asked_at >= month_start;
    days_left := ceil(extract(epoch from (month_start + interval '1 month') - day_start) / 86400);
    -- A busy day may take three days' share; the month's total holds whatever the days did.
    if before_today + today >= p_month or today >= 3 * greatest(0, p_month - before_today) / greatest(1, days_left)
      or (select count(*) from live_calls where asked_at > now() - interval '1 minute') >= p_minute then verdict := 'spent';
    else
      verdict := 'go';
      insert into live_calls default values;
      insert into live_answers (key, asked_at) values (p_key, now()) on conflict (key) do update set asked_at = now();
    end if;
  end if;
  return jsonb_build_object('state', verdict, 'body', kept.body, 'at', coalesce(floor(extract(epoch from kept.fetched_at)), 0));
end;
$$;

create or replace function public.keep_live_answer(p_key text, p_body jsonb, p_units numeric)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  update live_answers set body = p_body, fetched_at = now() where key = p_key;
  -- The call itself was counted when it was taken; its size is counted now.
  if p_units > 1 then insert into live_calls (asked_at, units) values (now() - interval '1 minute', p_units - 1); end if;
  delete from live_answers where asked_at < now() - interval '1 day';
  delete from live_calls where asked_at < now() - interval '62 days';
end;
$$;

create or replace function public.live_token()
returns text
language sql
security definer
set search_path = public
as $$ select token from live_account where expires_at > now() $$;

create or replace function public.keep_live_token(p_token text, p_seconds integer)
returns void
language sql
security definer
set search_path = public
as $$
  insert into live_account (token, expires_at) values (p_token, now() + make_interval(secs => p_seconds))
  on conflict (only_one) do update set token = excluded.token, expires_at = excluded.expires_at
$$;

revoke all on function public.take_live_call(text, integer, numeric, integer) from public, anon, authenticated;
revoke all on function public.keep_live_answer(text, jsonb, numeric) from public, anon, authenticated;
revoke all on function public.live_token() from public, anon, authenticated;
revoke all on function public.keep_live_token(text, integer) from public, anon, authenticated;
grant execute on function public.take_live_call(text, integer, numeric, integer) to service_role;
grant execute on function public.keep_live_answer(text, jsonb, numeric) to service_role;
grant execute on function public.live_token() to service_role;
grant execute on function public.keep_live_token(text, integer) to service_role;
