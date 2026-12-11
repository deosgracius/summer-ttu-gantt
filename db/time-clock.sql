-- ============================================================================
-- Per-group TIME CLOCK (punch in / break / out)                 — TURNKEY migration
-- ============================================================================
-- Each member clocks time against a task; the frontend adds the finished
-- session's hours into that task's hours_by_week (so it flows into the
-- dashboard, member workload and the budget labor actuals — no double entry).
--
-- This file only stores the raw punch sessions (authoritative time records) and
-- syncs them live. One row per (group, member, day); `sessions` is a jsonb array
-- of {task, in, out, breaks:[{s,e}], note, h} where h = hours already credited.
--
-- Paste the whole file into the Supabase SQL editor and Run. Safe to re-run.
-- Reuses the project's existing gateway helpers: resolve_group(p), log_audit(),
-- throttle_check/fail/clear(), and the groups table. No edits needed.
-- ============================================================================

-- 1) storage ---------------------------------------------------------------------
create table if not exists public.time_punches (
  group_id   uuid not null references public.groups(id) on delete cascade,
  member     text not null,
  day        date not null,
  sessions   jsonb not null default '[]'::jsonb,
  note       text  not null default '',
  updated_at timestamptz not null default now(),
  primary key (group_id, member, day)
);
create index if not exists time_punches_group_day_idx on public.time_punches (group_id, day desc);

alter table public.time_punches enable row level security;   -- gateway pattern: no policies, RPC-only

-- 2) load every member's recent punch days for the signed-in group ---------------
create or replace function public.gantt_punch_load(p text)
returns jsonb language plpgsql security definer set search_path=public,extensions as $$
declare gid uuid;
begin
  gid := public.resolve_group(p);
  if gid is null then raise exception 'unauthorized' using errcode='28000'; end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object(
             'member', t.member, 'day', to_char(t.day,'YYYY-MM-DD'),
             'sessions', t.sessions, 'note', t.note,
             'updated_at', extract(epoch from t.updated_at)*1000)
           order by t.day desc)
    from public.time_punches t
    where t.group_id = gid and t.day >= (current_date - interval '60 days')
  ), '[]'::jsonb);
end $$;

-- 3) upsert one member's punches for one day -------------------------------------
create or replace function public.gantt_punch_save(p text, p_member text, p_day date, p_sessions jsonb, p_note text)
returns jsonb language plpgsql security definer set search_path=public,extensions as $$
declare gid uuid; nm text := btrim(coalesce(p_member,'')); nt text := left(coalesce(p_note,''), 1000);
begin
  gid := public.resolve_group(p);
  if gid is null then raise exception 'unauthorized' using errcode='28000'; end if;
  if nm = '' then raise exception 'member required'; end if;
  if p_day is null or p_day < (current_date - interval '120 days') or p_day > (current_date + interval '2 days')
    then raise exception 'bad day'; end if;
  if jsonb_typeof(coalesce(p_sessions,'[]'::jsonb)) <> 'array' then raise exception 'sessions must be an array'; end if;
  if jsonb_array_length(coalesce(p_sessions,'[]'::jsonb)) > 60 then raise exception 'too many sessions'; end if;

  insert into public.time_punches (group_id, member, day, sessions, note, updated_at)
  values (gid, nm, p_day, coalesce(p_sessions,'[]'::jsonb), nt, now())
  on conflict (group_id, member, day)
  do update set sessions = excluded.sessions, note = excluded.note, updated_at = now();

  perform public.log_audit('time_punch', gid, nm || ' ' || to_char(p_day,'YYYY-MM-DD'));
  return jsonb_build_object('ok', true);
end $$;

-- 4) live sync: broadcast on the group's existing realtime channel ---------------
create or replace function public.broadcast_time_change()
returns trigger language plpgsql security definer set search_path=public,extensions as $$
declare gid uuid := coalesce(new.group_id, old.group_id);
begin
  perform realtime.send(jsonb_build_object('at', extract(epoch from now())), 'changed', 'grp:'||gid::text, false);
  return null;
exception when others then return null;   -- never let a broadcast failure block the write
end $$;

drop trigger if exists trg_time_broadcast on public.time_punches;
create trigger trg_time_broadcast after insert or update or delete on public.time_punches
  for each row execute function public.broadcast_time_change();

-- 5) side-effect-free probe so the app can feature-detect the clock --------------
create or replace function public.time_clock_available()
returns boolean language sql stable as $$ select true $$;

-- 6) expose to the public anon role (still gated by the passcode inside each fn) --
grant execute on function public.time_clock_available()                       to anon;
grant execute on function public.gantt_punch_load(text)                       to anon;
grant execute on function public.gantt_punch_save(text,text,date,jsonb,text)  to anon;
