-- The Private Game: database structure and rules.
-- Questions, player names and starting PINs are NOT in this file. They are
-- loaded separately and never belong in this repository.
--
-- Security model:
--   * Every table has row-level security on with no policies, so the public
--     key cannot read or write any table.
--   * The page can only call the granted functions at the bottom. Each checks
--     a session token. Nobody receives the other player's answers until both
--     players have locked theirs in.

create extension if not exists pgcrypto;

create table tpg_players (
  id           int primary key check (id in (1, 2)),
  name         text not null,
  pin_hash     text not null,
  must_change  boolean not null default true,
  failed       int not null default 0,
  locked_until timestamptz,
  submitted_at timestamptz,
  final_options jsonb,        -- built when both players have locked in
  final_choice int
);

create table tpg_sessions (
  token      uuid primary key default gen_random_uuid(),
  player_id  int not null references tpg_players(id) on delete cascade,
  expires_at timestamptz not null default now() + interval '1 hour'
);

create table tpg_rounds (
  id    int primary key,
  name  text not null,
  blurb text not null
);

-- options:   [{"t": "what the player sees", "x": "fragment for the finale"}]
-- own_tpl:   finale wording when you gave the answer
-- their_tpl: finale wording when your partner gave the answer
-- Tokens: {P} partner's name, {x} fragment, {my} {me} {I} {am} the speaker.
create table tpg_questions (
  id        int primary key,
  round_id  int not null references tpg_rounds(id),
  body      text not null,
  options   jsonb not null,
  own_tpl   text,
  their_tpl text
);

create table tpg_answers (
  player_id   int not null references tpg_players(id) on delete cascade,
  question_id int not null references tpg_questions(id) on delete cascade,
  choice      int,            -- null means the player passed
  primary key (player_id, question_id)
);

alter table tpg_players   enable row level security;
alter table tpg_sessions  enable row level security;
alter table tpg_rounds    enable row level security;
alter table tpg_questions enable row level security;
alter table tpg_answers   enable row level security;
revoke all on tpg_players, tpg_sessions, tpg_rounds, tpg_questions, tpg_answers
  from public, anon, authenticated;

-- ---------------------------------------------------------------- helpers

create function tpg_player(p_token uuid, p_allow_starting_pin boolean default false)
returns tpg_players language plpgsql security definer set search_path = public, extensions as $$
declare p tpg_players;
begin
  update tpg_sessions set expires_at = now() + interval '1 hour'
   where token = p_token and expires_at > now();
  if not found then raise exception 'SESSION_EXPIRED'; end if;
  select pl.* into p from tpg_sessions s join tpg_players pl on pl.id = s.player_id
   where s.token = p_token;
  if p.must_change and not p_allow_starting_pin then
    raise exception 'PIN_CHANGE_REQUIRED';
  end if;
  return p;
end $$;

create function tpg_fill(p_tpl text, p_x text, p_partner text, p_own boolean)
returns text language sql immutable set search_path = public as $$
  select replace(replace(replace(replace(replace(replace(p_tpl,
    '{x}', p_x), '{P}', p_partner),
    '{my}', case when p_own then 'my' else 'their' end),
    '{me}', case when p_own then 'me' else 'them' end),
    '{I}',  case when p_own then 'I'  else 'they' end),
    '{am}', case when p_own then 'am' else 'are' end);
$$;

