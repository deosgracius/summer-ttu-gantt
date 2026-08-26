-- ============================================================================
-- Self-service passcode recovery for GROUPS (not admin)   — TURNKEY, self-configuring
-- ============================================================================
-- A group sets a 6-digit "recovery PIN" (stored hashed). Ownership is later proved
-- with:  PIN + a member's LAST NAME.
--   * Forgot passcode  -> group_recover(pin, last)              -> signs in
--   * Change passcode  -> group_recover_set_passcode(pin,last,new) -> sets new
-- Brute force is blunted by the existing per-IP throttle + the last-name factor.
--
-- Paste this whole file into the Supabase SQL editor and Run. It auto-detects your
-- groups passcode column from resolve_group / gantt_set_passcode — no edits needed.
-- Safe to re-run (idempotent).
-- ============================================================================

-- 1) recovery PIN column (hashed) ------------------------------------------------
alter table public.groups add column if not exists verify_pin text;

-- 2) helper: normalised last token of a full name --------------------------------
create or replace function public.last_name_norm(full_name text)
returns text language sql immutable as $$
  select lower((regexp_split_to_array(btrim(coalesce(full_name,'')), '\s+'))[
    greatest(1, array_length(regexp_split_to_array(btrim(coalesce(full_name,'')), '\s+'), 1))]);
$$;

-- 3) resolve exactly ONE group from PIN + a member's last name (else null) --------
create or replace function public._recover_gid(p_pin text, p_last text)
returns uuid language plpgsql security definer set search_path=public,extensions as $$
declare gid uuid; n int; lp text := lower(btrim(coalesce(p_last,'')));
begin
  if p_pin !~ '^\d{6}$' or lp = '' then return null; end if;
  select count(distinct g.id) into n
    from public.groups g join public.members m on m.group_id = g.id
    where g.verify_pin = public.sha(p_pin) and public.last_name_norm(m.name) = lp;
  if n <> 1 then return null; end if;                 -- 0 = no match, >1 = ambiguous
  select distinct g.id into gid
    from public.groups g join public.members m on m.group_id = g.id
    where g.verify_pin = public.sha(p_pin) and public.last_name_norm(m.name) = lp;
  return gid;
end $$;

-- 4) a signed-in group sets/replaces its recovery PIN (registration + Settings) ---
create or replace function public.group_set_pin(p text, p_pin text)
returns void language plpgsql security definer set search_path=public,extensions as $$
declare gid uuid;
begin
  gid := public.resolve_group(p);
  if gid is null then raise exception 'unauthorized' using errcode='28000'; end if;
  if p_pin !~ '^\d{6}$' then raise exception 'PIN must be exactly 6 digits'; end if;
  update public.groups set verify_pin = public.sha(p_pin) where id = gid;
end $$;

-- 5) RECOVERY LOGIN: PIN + last name -> same payload login() returns --------------
create or replace function public.group_recover(p_pin text, p_last text)
returns jsonb language plpgsql security definer set search_path=public,extensions as $$
declare gid uuid;
begin
  perform public.throttle_check();
  gid := public._recover_gid(p_pin, p_last);
  if gid is null then perform public.throttle_fail();
    raise exception 'recovery failed' using errcode='28000'; end if;
  perform public.throttle_clear();
  perform public.log_audit(gid, 'recover_login', 'self-service recovery sign-in');
  return public.group_payload(gid);
end $$;

-- 6) RECOVERY RESET: PIN + last name -> set a new passcode.
--    Auto-detects the passcode column from your existing functions and builds the
--    function around it, so no manual column name is required. -------------------
do $$
declare def text; col text;
begin
  -- prefer gantt_set_passcode's "set <col> = sha(...)"; fall back to resolve_group's "where <col> = sha(...)"
  select pg_get_functiondef(oid) into def from pg_proc
    where proname='gantt_set_passcode' and pronamespace='public'::regnamespace limit 1;
  if def is not null then col := (regexp_match(def, 'set\s+"?([a-z_]+)"?\s*=\s*(public\.)?sha\s*\(', 'i'))[1]; end if;
  if col is null then
    select pg_get_functiondef(oid) into def from pg_proc
      where proname='resolve_group' and pronamespace='public'::regnamespace limit 1;
    if def is not null then col := (regexp_match(def, 'where\s+"?([a-z_]+)"?\s*=\s*(public\.)?sha\s*\(', 'i'))[1]; end if;
  end if;
  if col is null then
    raise exception 'Could not auto-detect the groups passcode column. Set it manually in the update inside group_recover_set_passcode.';
  end if;
  raise notice 'self-service-recovery: passcode column detected as "%"', col;

  execute format($f$
    create or replace function public.group_recover_set_passcode(p_pin text, p_last text, p_new text)
    returns jsonb language plpgsql security definer set search_path=public,extensions as $body$
    declare gid uuid; nw text := btrim(coalesce(p_new,''));
    begin
      perform public.throttle_check();
      gid := public._recover_gid(p_pin, p_last);
      if gid is null then perform public.throttle_fail(); raise exception 'recovery failed' using errcode=%L; end if;
      if length(nw) < 6 then raise exception 'new passcode must be at least 6 characters'; end if;
      if lower(nw) = 'changeme123' then raise exception 'pick a different passcode'; end if;
      update public.groups set %I = public.sha(nw) where id = gid;
      perform public.throttle_clear();
      perform public.log_audit(gid, 'recover_reset', 'passcode reset via self-service recovery');
      return public.group_payload(gid);
    end $body$;
  $f$, '28000', col);
end $$;

-- 6b) side-effect-free probe so the app can detect the feature is installed ------
create or replace function public.recovery_available()
returns boolean language sql stable as $$ select true $$;

-- 7) expose to the public anon role (still gated by PIN+last name + throttle) -----
grant execute on function public.recovery_available()                       to anon;
grant execute on function public.group_set_pin(text,text)                   to anon;
grant execute on function public.group_recover(text,text)                   to anon;
grant execute on function public.group_recover_set_passcode(text,text,text) to anon;
