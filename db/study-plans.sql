-- ============================================================================
-- Study plans: a per-member personal study tracker that lives as the "Study"
-- tab inside the Gantt app. Each member of a group gets their own private plan
-- (subjects, hour targets, milestones) plus study punches, stored as one jsonb
-- blob per (group, member). No data is shared between members or seeded from a
-- template — every member starts blank.
--
-- Reuses the project's existing gateway helpers: resolve_group(p) and
-- log_audit(act, gid, detail). Access is only through the SECURITY DEFINER RPCs
-- below; anon has no direct table rights.
-- Safe to run more than once.
-- ============================================================================

create table if not exists public.study_plans (
  group_id   uuid not null references public.groups(id) on delete cascade,
  member     text not null,
  data       jsonb not null default '{}'::jsonb,
  updated_at timestamptz not null default now(),
  primary key (group_id, member)
);

alter table public.study_plans enable row level security;
-- intentionally no RLS policies: all access goes through the RPCs below.

-- Feature probe (lets the frontend show the tab only when this is deployed).
create or replace function public.study_available()
  returns boolean language sql security definer
  set search_path to 'public','extensions'
as $$ select true $$;

-- Load the calling member's own plan blob ({} if none yet).
create or replace function public.gantt_study_load(p text, p_member text)
  returns jsonb language plpgsql security definer
  set search_path to 'public','extensions'
as $function$
declare gid uuid; nm text := left(btrim(coalesce(p_member,'')), 60);
begin
  gid := public.resolve_group(p);
  if gid is null then raise exception 'unauthorized' using errcode='28000'; end if;
  if nm = '' then raise exception 'member required'; end if;
  return coalesce((select data from public.study_plans where group_id = gid and member = nm), '{}'::jsonb);
end $function$;

-- Save (upsert) the calling member's own plan blob.
create or replace function public.gantt_study_save(p text, p_member text, p_data jsonb)
  returns jsonb language plpgsql security definer
  set search_path to 'public','extensions'
as $function$
declare gid uuid; nm text := left(btrim(coalesce(p_member,'')), 60); d jsonb := coalesce(p_data, '{}'::jsonb);
begin
  gid := public.resolve_group(p);
  if gid is null then raise exception 'unauthorized' using errcode='28000'; end if;
  if nm = '' then raise exception 'member required'; end if;
  if jsonb_typeof(d) <> 'object' then raise exception 'data must be an object'; end if;
  if pg_column_size(d) > 262144 then raise exception 'plan too large'; end if;

  insert into public.study_plans (group_id, member, data, updated_at)
  values (gid, nm, d, now())
  on conflict (group_id, member)
  do update set data = excluded.data, updated_at = now();

  perform public.log_audit('study_save', gid, nm);
  return jsonb_build_object('ok', true);
end $function$;

grant execute on function public.study_available() to anon;
grant execute on function public.gantt_study_load(text, text) to anon;
grant execute on function public.gantt_study_save(text, text, jsonb) to anon;

notify pgrst, 'reload schema';