-- One finale option per round, drawn from what the two players answered.
-- Shared answers come first; otherwise rounds alternate between the player's
-- own answers and their partner's.
create function tpg_build_final(p_player int)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare partner tpg_players; res jsonb; extra text;
begin
  select * into partner from tpg_players where id = 3 - p_player;
  with mine as (
    select q.*, a.choice from tpg_questions q
      join tpg_answers a on a.question_id = q.id and a.player_id = p_player
     where a.choice is not null
  ), theirs as (
    select q.*, a.choice from tpg_questions q
      join tpg_answers a on a.question_id = q.id and a.player_id = partner.id
     where a.choice is not null
  ), cand as (
    select m.round_id, m.id,
           tpg_fill(m.own_tpl, m.options->m.choice->>'x', partner.name, true) as t,
           case when t.choice = m.choice then 'both' else 'own' end as src
      from mine m left join theirs t on t.id = m.id
     where m.own_tpl is not null and m.options->m.choice->>'x' is not null
    union all
    select t.round_id, t.id,
           tpg_fill(t.their_tpl, t.options->t.choice->>'x', partner.name, false), 'partner'
      from theirs t left join mine m on m.id = t.id
     where t.their_tpl is not null and t.options->t.choice->>'x' is not null
       and m.choice is distinct from t.choice
  ), ranked as (
    select *, row_number() over (partition by round_id order by
        (src = 'both') desc,
        (src = case when (round_id + p_player) % 2 = 0 then 'own' else 'partner' end) desc,
        random()) as n
      from cand
  )
  select coalesce(jsonb_agg(jsonb_build_object('t', t, 'src', src, 'round', round_id)
                            order by round_id), '[]')
    into res from ranked where n = 1;
  -- Only needed if someone passed on nearly everything.
  foreach extra in array array['{P}, exactly as they are', 'Everything we have built so far',
                               'Still choosing each other', 'Whatever comes next for us'] loop
    exit when jsonb_array_length(res) >= 4;
    res := res || jsonb_build_object('t', replace(extra, '{P}', partner.name), 'src', 'extra');
  end loop;
  return res;
end $$;

-- ---------------------------------------------------------------- login

-- Five wrong PINs locks that player for 15 minutes.
create function tpg_login(p_player int, p_pin text)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare p tpg_players; t uuid;
begin
  select * into p from tpg_players where id = p_player for update;
  if p.id is null then return json_build_object('error', 'PIN not recognised'); end if;
  if p.locked_until > now() then
    return json_build_object('error', 'Too many attempts. Try again after ' ||
      to_char(p.locked_until at time zone 'Europe/London', 'HH24:MI'));
  end if;
  if p.pin_hash <> crypt(coalesce(p_pin, ''), p.pin_hash) then
    update tpg_players
       set failed = case when failed >= 4 then 0 else failed + 1 end,
           locked_until = case when failed >= 4 then now() + interval '15 minutes' end
     where id = p.id;
    return json_build_object('error', 'PIN not recognised');
  end if;
  update tpg_players set failed = 0, locked_until = null where id = p.id;
  delete from tpg_sessions where expires_at < now();
  insert into tpg_sessions (player_id) values (p.id) returning token into t;
  return json_build_object('token', t, 'must_change', p.must_change);
end $$;

create function tpg_change_pin(p_token uuid, p_pin text)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare p tpg_players;
begin
  p := tpg_player(p_token, true);
  if coalesce(p_pin, '') !~ '^[0-9]{6}$' then
    return json_build_object('error', 'Your PIN needs six digits');
  end if;
  if p_pin ~ '^(\d)\1{5}$' or strpos('01234567890', p_pin) > 0 or strpos('09876543210', p_pin) > 0 then
    return json_build_object('error', 'Too easy to guess. Try another');
  end if;
  if p.pin_hash = crypt(p_pin, p.pin_hash) then
    return json_build_object('error', 'Choose a different PIN from your current one');
  end if;
  update tpg_players set pin_hash = crypt(p_pin, gen_salt('bf', 10)), must_change = false
   where id = p.id;
  delete from tpg_sessions where player_id = p.id and token <> p_token;
  return json_build_object('ok', true);
end $$;

create function tpg_logout(p_token uuid)
returns void language sql security definer set search_path = public, extensions as $$
  delete from tpg_sessions where token = p_token;
$$;

-- ---------------------------------------------------------------- play

