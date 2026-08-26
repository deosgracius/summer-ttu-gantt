-- ============================================================================
-- Self-service passcode recovery for GROUPS (not admin)
-- ============================================================================
-- Design: a group sets a 6-digit "recovery PIN" (stored as a one-way hash,
-- like the passcode). Ownership is later proved with:  PIN + a member's LAST NAME.
--   * Forgot passcode  -> group_recover(pin, last_name)             -> logs in
--   * Change passcode  -> group_recover_set_passcode(pin, last, new) -> sets new
-- Brute force is blunted by the existing per-IP throttle + the last-name factor.
--
-- STATUS: reviewed, NOT yet applied. Every referenced function is confirmed to
-- exist (resolve_group, group_payload, sha, throttle_check/fail/clear, log_audit)
-- EXCEPT the passcode COLUMN name in group_recover_set_passcode — marked ⚠️ below.
-- Confirm it against `\d public.groups` (or register_group / gantt_set_passcode)
-- before applying.
-- ============================================================================

-- 1) recovery PIN column (hashed) -------------------------------------------------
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
  if n <> 1 then return null; end if;          -- 0 = no match, >1 = ambiguous
  select distinct g.id into gid
    from public.groups g join public.members m on m.group_id = g.id
    where g.verify_pin = public.sha(p_pin) and public.last_name_norm(m.name) = lp;
  return gid;
end $$;

-- 4) let a signed-in group set/replace its recovery PIN (used at registration
--    and from Settings) — no need to touch register_group ------------------------
create or replace function public.group_set_pin(p text, p_pin text)
returns void language plpgsql security definer set search_path=public,extensions as $$
declare gid uuid;
begin
  gid := public.resolve_group(p);
  if gid is null then raise exception 'unauthorized' using errcode='28000'; end if;
  if p_pin !~ '^\d{6}$' then raise exception 'PIN must be exactly 6 digits'; end if;
  update public.groups set verify_pin = public.sha(p_pin) where id = gid;
end $$;

-- 5) RECOVERY LOGIN: PIN + last name -> the same payload login() returns ----------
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

-- 6) RECOVERY RESET: PIN + last name -> set a brand-new passcode ------------------
create or replace function public.group_recover_set_passcode(p_pin text, p_last text, p_new text)
returns jsonb language plpgsql security definer set search_path=public,extensions as $$
declare gid uuid; nw text := btrim(coalesce(p_new,''));
begin
  perform public.throttle_check();
  gid := public._recover_gid(p_pin, p_last);
  if gid is null then perform public.throttle_fail();
    raise exception 'recovery failed' using errcode='28000'; end if;
  if length(nw) < 6 then raise exception 'new passcode must be at least 6 characters'; end if;
  if lower(nw) = 'changeme123' then raise exception 'pick a different passcode'; end if;

  -- ⚠️ CONFIRM COLUMN: this is the one line that depends on your groups schema.
  -- Replace `passcode` with the actual column that stores sha(passcode) in your
  -- register_group / gantt_set_passcode functions if it differs.
  update public.groups set passcode = public.sha(nw) where id = gid;

  perform public.throttle_clear();
  perform public.log_audit(gid, 'recover_reset', 'passcode reset via self-service recovery');
  return public.group_payload(gid);
end $$;

-- 7) expose to the public anon role (still gated by PIN+last name + throttle) -----
grant execute on function public.group_set_pin(text,text)                 to anon;
grant execute on function public.group_recover(text,text)                 to anon;
grant execute on function public.group_recover_set_passcode(text,text,text) to anon;

-- ============================================================================
-- FRONTEND (added once this is applied):
--   apiSetPin(pass, pin)          -> rpc('group_set_pin', {p:pass, p_pin:pin})
--   apiRecover(pin, last)         -> rpc('group_recover', {p_pin:pin, p_last:last})
--   apiRecoverSetPass(pin,last,n) -> rpc('group_recover_set_passcode', {p_pin,p_last,p_new})
-- Flows:
--   * registration / Settings: capture a 6-digit PIN -> apiSetPin
--   * 2 wrong passcodes: show PIN + last-name box -> apiRecover -> apply() + sign in
--   * passcode === 'changeme123': show PIN + last-name -> then new passcode box
--                                 -> apiRecoverSetPass -> sign in with the new one
-- ============================================================================
