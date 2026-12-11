-- Personal Study backend (study.html — the standalone /study app).
-- One account per person, each with their OWN passcode (separate from the group
-- Gantt passcode). Gated SECURITY DEFINER RPCs only; RLS on with no policies, so
-- the tables are reachable only through these functions (same gateway pattern as
-- the Gantt app). Applied as migration `personal_study_accounts`.
--
-- Supersedes the old group-based per-member study schema (study_plans + the
-- gantt_study_* RPCs), which this migration drops.

drop function if exists public.gantt_study_load(text, text);
drop function if exists public.gantt_study_save(text, text, jsonb);
drop table if exists public.study_plans cascade;

create table if not exists public.study_users (
  id uuid primary key default gen_random_uuid(),
  display_name text not null,
  passcode_hash text not null unique,
  pin_hash text,
  data jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
alter table public.study_users enable row level security;

-- Starter codes: let a specific person claim a pre-built plan at signup.
-- Seeded with the owner's 7-month engineering plan (init = {"planKind":"eng"});
-- the app renders that baked-in plan for accounts flagged planKind="eng".
-- Everyone else signs up without a code and gets a blank personal planner.
create table if not exists public.study_starters (
  code_hash text primary key,
  label text,
  init jsonb not null default '{}'::jsonb
);
alter table public.study_starters enable row level security;

create or replace function public.resolve_study(p text)
returns uuid language sql stable security definer set search_path=public as $$
  select id from public.study_users where passcode_hash = public.sha(p) limit 1
$$;

create or replace function public.study_available()
returns boolean language sql stable security definer set search_path=public as $$ select true $$;

-- Sign up: name + own passcode (+ optional recovery PIN + optional starter code).
create or replace function public.study_signup(p_name text, p_pass text, p_pin text default '', p_code text default '')
returns jsonb language plpgsql security definer set search_path=public as $$
declare nm text; pc text; pn text; d jsonb; stn jsonb; uid uuid;
begin
  nm := btrim(coalesce(p_name,''));
  pc := coalesce(p_pass,'');
  pn := btrim(coalesce(p_pin,''));
  if char_length(nm) < 1 then return jsonb_build_object('ok',false,'error','Enter your name.'); end if;
  if char_length(nm) > 60 then return jsonb_build_object('ok',false,'error','That name is too long.'); end if;
  if char_length(pc) < 6 then return jsonb_build_object('ok',false,'error','Passcode must be at least 6 characters.'); end if;
  if exists(select 1 from public.study_users where passcode_hash = public.sha(pc)) then
    return jsonb_build_object('ok',false,'error','That passcode is taken — pick another.');
  end if;
  if pn <> '' and pn !~ '^\d{4,8}$' then return jsonb_build_object('ok',false,'error','Recovery PIN must be 4-8 digits.'); end if;
  d := jsonb_build_object('planKind','custom','progress', jsonb_build_object('days','{}'::jsonb,'done','{}'::jsonb));
  if coalesce(p_code,'') <> '' then
    select init into stn from public.study_starters where code_hash = public.sha(p_code);
    if stn is null then return jsonb_build_object('ok',false,'error','That starter code is not valid.'); end if;
    d := d || stn;
  end if;
  insert into public.study_users(display_name, passcode_hash, pin_hash, data)
    values (nm, public.sha(pc), case when pn='' then null else public.sha(pn) end, d)
    returning id into uid;
  return jsonb_build_object('ok',true,'name',nm,'data',d);
end $$;

-- Log in with the account passcode.
create or replace function public.study_login(p text)
returns jsonb language plpgsql security definer set search_path=public as $$
declare r public.study_users%rowtype;
begin
  select * into r from public.study_users where passcode_hash = public.sha(coalesce(p,'')) limit 1;
  if not found then return jsonb_build_object('ok',false,'error','Incorrect passcode.'); end if;
  return jsonb_build_object('ok',true,'name',r.display_name,'data',r.data);
end $$;

-- Save this account's data.
create or replace function public.study_save(p text, p_data jsonb)
returns jsonb language plpgsql security definer set search_path=public as $$
declare uid uuid;
begin
  uid := public.resolve_study(p);
  if uid is null then return jsonb_build_object('ok',false,'error','Not signed in.'); end if;
  if p_data is null or jsonb_typeof(p_data) <> 'object' then return jsonb_build_object('ok',false,'error','Bad data.'); end if;
  if pg_column_size(p_data) > 500000 then return jsonb_build_object('ok',false,'error','Too much data to save.'); end if;
  update public.study_users set data = p_data, updated_at = now() where id = uid;
  return jsonb_build_object('ok',true);
end $$;

-- Recover: prove it's you with your PIN + your name, then set a new passcode.
create or replace function public.study_recover(p_pin text, p_name text, p_newpass text)
returns jsonb language plpgsql security definer set search_path=public as $$
declare r public.study_users%rowtype; np text;
begin
  np := coalesce(p_newpass,'');
  if char_length(np) < 6 then return jsonb_build_object('ok',false,'error','New passcode must be at least 6 characters.'); end if;
  select * into r from public.study_users
    where pin_hash = public.sha(coalesce(p_pin,'')) and lower(display_name) = lower(btrim(coalesce(p_name,''))) limit 1;
  if not found then return jsonb_build_object('ok',false,'error','That PIN and name did not match an account.'); end if;
  if exists(select 1 from public.study_users where passcode_hash = public.sha(np) and id <> r.id) then
    return jsonb_build_object('ok',false,'error','That passcode is taken — pick another.');
  end if;
  update public.study_users set passcode_hash = public.sha(np), updated_at = now() where id = r.id;
  return jsonb_build_object('ok',true,'name',r.display_name,'data',r.data);
end $$;

grant execute on function public.study_available() to anon;
grant execute on function public.study_signup(text,text,text,text) to anon;
grant execute on function public.study_login(text) to anon;
grant execute on function public.study_save(text,jsonb) to anon;
grant execute on function public.study_recover(text,text,text) to anon;

-- Owner's 7-month plan claim code (claims the baked-in engineering plan at signup).
-- The code string itself is kept out of the repo; only its hash lives here.
insert into public.study_starters(code_hash, label, init)
  values (public.sha('DEO-7MONTH-PLAN'), 'Owner 7-month engineering plan', '{"planKind":"eng"}'::jsonb)
  on conflict (code_hash) do update set init = excluded.init, label = excluded.label;

notify pgrst, 'reload schema';