create function tpg_state(p_token uuid)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare p tpg_players; o tpg_players; revealed boolean; finished boolean;
begin
  p := tpg_player(p_token);
  select * into o from tpg_players where id = 3 - p.id;
  revealed := p.submitted_at is not null and o.submitted_at is not null;
  finished := p.final_choice is not null and o.final_choice is not null;
  return json_build_object(
    'me', p.name, 'partner', o.name, 'player', p.id,
    'submitted', p.submitted_at is not null,
    'partner_submitted', o.submitted_at is not null,
    'revealed', revealed,
    'rounds', (select json_agg(json_build_object('id', id, 'name', name, 'blurb', blurb) order by id)
                 from tpg_rounds),
    'questions', (select json_agg(json_build_object(
          'id', q.id, 'round', q.round_id,
          'body', replace(q.body, '{P}', o.name),
          'options', (select json_agg(replace(e.v->>'t', '{P}', o.name) order by e.n)
                        from jsonb_array_elements(q.options) with ordinality e(v, n)),
          'answered', a.question_id is not null, 'choice', a.choice,
          'partner_choice', case when revealed then b.choice end) order by q.id)
        from tpg_questions q
        left join tpg_answers a on a.question_id = q.id and a.player_id = p.id
        left join tpg_answers b on b.question_id = q.id and b.player_id = o.id),
    'final_options', case when revealed then p.final_options end,
    'final_choice', p.final_choice,
    'partner_final_done', revealed and o.final_choice is not null,
    'partner_final', case when finished then o.final_options->o.final_choice->>'t' end);
end $$;

create function tpg_answer(p_token uuid, p_question int, p_choice int)
returns void language plpgsql security definer set search_path = public, extensions as $$
declare p tpg_players; n int;
begin
  p := tpg_player(p_token);
  perform 1 from tpg_players where id = p.id and submitted_at is null for update;
  if not found then raise exception 'Your answers are already locked in'; end if;
  select jsonb_array_length(options) into n from tpg_questions where id = p_question;
  if n is null or p_choice < 0 or p_choice >= n then raise exception 'Unknown answer'; end if;
  insert into tpg_answers values (p.id, p_question, p_choice)
  on conflict (player_id, question_id) do update set choice = excluded.choice;
end $$;

create function tpg_submit(p_token uuid)
returns void language plpgsql security definer set search_path = public, extensions as $$
declare p tpg_players;
begin
  p := tpg_player(p_token);
  perform 1 from tpg_players order by id for update;   -- one lock-in at a time
  if exists (select 1 from tpg_questions q where not exists
      (select 1 from tpg_answers a where a.question_id = q.id and a.player_id = p.id)) then
    raise exception 'There are still questions to answer';
  end if;
  update tpg_players set submitted_at = now() where id = p.id and submitted_at is null;
  if (select count(*) = 2 from tpg_players where submitted_at is not null) then
    update tpg_players set final_options = tpg_build_final(id) where final_options is null;
  end if;
end $$;

create function tpg_final(p_token uuid, p_choice int)
returns void language plpgsql security definer set search_path = public, extensions as $$
declare p tpg_players;
begin
  p := tpg_player(p_token);
  if p.final_options is null then raise exception 'The final question is not open yet'; end if;
  if p_choice is null or p_choice < 0 or p_choice >= jsonb_array_length(p.final_options) then
    raise exception 'Unknown answer';
  end if;
  update tpg_players set final_choice = p_choice where id = p.id and final_choice is null;
end $$;

-- ---------------------------------------------------------------- grants

revoke execute on function
  tpg_player(uuid, boolean), tpg_fill(text, text, text, boolean), tpg_build_final(int),
  tpg_login(int, text), tpg_change_pin(uuid, text), tpg_logout(uuid), tpg_state(uuid),
  tpg_answer(uuid, int, int), tpg_submit(uuid), tpg_final(uuid, int)
from public, anon, authenticated;
grant execute on function
  tpg_login(int, text), tpg_change_pin(uuid, text), tpg_logout(uuid), tpg_state(uuid),
  tpg_answer(uuid, int, int), tpg_submit(uuid), tpg_final(uuid, int)
to anon;
