-- ============================================================================
-- Per-task NOTES / comments                                     — TURNKEY migration
-- ============================================================================
-- Lightweight discussion on each task: anyone in the group can post a short note
-- (tagged with the name they pick), everyone sees them, authors can delete their own.
-- Synced live on the group's existing realtime channel.
--
-- Paste the whole file into the Supabase SQL editor and Run. Safe to re-run.
-- Reuses resolve_group(p), log_audit() and the groups table. No edits needed.
-- Independent of the time-clock migration (apply either, both, in any order).
-- ============================================================================

-- 1) storage ---------------------------------------------------------------------
create table if not exists public.task_notes (
  id         uuid primary key default gen_random_uuid(),
  group_id   uuid not null references public.groups(id) on delete cascade,
  task_id    text not null,
  author     text not null default '',
  body       text not null,
  created_at timestamptz not null default now()
);
create index if not exists task_notes_group_idx on public.task_notes (group_id, created_at desc);
alter table public.task_notes enable row level security;   -- gateway pattern: RPC-only

-- 2) load the group's notes (newest 400) -----------------------------------------
create or replace function public.gantt_notes_load(p text)
returns jsonb language plpgsql security definer set search_path=public,extensions as $$
declare gid uuid;
begin
  gid := public.resolve_group(p);
  if gid is null then raise exception 'unauthorized' using errcode='28000'; end if;
  return coalesce((
    select jsonb_agg(x order by x->>'at') from (
      select jsonb_build_object('id',id,'task',task_id,'author',author,'body',body,
                                'at', extract(epoch from created_at)*1000) x
      from public.task_notes where group_id = gid
      order by created_at desc limit 400
    ) s
  ), '[]'::jsonb);
end $$;

-- 3) add a note ------------------------------------------------------------------
create or replace function public.gantt_notes_add(p text, p_task text, p_author text, p_body text)
returns jsonb language plpgsql security definer set search_path=public,extensions as $$
declare gid uuid; nb text := btrim(coalesce(p_body,'')); na text := left(btrim(coalesce(p_author,'')), 60); nid uuid;
begin
  gid := public.resolve_group(p);
  if gid is null then raise exception 'unauthorized' using errcode='28000'; end if;
  if coalesce(btrim(p_task),'') = '' then raise exception 'task required'; end if;
  if nb = '' then raise exception 'empty note'; end if;
  if length(nb) > 2000 then nb := left(nb, 2000); end if;
  insert into public.task_notes (group_id, task_id, author, body)
  values (gid, p_task, na, nb) returning id into nid;
  perform public.log_audit('task_note', gid, na || ' → ' || p_task);
  return jsonb_build_object('id',nid,'task',p_task,'author',na,'body',nb,'at', extract(epoch from now())*1000);
end $$;

-- 4) delete a note (only the author who wrote it) --------------------------------
create or replace function public.gantt_notes_delete(p text, p_id uuid, p_author text)
returns jsonb language plpgsql security definer set search_path=public,extensions as $$
declare gid uuid; n int;
begin
  gid := public.resolve_group(p);
  if gid is null then raise exception 'unauthorized' using errcode='28000'; end if;
  delete from public.task_notes
    where id = p_id and group_id = gid and author = left(btrim(coalesce(p_author,'')),60);
  get diagnostics n = row_count;
  return jsonb_build_object('ok', n > 0);
end $$;

-- 5) live sync: broadcast on the group's realtime channel ------------------------
create or replace function public.broadcast_notes_change()
returns trigger language plpgsql security definer set search_path=public,extensions as $$
declare gid uuid := coalesce(new.group_id, old.group_id);
begin
  perform realtime.send(jsonb_build_object('at', extract(epoch from now())), 'changed', 'grp:'||gid::text, false);
  return null;
exception when others then return null;
end $$;
drop trigger if exists trg_notes_broadcast on public.task_notes;
create trigger trg_notes_broadcast after insert or update or delete on public.task_notes
  for each row execute function public.broadcast_notes_change();

-- 6) feature probe ---------------------------------------------------------------
create or replace function public.task_notes_available()
returns boolean language sql stable as $$ select true $$;

-- 7) expose to anon (still gated by the passcode inside each fn) -----------------
grant execute on function public.task_notes_available()                 to anon;
grant execute on function public.gantt_notes_load(text)                 to anon;
grant execute on function public.gantt_notes_add(text,text,text,text)   to anon;
grant execute on function public.gantt_notes_delete(text,uuid,text)     to anon;
