-- TalentBridge copilot: complete database install.
-- Run this whole file once in the Supabase SQL Editor (it is safe to run again).
-- Later sections deliberately replace earlier versions of the same functions, so the final state is the latest one.

-- ===== Tables, indexes and the CV intake function (store, replace, ignore duplicates) (rc_schema.sql) =====
-- RC project: recruiter copilot tables (prefix rc_). Safe to run more than once.

create table if not exists rc_candidates (
  id bigint generated always as identity primary key,
  candidate_key text not null unique,          -- lower(email), or 'name:' + lower(full name) when no email
  full_name text not null,
  email text, phone text, city text, country text,
  languages jsonb not null default '[]',       -- [{"language":"Arabic","level":"native"}]
  skills jsonb not null default '[]',          -- [{"name":"GoHighLevel","years":4}]
  years_total numeric,
  current_title text, summary text,
  cv_text text,                                -- full text of the CV
  cv_date text,                                -- 'YYYY-MM', newest CV wins
  source_file text,                            -- the CV file this record came from
  read_method text not null default 'text',    -- text | ocr
  needs_review boolean not null default false,
  review_reason text,
  status text not null default 'active',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table if not exists rc_cv_files (
  id bigint generated always as identity primary key,
  file_name text not null unique,
  candidate_key text,
  candidate_id bigint references rc_candidates(id) on delete set null,
  status text not null,                        -- current | superseded | duplicate | older_ignored | unreadable
  read_method text,
  needs_review boolean not null default false,
  note text,
  cv_date text,
  processed_at timestamptz not null default now()
);

create table if not exists rc_roles (
  id bigint generated always as identity primary key,
  title text, client_company text, client_name text, client_email text,
  jd_markdown text,
  requirements jsonb not null default '{}',
  transcript text,
  status text not null default 'pending_approval',  -- pending_approval | open | rejected | closed
  slack_channel text, slack_ts text, approved_by text,
  created_at timestamptz not null default now(),
  approved_at timestamptz
);

create table if not exists rc_shortlists (
  id bigint generated always as identity primary key,
  role_id bigint not null references rc_roles(id) on delete cascade,
  candidate_id bigint not null references rc_candidates(id),
  score int, reason text, cv_file text,
  stage text not null default 'Shortlisted',   -- Shortlisted | Approved | Contacted | Replied | Interview | Placed | Rejected
  ghl_contact_id text, ghl_opportunity_id text,
  approved_by text, approved_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (role_id, candidate_id)
);

create table if not exists rc_outreach (
  id bigint generated always as identity primary key,
  shortlist_id bigint not null references rc_shortlists(id) on delete cascade,
  step int not null,
  send_at timestamptz not null,
  sent_at timestamptz,
  status text not null default 'pending',      -- pending | sent | stopped | failed
  subject text, body text,
  unique (shortlist_id, step)
);

create table if not exists rc_test_runs (
  id bigint generated always as identity primary key,
  run_id text not null,
  question_no int not null,
  question text, expected jsonb, bot_answer text,
  passed boolean, details text,
  created_at timestamptz not null default now()
);

-- Atomic "new CV arrives" logic: insert / replace by newer CV / ignore duplicates and older versions.
create or replace function rc_upsert_candidate(p jsonb) returns jsonb
language plpgsql as $$
declare
  ex rc_candidates%rowtype;
  new_date text := coalesce(nullif(p->>'cv_date',''), to_char(now(),'YYYY-MM'));
  cid bigint;
  act text;
begin
  -- one CV per person at a time: concurrent uploads of the same person wait for each other
  perform pg_advisory_xact_lock(hashtext(coalesce(p->>'candidate_key','')));
  select * into ex from rc_candidates where candidate_key = p->>'candidate_key';

  if not found then
    insert into rc_candidates (candidate_key, full_name, email, phone, city, country, languages, skills, years_total,
                               current_title, summary, cv_text, cv_date, source_file, read_method, needs_review, review_reason)
    values (p->>'candidate_key', p->>'full_name', nullif(p->>'email',''), nullif(p->>'phone',''), p->>'city', p->>'country',
            coalesce(p->'languages','[]'::jsonb), coalesce(p->'skills','[]'::jsonb), nullif(p->>'years_total','')::numeric,
            p->>'current_title', p->>'summary', p->>'cv_text', new_date, p->>'file_name',
            coalesce(p->>'read_method','text'), coalesce((p->>'needs_review')::boolean,false), p->>'review_reason')
    returning id into cid;
    act := 'inserted';

  elsif ex.source_file = p->>'file_name' or new_date > ex.cv_date then
    update rc_cv_files set status = 'superseded' where candidate_id = ex.id and status = 'current';
    update rc_candidates set
      full_name = p->>'full_name', email = nullif(p->>'email',''), phone = nullif(p->>'phone',''),
      city = p->>'city', country = p->>'country',
      languages = coalesce(p->'languages','[]'::jsonb), skills = coalesce(p->'skills','[]'::jsonb),
      years_total = nullif(p->>'years_total','')::numeric, current_title = p->>'current_title', summary = p->>'summary',
      cv_text = p->>'cv_text', cv_date = new_date, source_file = p->>'file_name',
      read_method = coalesce(p->>'read_method','text'),
      needs_review = coalesce((p->>'needs_review')::boolean,false), review_reason = p->>'review_reason',
      updated_at = now()
    where id = ex.id;
    cid := ex.id;
    act := 'replaced';

  elsif new_date = ex.cv_date then
    cid := ex.id; act := 'duplicate';
  else
    cid := ex.id; act := 'older_ignored';
  end if;

  insert into rc_cv_files (file_name, candidate_key, candidate_id, status, read_method, needs_review, note, cv_date)
  values (p->>'file_name', p->>'candidate_key', cid,
          case when act in ('inserted','replaced') then 'current' else act end,
          coalesce(p->>'read_method','text'), coalesce((p->>'needs_review')::boolean,false), p->>'review_reason', new_date)
  on conflict (file_name) do update set
    candidate_key = excluded.candidate_key, candidate_id = excluded.candidate_id, status = excluded.status,
    read_method = excluded.read_method, needs_review = excluded.needs_review, note = excluded.note,
    cv_date = excluded.cv_date, processed_at = now();

  return jsonb_build_object('action', act, 'candidate_id', cid);
end $$;

-- Lock the tables: only the service key (n8n and the portal server) can read or write.
alter table rc_candidates enable row level security;
alter table rc_cv_files   enable row level security;
alter table rc_roles      enable row level security;
alter table rc_shortlists enable row level security;
alter table rc_outreach   enable row level security;
alter table rc_test_runs  enable row level security;

-- ===== One-call data loader for the search engine (rc_search_data.sql) =====
-- One call that returns everything the search engine needs (55 candidates + flagged files).
create or replace function rc_search_data() returns jsonb
language sql stable as $$
  select jsonb_build_object(
    'candidates', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', id, 'full_name', full_name, 'city', city, 'country', country, 'years_total', years_total,
        'current_title', current_title, 'skills', skills, 'languages', languages, 'source_file', source_file,
        'read_method', read_method, 'needs_review', needs_review, 'review_reason', review_reason,
        'cv_date', cv_date, 'cv_text', cv_text) order by full_name)
      from rc_candidates where status = 'active'), '[]'::jsonb),
    'files', coalesce((
      select jsonb_agg(jsonb_build_object(
        'file_name', file_name, 'status', status, 'note', note, 'read_method', read_method, 'needs_review', needs_review)
        order by file_name)
      from rc_cv_files where status = 'unreadable' or needs_review), '[]'::jsonb)
  );
$$;

-- ===== Job description approval and shortlist functions (rc_approvals.sql) =====
-- RC-2B: atomic, double-click-safe approval functions.

-- Approve or reject a job description (only works while it is pending).
create or replace function rc_decide_role(p_role_id bigint, p_decision text, p_user text) returns jsonb
language plpgsql as $$
declare r rc_roles%rowtype;
begin
  update rc_roles
     set status = case when p_decision = 'approve' then 'open' else 'rejected' end,
         approved_by = p_user, approved_at = now()
   where id = p_role_id and status = 'pending_approval'
  returning * into r;
  if not found then return jsonb_build_object('changed', false); end if;
  return jsonb_build_object('changed', true, 'role', to_jsonb(r));
end $$;

-- Save the top candidates of a role as its shortlist and return them with names.
create or replace function rc_save_shortlist(p_role_id bigint, p_results jsonb) returns jsonb
language plpgsql as $$
declare out jsonb;
begin
  insert into rc_shortlists (role_id, candidate_id, score, reason, cv_file)
  select p_role_id, (r->>'candidate_id')::bigint, (r->>'score')::int, r->>'reason', r->>'cv_file'
    from jsonb_array_elements(coalesce(p_results, '[]'::jsonb)) r
  on conflict (role_id, candidate_id) do update
     set score = excluded.score, reason = excluded.reason, cv_file = excluded.cv_file, updated_at = now()
   where rc_shortlists.stage = 'Shortlisted';

  select coalesce(jsonb_agg(jsonb_build_object(
           'shortlist_id', s.id, 'candidate_id', s.candidate_id, 'full_name', c.full_name,
           'score', s.score, 'reason', s.reason, 'cv_file', s.cv_file, 'stage', s.stage)
         order by s.score desc, c.full_name), '[]'::jsonb)
    into out
    from rc_shortlists s join rc_candidates c on c.id = s.candidate_id
   where s.role_id = p_role_id
     and s.candidate_id in (select (r->>'candidate_id')::bigint from jsonb_array_elements(coalesce(p_results, '[]'::jsonb)) r);
  return jsonb_build_object('rows', out);
end $$;

-- Approve one candidate (p_shortlist_id) or all still-waiting candidates (null) of a role.
create or replace function rc_approve_shortlist(p_role_id bigint, p_shortlist_id bigint, p_user text) returns jsonb
language plpgsql as $$
declare res jsonb;
begin
  with upd as (
    update rc_shortlists s
       set stage = 'Approved', approved_by = p_user, approved_at = now(), updated_at = now()
     where s.role_id = p_role_id and s.stage = 'Shortlisted' and (p_shortlist_id is null or s.id = p_shortlist_id)
    returning s.id, s.candidate_id)
  select jsonb_build_object('count', count(*), 'names', coalesce(jsonb_agg(c.full_name order by c.full_name), '[]'::jsonb))
    into res
    from upd join rc_candidates c on c.id = upd.candidate_id;
  return res;
end $$;

-- ===== Outreach sequence functions (first version) (rc_outreach.sql) =====
-- RC-3: outreach email sequence, driven by the database. Safe to run more than once.
alter table rc_outreach
  add column if not exists thread_id text,
  add column if not exists message_id text,
  add column if not exists to_email text;

-- 1) Create the sequence steps for newly approved candidates and return the current state of every
--    candidate in outreach: who has a thread, how many emails were sent, and what is due next.
create or replace function rc_outreach_prepare(p_delays int[]) returns jsonb
language plpgsql as $$
declare out jsonb;
begin
  insert into rc_outreach (shortlist_id, step, send_at)
  select s.id, d.step, now() + make_interval(mins => d.delay)
    from rc_shortlists s
   cross join lateral (select u.ord::int as step, u.delay
                         from unnest(p_delays) with ordinality as u(delay, ord)) d
   where s.stage = 'Approved'
     and not exists (select 1 from rc_outreach o where o.shortlist_id = s.id)
  on conflict (shortlist_id, step) do nothing;

  select coalesce(jsonb_agg(to_jsonb(x) order by x.shortlist_id), '[]'::jsonb) into out
  from (
    select s.id as shortlist_id, s.cv_file, c.full_name, c.email, r.title, r.client_company,
           (select o.thread_id  from rc_outreach o where o.shortlist_id = s.id and o.thread_id  is not null order by o.step limit 1) as thread_id,
           (select o.message_id from rc_outreach o where o.shortlist_id = s.id and o.message_id is not null order by o.step limit 1) as first_message_id,
           (select count(*) from rc_outreach o where o.shortlist_id = s.id and o.status = 'sent') as sent_count,
           n.id as next_outreach_id, n.step as next_step, (n.send_at <= now()) as due
      from rc_shortlists s
      join rc_candidates c on c.id = s.candidate_id
      join rc_roles r on r.id = s.role_id
      left join lateral (select o.id, o.step, o.send_at from rc_outreach o
                          where o.shortlist_id = s.id and o.status = 'pending' order by o.step limit 1) n on true
     where s.stage in ('Approved', 'Contacted')
  ) x
  where x.thread_id is not null or x.next_outreach_id is not null;
  return jsonb_build_object('rows', out);
end $$;

-- 2) Record that an email was sent; the candidate becomes "Contacted".
create or replace function rc_outreach_mark_sent(p_outreach_id bigint, p_thread text, p_message text, p_to text, p_subject text, p_body text) returns jsonb
language plpgsql as $$
declare sid bigint;
begin
  update rc_outreach
     set status = 'sent', sent_at = now(), thread_id = coalesce(p_thread, thread_id), message_id = coalesce(p_message, message_id),
         to_email = p_to, subject = p_subject, body = p_body
   where id = p_outreach_id and status = 'pending'
  returning shortlist_id into sid;
  if sid is not null then
    update rc_shortlists set stage = 'Contacted', updated_at = now() where id = sid and stage = 'Approved';
  end if;
  return jsonb_build_object('ok', sid is not null);
end $$;

-- 3) The candidate replied: stop the sequence.
create or replace function rc_mark_replied(p_shortlist_id bigint) returns jsonb
language plpgsql as $$
declare changed boolean;
begin
  update rc_shortlists set stage = 'Replied', updated_at = now()
   where id = p_shortlist_id and stage in ('Approved', 'Contacted');
  changed := found;
  update rc_outreach set status = 'stopped' where shortlist_id = p_shortlist_id and status = 'pending';
  return jsonb_build_object('changed', changed);
end $$;

-- ===== Portal helpers: mark a scanned CV as checked / flag it again (rc_portal.sql) =====
-- Portal helpers: a recruiter can mark a scanned CV as checked (or flag it again).
create or replace function rc_mark_checked(p_candidate_id bigint, p_user text) returns jsonb
language plpgsql as $$
declare n int;
begin
  update rc_candidates
     set needs_review = false,
         review_reason = 'Checked by ' || coalesce(p_user, 'a recruiter') || ' on ' || to_char(now(), 'YYYY-MM-DD'),
         updated_at = now()
   where id = p_candidate_id and needs_review;
  get diagnostics n = row_count;
  update rc_cv_files
     set needs_review = false,
         note = 'Checked by ' || coalesce(p_user, 'a recruiter') || ' on ' || to_char(now(), 'YYYY-MM-DD')
   where candidate_id = p_candidate_id and needs_review;
  return jsonb_build_object('changed', n > 0);
end $$;

create or replace function rc_flag_for_review(p_candidate_id bigint) returns jsonb
language plpgsql as $$
declare n int;
begin
  update rc_candidates
     set needs_review = true,
         review_reason = 'Image-only scan - text was read by OCR, please check the details',
         updated_at = now()
   where id = p_candidate_id and read_method = 'ocr' and not needs_review;
  get diagnostics n = row_count;
  update rc_cv_files
     set needs_review = true, note = 'Image-only scan - text was read by OCR, please check the details'
   where candidate_id = p_candidate_id and status = 'current' and read_method = 'ocr' and not needs_review;
  return jsonb_build_object('changed', n > 0);
end $$;

-- ===== Shortlist and outreach functions that also return email, phone and role (for GoHighLevel) (rc_release_sql.sql) =====
-- Release: both functions now return what the GoHighLevel webhook needs (email, phone, role title).
create or replace function rc_save_shortlist(p_role_id bigint, p_results jsonb) returns jsonb
language plpgsql as $$
declare out jsonb;
begin
  insert into rc_shortlists (role_id, candidate_id, score, reason, cv_file)
  select p_role_id, (r->>'candidate_id')::bigint, (r->>'score')::int, r->>'reason', r->>'cv_file'
    from jsonb_array_elements(coalesce(p_results, '[]'::jsonb)) r
  on conflict (role_id, candidate_id) do update
     set score = excluded.score, reason = excluded.reason, cv_file = excluded.cv_file, updated_at = now()
   where rc_shortlists.stage = 'Shortlisted';

  select coalesce(jsonb_agg(jsonb_build_object(
           'shortlist_id', s.id, 'candidate_id', s.candidate_id, 'full_name', c.full_name, 'email', c.email, 'phone', c.phone,
           'role', ro.title, 'score', s.score, 'reason', s.reason, 'cv_file', s.cv_file, 'stage', s.stage)
         order by s.score desc, c.full_name), '[]'::jsonb)
    into out
    from rc_shortlists s join rc_candidates c on c.id = s.candidate_id join rc_roles ro on ro.id = s.role_id
   where s.role_id = p_role_id
     and s.candidate_id in (select (r->>'candidate_id')::bigint from jsonb_array_elements(coalesce(p_results, '[]'::jsonb)) r);
  return jsonb_build_object('rows', out);
end $$;

create or replace function rc_outreach_prepare(p_delays int[]) returns jsonb
language plpgsql as $$
declare out jsonb;
begin
  insert into rc_outreach (shortlist_id, step, send_at)
  select s.id, d.step, now() + make_interval(mins => d.delay)
    from rc_shortlists s
   cross join lateral (select u.ord::int as step, u.delay
                         from unnest(p_delays) with ordinality as u(delay, ord)) d
   where s.stage = 'Approved'
     and not exists (select 1 from rc_outreach o where o.shortlist_id = s.id)
  on conflict (shortlist_id, step) do nothing;

  select coalesce(jsonb_agg(to_jsonb(x) order by x.shortlist_id), '[]'::jsonb) into out
  from (
    select s.id as shortlist_id, s.cv_file, c.full_name, c.email, c.phone, r.title, r.client_company,
           (select o.thread_id  from rc_outreach o where o.shortlist_id = s.id and o.thread_id  is not null order by o.step limit 1) as thread_id,
           (select o.message_id from rc_outreach o where o.shortlist_id = s.id and o.message_id is not null order by o.step limit 1) as first_message_id,
           (select count(*) from rc_outreach o where o.shortlist_id = s.id and o.status = 'sent') as sent_count,
           n.id as next_outreach_id, n.step as next_step, (n.send_at <= now()) as due
      from rc_shortlists s
      join rc_candidates c on c.id = s.candidate_id
      join rc_roles r on r.id = s.role_id
      left join lateral (select o.id, o.step, o.send_at from rc_outreach o
                          where o.shortlist_id = s.id and o.status = 'pending' order by o.step limit 1) n on true
     where s.stage in ('Approved', 'Contacted')
  ) x
  where x.thread_id is not null or x.next_outreach_id is not null;
  return jsonb_build_object('rows', out);
end $$;

-- ===== Approve function that also returns the approved candidates (for GoHighLevel) (rc_approvals_v2.sql) =====
-- Replaces rc_approve_shortlist so it also returns the approved candidates' details (for the GoHighLevel webhook).
create or replace function rc_approve_shortlist(p_role_id bigint, p_shortlist_id bigint, p_user text) returns jsonb
language plpgsql as $$
declare res jsonb;
begin
  with upd as (
    update rc_shortlists s
       set stage = 'Approved', approved_by = p_user, approved_at = now(), updated_at = now()
     where s.role_id = p_role_id and s.stage = 'Shortlisted' and (p_shortlist_id is null or s.id = p_shortlist_id)
    returning s.id, s.candidate_id, s.role_id, s.score, s.cv_file)
  select jsonb_build_object(
           'count', count(*),
           'names', coalesce(jsonb_agg(c.full_name order by c.full_name), '[]'::jsonb),
           'candidates', coalesce(jsonb_agg(jsonb_build_object(
               'shortlist_id', upd.id, 'full_name', c.full_name, 'email', c.email, 'phone', c.phone,
               'role', r.title, 'score', upd.score, 'cv_file', upd.cv_file) order by c.full_name), '[]'::jsonb))
    into res
    from upd join rc_candidates c on c.id = upd.candidate_id join rc_roles r on r.id = upd.role_id;
  return res;
end $$;

-- ===== Final reply detection support and bounce handling (rc_release_sql_2.sql) =====
-- Release 2: reply detection needs to know which messages in a thread were sent by us, and a bounce must stop the sequence.
create or replace function rc_outreach_prepare(p_delays int[]) returns jsonb
language plpgsql as $$
declare out jsonb;
begin
  insert into rc_outreach (shortlist_id, step, send_at)
  select s.id, d.step, now() + make_interval(mins => d.delay)
    from rc_shortlists s
   cross join lateral (select u.ord::int as step, u.delay
                         from unnest(p_delays) with ordinality as u(delay, ord)) d
   where s.stage = 'Approved'
     and not exists (select 1 from rc_outreach o where o.shortlist_id = s.id)
  on conflict (shortlist_id, step) do nothing;

  select coalesce(jsonb_agg(to_jsonb(x) order by x.shortlist_id), '[]'::jsonb) into out
  from (
    select s.id as shortlist_id, s.cv_file, c.full_name, c.email, c.phone, r.title, r.client_company,
           (select o.thread_id  from rc_outreach o where o.shortlist_id = s.id and o.thread_id  is not null order by o.step limit 1) as thread_id,
           (select o.message_id from rc_outreach o where o.shortlist_id = s.id and o.message_id is not null order by o.step limit 1) as first_message_id,
           (select coalesce(jsonb_agg(o.message_id), '[]'::jsonb) from rc_outreach o where o.shortlist_id = s.id and o.message_id is not null) as sent_message_ids,
           (select count(*) from rc_outreach o where o.shortlist_id = s.id and o.status = 'sent') as sent_count,
           n.id as next_outreach_id, n.step as next_step, (n.send_at <= now()) as due
      from rc_shortlists s
      join rc_candidates c on c.id = s.candidate_id
      join rc_roles r on r.id = s.role_id
      left join lateral (select o.id, o.step, o.send_at from rc_outreach o
                          where o.shortlist_id = s.id and o.status = 'pending' order by o.step limit 1) n on true
     where s.stage in ('Approved', 'Contacted')
  ) x
  where x.thread_id is not null or x.next_outreach_id is not null;
  return jsonb_build_object('rows', out);
end $$;

-- The email bounced: stop the remaining steps. "changed" is true only the first time, so Slack is told once.
create or replace function rc_mark_bounced(p_shortlist_id bigint) returns jsonb
language plpgsql as $$
declare n int;
begin
  update rc_outreach set status = 'stopped' where shortlist_id = p_shortlist_id and status = 'pending';
  get diagnostics n = row_count;
  return jsonb_build_object('changed', n > 0);
end $$;
