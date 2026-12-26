-- Transformation: a second, separate quiz that suggests where to live.
-- Adds to schema.sql and changes nothing already there. The questions are not
-- in this file; they are loaded separately and stay out of this repository.
-- Same rules: no table access for the public key, and nobody sees the other
-- player's answers, or any results, until both have locked in.

create table tpg_t_traits (key text primary key, high text not null, low text);
create table tpg_t_places (
  id int primary key, name text not null, nation text not null, blurb text not null, v jsonb not null);
create table tpg_t_questions (
  id int primary key, section text not null, body text not null,
  options jsonb not null);     -- ["what the player sees", ...]
create table tpg_t_weights (
  question_id int not null, choice int not null, w jsonb not null,  -- {trait: weight}
  primary key (question_id, choice));
create table tpg_t_answers (
  player_id   int not null references tpg_players(id) on delete cascade,
  question_id int not null references tpg_t_questions(id) on delete cascade,
  choice      int,             -- null means the player passed
  primary key (player_id, question_id));
create table tpg_t_done (
  player_id int primary key references tpg_players(id) on delete cascade,
  at timestamptz not null default now());

alter table tpg_t_traits    enable row level security;
alter table tpg_t_places    enable row level security;
alter table tpg_t_questions enable row level security;
alter table tpg_t_weights   enable row level security;
alter table tpg_t_answers   enable row level security;
alter table tpg_t_done      enable row level security;
revoke all on tpg_t_traits, tpg_t_places, tpg_t_questions, tpg_t_weights, tpg_t_answers, tpg_t_done
  from public, anon, authenticated;

-- Best five places for one player, or for both. A joint match has to suit the
-- less keen player too, so the lower of the two scores counts extra.
create function tpg_t_result(p_players int[])
returns json language sql stable security definer set search_path = public, extensions as $$
  with taste as (
    select a.player_id, w.key, sum(w.value::numeric) as w
      from tpg_t_answers a
      join tpg_t_weights q on q.question_id = a.question_id and q.choice = a.choice
      cross join lateral jsonb_each_text(q.w) w
     where a.player_id = any(p_players)
     group by 1, 2
  ), part as (
    select t.player_id, p.id, t.key, t.w, t.w * (p.v->>t.key)::numeric as s
      from taste t cross join tpg_t_places p
  ), score as (
    select player_id, id, sum(s) as s from part group by 1, 2
  ), scale as (
    select player_id, nullif(stddev_pop(s), 0) as sd from score group by 1
  ), best as (
    select s.id, min(s.s / c.sd) + avg(s.s / c.sd) as s
      from score s join scale c using (player_id)
     group by s.id order by 2 desc nulls last, s.id limit 5
  ), why as (
    select r.id, r.label, row_number() over (partition by r.id order by r.s desc) as n
      from (select x.id, x.s, case when x.w > 0 then t.high else t.low end as label
              from (select b.id, k.key, sum(k.s / c.sd) as s, sum(k.w / c.sd) as w
                      from best b join part k using (id) join scale c using (player_id)
                     group by 1, 2) x
              join tpg_t_traits t using (key)
             where x.s > 0) r
     where r.label is not null
  )
  select coalesce(json_agg(json_build_object(
           'name', p.name, 'nation', p.nation, 'blurb', p.blurb,
           'why', (select json_agg(label order by n) from why where why.id = p.id and n <= 3))
           order by b.s desc, b.id), '[]')
    from best b join tpg_t_places p using (id) where b.s is not null;
$$;

create function tpg_t_state(p_token uuid)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare p tpg_players; o tpg_players; mine boolean; theirs boolean;
begin
  p := tpg_player(p_token);
  select * into o from tpg_players where id = 3 - p.id;
  mine := exists (select 1 from tpg_t_done where player_id = p.id);
  theirs := exists (select 1 from tpg_t_done where player_id = o.id);
  return json_build_object(
    'submitted', mine, 'partner_submitted', theirs, 'revealed', mine and theirs,
    'questions', (select json_agg(json_build_object(
          'id', q.id, 'section', q.section, 'body', q.body,
          'options', q.options,
          'answered', a.question_id is not null, 'choice', a.choice,
          'partner_choice', case when mine and theirs then b.choice end) order by q.id)
        from tpg_t_questions q
        left join tpg_t_answers a on a.question_id = q.id and a.player_id = p.id
        left join tpg_t_answers b on b.question_id = q.id and b.player_id = o.id),
    'together', case when mine and theirs then tpg_t_result(array[1, 2]) end,
    'my_top', case when mine and theirs then tpg_t_result(array[p.id]) end,
    'partner_top', case when mine and theirs then tpg_t_result(array[o.id]) end);
end $$;

create function tpg_t_answer(p_token uuid, p_question int, p_choice int)
returns void language plpgsql security definer set search_path = public, extensions as $$
declare p tpg_players; n int;
begin
  p := tpg_player(p_token);
  perform 1 from tpg_players where id = p.id for update;
  if exists (select 1 from tpg_t_done where player_id = p.id) then
    raise exception 'Your answers are already locked in';
  end if;
  select jsonb_array_length(options) into n from tpg_t_questions where id = p_question;
  if n is null or p_choice < 0 or p_choice >= n then raise exception 'Unknown answer'; end if;
  insert into tpg_t_answers values (p.id, p_question, p_choice)
  on conflict (player_id, question_id) do update set choice = excluded.choice;
end $$;

create function tpg_t_submit(p_token uuid)
returns void language plpgsql security definer set search_path = public, extensions as $$
declare p tpg_players;
begin
  p := tpg_player(p_token);
  perform 1 from tpg_players where id = p.id for update;
  if exists (select 1 from tpg_t_questions q where not exists
      (select 1 from tpg_t_answers a where a.question_id = q.id and a.player_id = p.id)) then
    raise exception 'There are still questions to answer';
  end if;
  insert into tpg_t_done (player_id) values (p.id) on conflict do nothing;
end $$;

revoke execute on function tpg_t_result(int[]), tpg_t_state(uuid), tpg_t_answer(uuid, int, int), tpg_t_submit(uuid)
  from public, anon, authenticated;
grant execute on function tpg_t_state(uuid), tpg_t_answer(uuid, int, int), tpg_t_submit(uuid) to anon;

-- Generated. County profiles are judgement calls for fun, not statistics.
insert into tpg_t_traits values ('co', 'the coast', null);
insert into tpg_t_traits values ('be', 'beaches', null);
insert into tpg_t_traits values ('hi', 'hills and mountains', 'gentle country');
insert into tpg_t_traits values ('wi', 'wild, open space', null);
insert into tpg_t_traits values ('ci', 'city life', 'distance from the city');
insert into tpg_t_traits values ('su', 'sunshine', 'proper weather');
insert into tpg_t_traits values ('af', 'value for money', 'smart addresses');
insert into tpg_t_traits values ('fo', 'good food', null);
insert into tpg_t_traits values ('he', 'history', null);
insert into tpg_t_traits values ('cu', 'culture and nights out', null);
insert into tpg_t_traits values ('tr', 'easy travel', 'being off the beaten track');
insert into tpg_t_traits values ('wa', 'lakes and rivers', null);
insert into tpg_t_traits values ('vi', 'pretty villages', null);
insert into tpg_t_traits values ('jo', 'work and services', null);
insert into tpg_t_traits values ('td', 'living tradition', null);
insert into tpg_t_traits values ('ch', 'chatty neighbours', 'privacy');
insert into tpg_t_traits values ('nw', 'a welcome for newcomers', 'old local roots');
insert into tpg_t_traits values ('ck', 'a close-knit community', 'being left alone');
insert into tpg_t_places values (1, 'Bedfordshire', 'England', 'Market towns, the Great Ouse and quick trains to London', '{"co":-0.53,"be":-0.47,"hi":-0.54,"wi":-0.48,"ci":0.01,"su":0.4,"af":-0.13,"fo":-1.21,"he":-1.19,"cu":-0.24,"tr":0.61,"wa":-0.48,"vi":-0.12,"jo":0.35,"td":-0.73,"ch":-0.7,"nw":0.14,"ck":-0.47,"E":0.7,"W":-0.23,"S":-0.23,"I":-0.23}');
insert into tpg_t_places values (2, 'Berkshire', 'England', 'Windsor, the Thames and an easy run into London', '{"co":-0.36,"be":-0.32,"hi":-0.37,"wi":-0.45,"ci":0.14,"su":0.41,"af":-0.69,"fo":0.22,"he":-0.05,"cu":0.13,"tr":0.55,"wa":0.04,"vi":0.08,"jo":0.67,"td":-0.5,"ch":-0.73,"nw":0.37,"ck":-0.38,"E":0.48,"W":-0.16,"S":-0.16,"I":-0.16}');
insert into tpg_t_places values (3, 'Bristol', 'England', 'Harbourside, street art and a proper independent streak', '{"co":-0.14,"be":-0.25,"hi":-0.18,"wi":-0.44,"ci":0.62,"su":0.21,"af":-0.42,"fo":0.38,"he":-0.04,"cu":0.56,"tr":0.33,"wa":-0.11,"vi":-0.43,"jo":0.53,"td":-0.29,"ch":0.01,"nw":0.51,"ck":-0.59,"E":0.37,"W":-0.12,"S":-0.12,"I":-0.12}');
insert into tpg_t_places values (4, 'Buckinghamshire', 'England', 'Chiltern beech woods and pretty commuter villages', '{"co":-0.43,"be":-0.38,"hi":-0.11,"wi":-0.39,"ci":0.01,"su":0.32,"af":-0.81,"fo":-0.05,"he":-0.36,"cu":-0.02,"tr":0.65,"wa":-0.17,"vi":0.46,"jo":0.62,"td":-0.59,"ch":-0.86,"nw":-0.21,"ck":-0.25,"E":0.56,"W":-0.19,"S":-0.19,"I":-0.19}');
insert into tpg_t_places values (5, 'Cambridgeshire', 'England', 'Punts, big skies and a world-famous university', '{"co":-0.38,"be":-0.35,"hi":-0.68,"wi":-0.23,"ci":0.28,"su":0.59,"af":-0.42,"fo":-0.04,"he":0.5,"cu":0.29,"tr":0.44,"wa":0.24,"vi":0.08,"jo":0.72,"td":-0.39,"ch":-0.51,"nw":0.69,"ck":-0.33,"E":0.51,"W":-0.17,"S":-0.17,"I":-0.17}');
insert into tpg_t_places values (6, 'Cheshire', 'England', 'Roman Chester, black and white houses and smart villages', '{"co":-0.45,"be":-0.54,"hi":-0.38,"wi":-0.55,"ci":0.22,"su":-0.01,"af":-0.65,"fo":0.37,"he":-0.08,"cu":-0.03,"tr":0.69,"wa":-0.24,"vi":0.38,"jo":0.63,"td":-0.82,"ch":-0.39,"nw":-0.29,"ck":-0.44,"E":0.79,"W":-0.26,"S":-0.26,"I":-0.26}');
insert into tpg_t_places values (7, 'Cornwall', 'England', 'Surf beaches, fishing harbours and the far south-west', '{"co":0.68,"be":0.85,"hi":-0.14,"wi":0.21,"ci":-0.39,"su":0.85,"af":-0.6,"fo":0.75,"he":-0.07,"cu":0.2,"tr":-0.58,"wa":-0.5,"vi":0.83,"jo":-0.52,"td":0.42,"ch":0.02,"nw":0.15,"ck":0.61,"E":0.73,"W":-0.24,"S":-0.24,"I":-0.24}');
insert into tpg_t_places values (8, 'Cumbria', 'England', 'The Lake District, with England''s highest mountain', '{"co":0.28,"be":-0.05,"hi":0.92,"wi":0.57,"ci":-0.4,"su":-0.67,"af":0.09,"fo":0.35,"he":-0.07,"cu":-0.25,"tr":-0.18,"wa":1.23,"vi":0.6,"jo":-0.3,"td":-0.17,"ch":0.02,"nw":-0.27,"ck":0.42,"E":0.74,"W":-0.25,"S":-0.25,"I":-0.25}');
insert into tpg_t_places values (9, 'Derbyshire', 'England', 'Peak District walks, Chatsworth and Bakewell', '{"co":-0.87,"be":-0.78,"hi":0.76,"wi":0.04,"ci":0.33,"su":-0.36,"af":0.14,"fo":-0.09,"he":0.51,"cu":-0.04,"tr":0.36,"wa":-0.34,"vi":0.93,"jo":0.23,"td":-0.58,"ch":0.64,"nw":-0.42,"ck":0.0,"E":1.15,"W":-0.38,"S":-0.38,"I":-0.38}');
insert into tpg_t_places values (10, 'Devon', 'England', 'Two coasts, Dartmoor and cream teas', '{"co":0.7,"be":0.9,"hi":0.35,"wi":0.26,"ci":0.01,"su":1.09,"af":-0.77,"fo":0.96,"he":-0.09,"cu":0.25,"tr":-0.23,"wa":-0.28,"vi":1.07,"jo":-0.1,"td":-0.47,"ch":0.03,"nw":0.19,"ck":0.21,"E":0.94,"W":-0.31,"S":-0.31,"I":-0.31}');
insert into tpg_t_places values (11, 'Dorset', 'England', 'The Jurassic Coast, thatched villages and warm summers', '{"co":0.58,"be":0.75,"hi":-0.15,"wi":-0.16,"ci":0.01,"su":1.13,"af":-0.64,"fo":0.37,"he":-0.08,"cu":-0.03,"tr":0.03,"wa":-0.54,"vi":0.88,"jo":-0.08,"td":-0.6,"ch":-0.38,"nw":0.16,"ck":-0.03,"E":0.78,"W":-0.26,"S":-0.26,"I":-0.26}');
insert into tpg_t_places values (12, 'Durham', 'England', 'A mighty cathedral, quiet dales and good value', '{"co":0.16,"be":0.13,"hi":0.33,"wi":0.03,"ci":0.01,"su":-0.28,"af":0.94,"fo":-1.05,"he":0.87,"cu":-0.03,"tr":0.28,"wa":-0.27,"vi":-0.15,"jo":-0.09,"td":-0.21,"ch":0.95,"nw":-0.83,"ck":-0.02,"E":0.89,"W":-0.3,"S":-0.3,"I":-0.3}');
insert into tpg_t_places values (13, 'East Riding of Yorkshire', 'England', 'Chalk cliffs, seaside towns and room to breathe', '{"co":0.68,"be":0.67,"hi":-0.93,"wi":-0.25,"ci":0.02,"su":0.34,"af":0.91,"fo":-0.77,"he":-0.77,"cu":-0.41,"tr":-0.29,"wa":-0.83,"vi":0.19,"jo":-0.13,"td":-0.61,"ch":0.04,"nw":-1.13,"ck":-0.22,"E":1.21,"W":-0.4,"S":-0.4,"I":-0.4}');
insert into tpg_t_places values (14, 'East Sussex', 'England', 'Brighton, the Seven Sisters and arty towns', '{"co":0.43,"be":0.2,"hi":-0.11,"wi":-0.26,"ci":0.48,"su":0.84,"af":-0.65,"fo":0.27,"he":0.25,"cu":0.68,"tr":0.18,"wa":-0.62,"vi":0.28,"jo":0.11,"td":-0.29,"ch":-0.28,"nw":0.78,"ck":-0.31,"E":0.57,"W":-0.19,"S":-0.19,"I":-0.19}');
insert into tpg_t_places values (15, 'Essex', 'England', 'Estuary creeks, seaside piers and fast trains', '{"co":0.38,"be":0.23,"hi":-0.71,"wi":-0.47,"ci":0.19,"su":0.98,"af":-0.55,"fo":-0.43,"he":-0.43,"cu":-0.02,"tr":0.59,"wa":-0.2,"vi":0.11,"jo":0.54,"td":-0.7,"ch":0.02,"nw":-0.25,"ck":-0.4,"E":0.67,"W":-0.22,"S":-0.22,"I":-0.22}');
insert into tpg_t_places values (16, 'Gloucestershire', 'England', 'Honey-stone Cotswolds and the Forest of Dean', '{"co":-0.45,"be":-0.54,"hi":0.07,"wi":-0.16,"ci":0.23,"su":0.46,"af":-0.9,"fo":0.82,"he":0.35,"cu":0.46,"tr":0.03,"wa":0.07,"vi":0.91,"jo":0.4,"td":-0.4,"ch":-0.39,"nw":0.16,"ck":-0.05,"E":0.8,"W":-0.27,"S":-0.27,"I":-0.27}');
insert into tpg_t_places values (17, 'Greater London', 'England', 'Everything, all at once, at a price', '{"co":-0.22,"be":-0.19,"hi":-0.3,"wi":-0.34,"ci":0.47,"su":0.25,"af":-0.5,"fo":0.45,"he":0.28,"cu":0.43,"tr":0.33,"wa":0.03,"vi":-0.42,"jo":0.4,"td":-0.3,"ch":-0.58,"nw":0.55,"ck":-0.56,"E":0.28,"W":-0.09,"S":-0.09,"I":-0.09}');
insert into tpg_t_places values (18, 'Greater Manchester', 'England', 'Music, football and the moors on the doorstep', '{"co":-0.29,"be":-0.26,"hi":-0.08,"wi":-0.45,"ci":0.63,"su":-0.23,"af":0.05,"fo":0.39,"he":-0.24,"cu":0.57,"tr":0.44,"wa":-0.26,"vi":-0.43,"jo":0.54,"td":-0.19,"ch":0.41,"nw":0.51,"ck":-0.53,"E":0.38,"W":-0.13,"S":-0.13,"I":-0.13}');
insert into tpg_t_places values (19, 'Hampshire', 'England', 'The New Forest, Winchester and the Solent', '{"co":0.35,"be":0.09,"hi":-0.31,"wi":-0.28,"ci":0.35,"su":0.73,"af":-0.71,"fo":-0.05,"he":0.28,"cu":0.17,"tr":0.55,"wa":0.06,"vi":0.31,"jo":0.51,"td":-0.66,"ch":-0.64,"nw":-0.23,"ck":-0.41,"E":0.63,"W":-0.21,"S":-0.21,"I":-0.21}');
insert into tpg_t_places values (20, 'Herefordshire', 'England', 'Cider orchards, the Wye and hardly any traffic', '{"co":-0.62,"be":-0.56,"hi":0.07,"wi":0.43,"ci":-0.44,"su":0.23,"af":-0.16,"fo":0.39,"he":-0.08,"cu":-0.28,"tr":-0.66,"wa":0.08,"vi":0.67,"jo":-0.59,"td":-0.64,"ch":-0.4,"nw":-0.77,"ck":0.22,"E":0.82,"W":-0.27,"S":-0.27,"I":-0.27}');
insert into tpg_t_places values (21, 'Hertfordshire', 'England', 'Garden cities, St Albans and London in no time', '{"co":-0.37,"be":-0.34,"hi":-0.38,"wi":-0.46,"ci":0.14,"su":0.43,"af":-0.71,"fo":-0.04,"he":-0.05,"cu":-0.02,"tr":0.57,"wa":-0.34,"vi":0.08,"jo":0.55,"td":-0.52,"ch":-0.76,"nw":0.38,"ck":-0.4,"E":0.49,"W":-0.16,"S":-0.16,"I":-0.16}');
insert into tpg_t_places values (22, 'Isle of Wight', 'England', 'A slower pace, a ferry ride from the mainland', '{"co":0.7,"be":0.57,"hi":-0.36,"wi":-0.15,"ci":-0.4,"su":1.09,"af":-0.38,"fo":-0.47,"he":-0.07,"cu":-0.03,"tr":-0.8,"wa":-0.81,"vi":0.36,"jo":-0.76,"td":-0.37,"ch":0.02,"nw":-0.27,"ck":0.11,"E":0.75,"W":-0.25,"S":-0.25,"I":-0.25}');
insert into tpg_t_places values (23, 'Kent', 'England', 'Castles, orchards and white cliffs', '{"co":0.49,"be":0.23,"hi":-0.32,"wi":-0.46,"ci":0.19,"su":0.96,"af":-0.54,"fo":0.31,"he":0.65,"cu":0.18,"tr":0.58,"wa":-0.45,"vi":0.53,"jo":0.33,"td":-0.51,"ch":-0.32,"nw":0.14,"ck":-0.24,"E":0.66,"W":-0.22,"S":-0.22,"I":-0.22}');
insert into tpg_t_places values (24, 'Lancashire', 'England', 'Blackpool, the Forest of Bowland and warm welcomes', '{"co":0.37,"be":0.35,"hi":0.09,"wi":-0.21,"ci":0.29,"su":-0.61,"af":0.75,"fo":-0.08,"he":-0.64,"cu":0.27,"tr":0.32,"wa":-0.69,"vi":-0.17,"jo":0.2,"td":-0.23,"ch":1.08,"nw":-0.37,"ck":-0.2,"E":1.0,"W":-0.33,"S":-0.33,"I":-0.33}');
insert into tpg_t_places values (25, 'Leicestershire', 'England', 'A lively food city with quiet country around it', '{"co":-0.47,"be":-0.43,"hi":-0.3,"wi":-0.44,"ci":0.52,"su":0.17,"af":0.08,"fo":0.64,"he":-0.06,"cu":0.17,"tr":0.37,"wa":-0.43,"vi":-0.1,"jo":0.51,"td":-0.48,"ch":-0.31,"nw":0.49,"ck":-0.55,"E":0.63,"W":-0.21,"S":-0.21,"I":-0.21}');
insert into tpg_t_places values (26, 'Lincolnshire', 'England', 'Rolling Wolds, wide beaches and a stunning cathedral', '{"co":0.35,"be":0.51,"hi":-0.72,"wi":0.26,"ci":-0.24,"su":0.8,"af":0.7,"fo":-0.59,"he":-0.09,"cu":-0.6,"tr":-0.22,"wa":-0.64,"vi":0.15,"jo":-0.38,"td":-0.72,"ch":-0.45,"nw":-0.87,"ck":-0.09,"E":0.93,"W":-0.31,"S":-0.31,"I":-0.31}');
insert into tpg_t_places values (27, 'Merseyside', 'England', 'The Beatles, the Mersey and miles of sand at Formby', '{"co":0.16,"be":0.15,"hi":-0.46,"wi":-0.51,"ci":0.6,"su":-0.13,"af":0.19,"fo":0.2,"he":-0.04,"cu":0.65,"tr":0.38,"wa":-0.13,"vi":-0.63,"jo":0.35,"td":0.02,"ch":0.69,"nw":0.09,"ck":-0.49,"E":0.43,"W":-0.14,"S":-0.14,"I":-0.14}');
insert into tpg_t_places values (28, 'Norfolk', 'England', 'The Broads, seals and huge skies', '{"co":0.62,"be":0.79,"hi":-1.1,"wi":0.03,"ci":0.01,"su":0.95,"af":-0.16,"fo":0.39,"he":0.36,"cu":-0.03,"tr":-0.43,"wa":1.04,"vi":0.67,"jo":-0.09,"td":-0.64,"ch":-0.4,"nw":-0.3,"ck":-0.06,"E":0.82,"W":-0.27,"S":-0.27,"I":-0.27}');
insert into tpg_t_places values (29, 'Northamptonshire', 'England', 'Grand houses and a handy spot in the middle', '{"co":-0.62,"be":-0.56,"hi":-0.63,"wi":-0.37,"ci":0.01,"su":0.47,"af":-0.16,"fo":-0.97,"he":-0.52,"cu":-0.28,"tr":0.49,"wa":-0.25,"vi":0.13,"jo":0.41,"td":-0.86,"ch":-0.83,"nw":-0.3,"ck":-0.43,"E":0.82,"W":-0.27,"S":-0.27,"I":-0.27}');
insert into tpg_t_places values (30, 'Northumberland', 'England', 'Castles, empty beaches and dark skies', '{"co":0.51,"be":0.66,"hi":0.45,"wi":0.7,"ci":-0.36,"su":-0.21,"af":0.08,"fo":-0.44,"he":0.67,"cu":-0.45,"tr":-0.17,"wa":-0.2,"vi":0.33,"jo":-0.49,"td":-0.16,"ch":0.38,"nw":-0.64,"ck":0.39,"E":0.69,"W":-0.23,"S":-0.23,"I":-0.23}');
insert into tpg_t_places values (31, 'North Yorkshire', 'England', 'Dales, moors, Whitby and York', '{"co":0.44,"be":0.41,"hi":1.11,"wi":0.62,"ci":0.01,"su":-0.02,"af":-0.22,"fo":1.2,"he":1.15,"cu":-0.04,"tr":0.04,"wa":-0.35,"vi":1.33,"jo":0.23,"td":-0.27,"ch":0.04,"nw":-0.43,"ck":0.44,"E":1.17,"W":-0.39,"S":-0.39,"I":-0.39}');
insert into tpg_t_places values (32, 'Nottinghamshire', 'England', 'Sherwood Forest and a lively city', '{"co":-0.45,"be":-0.4,"hi":-0.46,"wi":-0.41,"ci":0.65,"su":0.16,"af":0.26,"fo":-0.05,"he":-0.06,"cu":0.52,"tr":0.35,"wa":-0.18,"vi":-0.29,"jo":0.48,"td":-0.46,"ch":0.33,"nw":0.12,"ck":-0.59,"E":0.59,"W":-0.2,"S":-0.2,"I":-0.2}');
insert into tpg_t_places values (33, 'Oxfordshire', 'England', 'Dreaming spires, riverside pubs and the Cotswold edge', '{"co":-0.34,"be":-0.31,"hi":-0.22,"wi":-0.32,"ci":0.25,"su":0.39,"af":-0.66,"fo":0.21,"he":0.44,"cu":0.4,"tr":0.4,"wa":0.22,"vi":0.52,"jo":0.5,"td":-0.35,"ch":-0.7,"nw":0.61,"ck":-0.22,"E":0.45,"W":-0.15,"S":-0.15,"I":-0.15}');
insert into tpg_t_places values (34, 'Rutland', 'England', 'England''s smallest historic county, with a very big lake', '{"co":-0.59,"be":-0.53,"hi":-0.6,"wi":-0.35,"ci":-0.63,"su":0.45,"af":-0.64,"fo":-0.06,"he":-0.91,"cu":-0.75,"tr":-0.19,"wa":0.68,"vi":0.63,"jo":-0.32,"td":-0.81,"ch":-0.38,"nw":-0.73,"ck":0.05,"E":0.78,"W":-0.26,"S":-0.26,"I":-0.26}');
insert into tpg_t_places values (35, 'Shropshire', 'England', 'Ludlow, the Long Mynd and Ironbridge', '{"co":-0.77,"be":-0.69,"hi":0.38,"wi":0.29,"ci":-0.26,"su":0.28,"af":0.12,"fo":0.48,"he":0.45,"cu":-0.35,"tr":-0.25,"wa":0.09,"vi":0.83,"jo":-0.42,"td":-0.79,"ch":0.03,"nw":-0.96,"ck":0.15,"E":1.02,"W":-0.34,"S":-0.34,"I":-0.34}');
insert into tpg_t_places values (36, 'Somerset', 'England', 'Cheddar, Glastonbury, Bath and good cider', '{"co":0.21,"be":0.16,"hi":0.43,"wi":0.04,"ci":0.01,"su":1.0,"af":-0.58,"fo":1.18,"he":0.51,"cu":0.67,"tr":0.04,"wa":0.11,"vi":1.31,"jo":-0.12,"td":-0.27,"ch":0.04,"nw":0.24,"ck":0.3,"E":1.15,"W":-0.38,"S":-0.38,"I":-0.38}');
insert into tpg_t_places values (37, 'South Yorkshire', 'England', 'Sheffield''s hills and a down-to-earth feel', '{"co":-0.37,"be":-0.33,"hi":0.04,"wi":-0.46,"ci":0.67,"su":-0.01,"af":0.37,"fo":-0.04,"he":-0.57,"cu":0.43,"tr":0.29,"wa":-0.34,"vi":-0.56,"jo":0.39,"td":-0.25,"ch":0.53,"nw":0.1,"ck":-0.59,"E":0.49,"W":-0.16,"S":-0.16,"I":-0.16}');
insert into tpg_t_places values (38, 'Staffordshire', 'England', 'The Potteries, Cannock Chase and the Peak District fringe', '{"co":-0.78,"be":-0.7,"hi":-0.21,"wi":-0.46,"ci":0.29,"su":-0.02,"af":0.45,"fo":-0.66,"he":-0.65,"cu":-0.04,"tr":0.61,"wa":-0.31,"vi":-0.17,"jo":0.52,"td":-0.8,"ch":0.03,"nw":-0.97,"ck":-0.56,"E":1.03,"W":-0.34,"S":-0.34,"I":-0.34}');
insert into tpg_t_places values (39, 'Suffolk', 'England', 'Pink cottages, Aldeburgh and Southwold', '{"co":0.43,"be":0.42,"hi":-1.03,"wi":-0.16,"ci":-0.2,"su":0.89,"af":-0.39,"fo":0.79,"he":0.34,"cu":-0.03,"tr":0.03,"wa":-0.23,"vi":0.87,"jo":0.15,"td":-0.59,"ch":-0.38,"nw":-0.28,"ck":0.06,"E":0.77,"W":-0.26,"S":-0.26,"I":-0.26}');
insert into tpg_t_places values (40, 'Surrey', 'England', 'Leafy hills, commuter comfort and plenty of golf', '{"co":-0.34,"be":-0.31,"hi":-0.09,"wi":-0.42,"ci":0.01,"su":0.52,"af":-0.79,"fo":-0.04,"he":-0.29,"cu":-0.02,"tr":0.52,"wa":0.04,"vi":0.22,"jo":0.5,"td":-0.59,"ch":-0.92,"nw":0.09,"ck":-0.33,"E":0.45,"W":-0.15,"S":-0.15,"I":-0.15}');
insert into tpg_t_places values (41, 'Tyne and Wear', 'England', 'Bridges, big nights out and golden beaches', '{"co":0.17,"be":0.25,"hi":-0.34,"wi":-0.52,"ci":0.61,"su":-0.14,"af":0.33,"fo":0.21,"he":-0.04,"cu":0.67,"tr":0.26,"wa":-0.13,"vi":-0.65,"jo":0.36,"td":0.26,"ch":0.71,"nw":0.09,"ck":-0.41,"E":0.44,"W":-0.15,"S":-0.15,"I":-0.15}');
insert into tpg_t_places values (42, 'Warwickshire', 'England', 'Shakespeare, castles and leafy towns', '{"co":-0.55,"be":-0.49,"hi":-0.56,"wi":-0.5,"ci":0.01,"su":0.42,"af":-0.37,"fo":-0.06,"he":0.71,"cu":0.42,"tr":0.43,"wa":-0.22,"vi":0.59,"jo":0.58,"td":-0.76,"ch":-0.35,"nw":0.15,"ck":-0.25,"E":0.72,"W":-0.24,"S":-0.24,"I":-0.24}');
insert into tpg_t_places values (43, 'West Midlands', 'England', 'Birmingham''s food, music and canals', '{"co":-0.27,"be":-0.25,"hi":-0.38,"wi":-0.43,"ci":0.6,"su":-0.01,"af":0.04,"fo":0.57,"he":-0.42,"cu":0.43,"tr":0.42,"wa":-0.11,"vi":-0.65,"jo":0.4,"td":-0.28,"ch":0.01,"nw":0.49,"ck":-0.64,"E":0.36,"W":-0.12,"S":-0.12,"I":-0.12}');
insert into tpg_t_places values (44, 'West Sussex', 'England', 'The South Downs, Arundel and the coast', '{"co":0.35,"be":0.22,"hi":-0.12,"wi":-0.43,"ci":0.01,"su":0.91,"af":-0.7,"fo":-0.05,"he":0.27,"cu":-0.02,"tr":0.54,"wa":-0.43,"vi":0.5,"jo":0.31,"td":-0.65,"ch":-0.63,"nw":0.13,"ck":-0.24,"E":0.62,"W":-0.21,"S":-0.21,"I":-0.21}');
insert into tpg_t_places values (45, 'West Yorkshire', 'England', 'Leeds, the Brontë moors and Hebden Bridge', '{"co":-0.37,"be":-0.34,"hi":0.04,"wi":-0.46,"ci":0.68,"su":-0.15,"af":0.22,"fo":0.5,"he":-0.05,"cu":0.59,"tr":0.43,"wa":-0.34,"vi":-0.24,"jo":0.55,"td":-0.11,"ch":0.27,"nw":0.38,"ck":-0.48,"E":0.49,"W":-0.16,"S":-0.16,"I":-0.16}');
insert into tpg_t_places values (46, 'Wiltshire', 'England', 'Stonehenge, Salisbury and chalk downland', '{"co":-0.56,"be":-0.5,"hi":-0.15,"wi":-0.15,"ci":-0.19,"su":0.64,"af":-0.6,"fo":-0.06,"he":0.72,"cu":-0.25,"tr":0.23,"wa":-0.22,"vi":0.84,"jo":0.15,"td":-0.57,"ch":-0.74,"nw":-0.27,"ck":0.02,"E":0.74,"W":-0.25,"S":-0.25,"I":-0.25}');
insert into tpg_t_places values (47, 'Worcestershire', 'England', 'The Malverns, the Severn and orchards', '{"co":-0.8,"be":-0.72,"hi":0.09,"wi":-0.48,"ci":0.01,"su":0.61,"af":-0.2,"fo":-0.09,"he":-0.1,"cu":-0.04,"tr":0.33,"wa":0.51,"vi":0.51,"jo":0.21,"td":-0.82,"ch":-0.52,"nw":-0.39,"ck":-0.3,"E":1.06,"W":-0.35,"S":-0.35,"I":-0.35}');
insert into tpg_t_places values (48, 'Anglesey', 'Wales', 'An island of beaches, with Snowdonia across the water', '{"co":0.58,"be":0.59,"hi":-0.15,"wi":0.22,"ci":-0.41,"su":-0.01,"af":0.34,"fo":-0.49,"he":-0.07,"cu":-0.5,"tr":-0.83,"wa":0.07,"vi":0.12,"jo":-0.55,"td":0.87,"ch":0.03,"nw":-0.28,"ck":0.57,"E":-0.26,"W":0.77,"S":-0.26,"I":-0.26}');
insert into tpg_t_places values (49, 'Brecknockshire', 'Wales', 'Bannau Brycheiniog, the Brecon Beacons, and dark skies', '{"co":-0.58,"be":-0.52,"hi":0.94,"wi":0.59,"ci":-0.41,"su":-0.24,"af":0.33,"fo":-0.06,"he":-0.49,"cu":-0.5,"tr":-0.4,"wa":0.07,"vi":0.12,"jo":-0.54,"td":0.45,"ch":-0.37,"nw":-0.28,"ck":0.47,"E":-0.26,"W":0.77,"S":-0.26,"I":-0.26}');
insert into tpg_t_places values (50, 'Caernarfonshire', 'Wales', 'Snowdon, the Llŷn Peninsula and a mighty castle', '{"co":0.4,"be":0.54,"hi":0.87,"wi":0.37,"ci":-0.38,"su":-0.43,"af":0.31,"fo":-0.06,"he":0.69,"cu":-0.24,"tr":-0.56,"wa":0.06,"vi":0.34,"jo":-0.5,"td":0.8,"ch":0.02,"nw":-0.26,"ck":0.63,"E":-0.24,"W":0.71,"S":-0.24,"I":-0.24}');
insert into tpg_t_places values (51, 'Cardiff', 'Wales', 'A compact capital with rugby at its heart', '{"co":-0.0,"be":-0.32,"hi":-0.36,"wi":-0.55,"ci":0.64,"su":-0.01,"af":0.2,"fo":0.22,"he":-0.04,"cu":0.69,"tr":0.28,"wa":-0.14,"vi":-0.68,"jo":0.51,"td":0.14,"ch":0.26,"nw":0.36,"ck":-0.52,"E":-0.15,"W":0.46,"S":-0.15,"I":-0.15}');
insert into tpg_t_places values (52, 'Cardiganshire', 'Wales', 'Dolphins, Aberystwyth and strong Welsh roots', '{"co":0.55,"be":0.56,"hi":0.48,"wi":0.57,"ci":-0.39,"su":-0.01,"af":0.32,"fo":-0.47,"he":-0.47,"cu":-0.03,"tr":-0.59,"wa":-0.22,"vi":-0.12,"jo":-0.74,"td":0.83,"ch":0.02,"nw":0.57,"ck":0.55,"E":-0.24,"W":0.73,"S":-0.24,"I":-0.24}');
insert into tpg_t_places values (53, 'Carmarthenshire', 'Wales', 'Dylan Thomas''s boathouse, castles and green hills', '{"co":0.33,"be":0.49,"hi":0.08,"wi":0.25,"ci":-0.47,"su":-0.01,"af":0.66,"fo":-0.07,"he":-0.09,"cu":-0.3,"tr":-0.7,"wa":-0.26,"vi":0.14,"jo":-0.63,"td":0.99,"ch":0.03,"nw":-0.32,"ck":0.65,"E":-0.29,"W":0.88,"S":-0.29,"I":-0.29}');
insert into tpg_t_places values (54, 'Denbighshire', 'Wales', 'Llangollen, the Clwydian hills and the north coast', '{"co":0.24,"be":0.45,"hi":0.85,"wi":0.05,"ci":-0.33,"su":-0.02,"af":0.97,"fo":-0.82,"he":-0.12,"cu":-0.44,"tr":-0.67,"wa":0.12,"vi":0.21,"jo":-0.92,"td":0.4,"ch":0.04,"nw":-0.47,"ck":0.36,"E":-0.43,"W":1.29,"S":-0.43,"I":-0.43}');
insert into tpg_t_places values (55, 'Flintshire', 'Wales', 'Close to Chester, with hills and estuary views', '{"co":-0.0,"be":-0.08,"hi":-0.26,"wi":-0.59,"ci":0.02,"su":-0.02,"af":0.99,"fo":-1.57,"he":-1.55,"cu":-0.86,"tr":0.42,"wa":-0.91,"vi":-0.65,"jo":-0.14,"td":-0.3,"ch":0.04,"nw":-0.48,"ck":-0.44,"E":-0.44,"W":1.32,"S":-0.44,"I":-0.44}');
insert into tpg_t_places values (56, 'Glamorgan', 'Wales', 'Valleys, choirs and heritage coastline', '{"co":0.31,"be":0.29,"hi":0.31,"wi":-0.37,"ci":0.46,"su":0.23,"af":0.62,"fo":-0.07,"he":-0.98,"cu":0.23,"tr":0.26,"wa":-0.57,"vi":-0.41,"jo":0.42,"td":0.71,"ch":0.9,"nw":-0.31,"ck":-0.07,"E":-0.28,"W":0.83,"S":-0.28,"I":-0.28}');
insert into tpg_t_places values (57, 'Merioneth', 'Wales', 'Mountains running down to big empty beaches', '{"co":0.3,"be":0.41,"hi":0.67,"wi":0.55,"ci":-0.44,"su":-0.33,"af":0.24,"fo":-0.34,"he":0.24,"cu":-0.35,"tr":-0.58,"wa":0.26,"vi":0.26,"jo":-0.55,"td":0.61,"ch":0.02,"nw":-0.2,"ck":0.61,"E":-0.18,"W":0.54,"S":-0.18,"I":-0.18}');
insert into tpg_t_places values (58, 'Monmouthshire', 'Wales', 'The Wye Valley, Tintern and Abergavenny''s food scene', '{"co":-0.45,"be":-0.57,"hi":0.1,"wi":0.05,"ci":-0.31,"su":0.68,"af":-0.6,"fo":1.22,"he":0.53,"cu":-0.04,"tr":-0.29,"wa":-0.36,"vi":0.97,"jo":-0.12,"td":-0.28,"ch":0.04,"nw":0.25,"ck":0.33,"E":-0.4,"W":1.19,"S":-0.4,"I":-0.4}');
insert into tpg_t_places values (59, 'Montgomeryshire', 'Wales', 'Green hills, market towns and real quiet', '{"co":-0.59,"be":-0.53,"hi":0.74,"wi":0.6,"ci":-0.42,"su":-0.24,"af":0.34,"fo":-0.5,"he":-0.5,"cu":-0.51,"tr":-0.62,"wa":0.07,"vi":0.12,"jo":-0.55,"td":0.24,"ch":-0.38,"nw":-0.29,"ck":0.4,"E":-0.26,"W":0.78,"S":-0.26,"I":-0.26}');
insert into tpg_t_places values (60, 'Pembrokeshire', 'Wales', 'A coast path, puffins and Britain''s smallest city', '{"co":0.74,"be":0.92,"hi":0.07,"wi":0.41,"ci":-0.42,"su":0.45,"af":0.1,"fo":0.37,"he":0.35,"cu":-0.27,"tr":-0.85,"wa":-0.23,"vi":0.64,"jo":-0.56,"td":0.24,"ch":0.03,"nw":0.16,"ck":0.55,"E":-0.26,"W":0.78,"S":-0.26,"I":-0.26}');
insert into tpg_t_places values (61, 'Radnorshire', 'Wales', 'One of the emptiest corners of Wales, in a good way', '{"co":-0.46,"be":-0.41,"hi":0.57,"wi":0.61,"ci":-0.48,"su":-0.19,"af":0.26,"fo":-0.38,"he":-0.71,"cu":-0.58,"tr":-0.65,"wa":-0.18,"vi":0.1,"jo":-0.61,"td":-0.14,"ch":-0.29,"nw":-0.57,"ck":0.3,"E":-0.2,"W":0.6,"S":-0.2,"I":-0.2}');
insert into tpg_t_places values (62, 'Swansea and Gower', 'Wales', 'A seafront city with superb beaches beside it', '{"co":0.71,"be":0.73,"hi":0.07,"wi":-0.52,"ci":0.63,"su":0.21,"af":0.57,"fo":-0.06,"he":-0.07,"cu":0.67,"tr":0.03,"wa":-0.23,"vi":-0.61,"jo":0.38,"td":0.23,"ch":0.42,"nw":0.16,"ck":-0.45,"E":-0.25,"W":0.75,"S":-0.25,"I":-0.25}');
insert into tpg_t_places values (63, 'Aberdeen', 'Scotland', 'The Granite City, with sand at the end of the street', '{"co":0.35,"be":0.22,"hi":-0.66,"wi":-0.43,"ci":0.69,"su":-0.38,"af":-0.12,"fo":-0.05,"he":-0.39,"cu":0.74,"tr":0.2,"wa":-0.19,"vi":-0.51,"jo":0.31,"td":-0.14,"ch":0.02,"nw":0.13,"ck":-0.59,"E":-0.21,"W":-0.21,"S":0.62,"I":-0.21}');
insert into tpg_t_places values (64, 'Aberdeenshire', 'Scotland', 'Castles, Royal Deeside and fishing villages', '{"co":0.49,"be":0.3,"hi":0.33,"wi":0.46,"ci":-0.71,"su":-0.27,"af":-0.17,"fo":-0.07,"he":0.86,"cu":-0.3,"tr":-0.21,"wa":-0.26,"vi":0.14,"jo":0.17,"td":0.51,"ch":-0.43,"nw":-0.32,"ck":0.59,"E":-0.29,"W":-0.29,"S":0.88,"I":-0.29}');
insert into tpg_t_places values (65, 'Angus', 'Scotland', 'Glens, red cliffs and the Arbroath smokie', '{"co":0.65,"be":0.4,"hi":0.77,"wi":0.33,"ci":-0.62,"su":-0.36,"af":0.51,"fo":-0.1,"he":-0.11,"cu":-0.4,"tr":-0.28,"wa":-0.8,"vi":-0.19,"jo":-0.12,"td":0.05,"ch":0.04,"nw":-0.43,"ck":0.3,"E":-0.39,"W":-0.39,"S":1.16,"I":-0.39}');
insert into tpg_t_places values (66, 'Argyll', 'Scotland', 'Sea lochs, islands and whisky', '{"co":0.43,"be":0.31,"hi":0.54,"wi":0.58,"ci":-0.46,"su":-0.68,"af":0.07,"fo":0.27,"he":0.25,"cu":-0.37,"tr":-0.46,"wa":0.72,"vi":0.09,"jo":-0.4,"td":0.49,"ch":0.02,"nw":0.12,"ck":0.53,"E":-0.19,"W":-0.19,"S":0.57,"I":-0.19}');
insert into tpg_t_places values (67, 'Ayrshire', 'Scotland', 'Burns country, golf links and Arran on the horizon', '{"co":0.66,"be":0.89,"hi":-0.23,"wi":-0.24,"ci":-0.3,"su":-0.71,"af":0.51,"fo":-0.1,"he":-1.37,"cu":0.32,"tr":0.04,"wa":-0.35,"vi":-0.19,"jo":-0.12,"td":0.36,"ch":0.65,"nw":-0.43,"ck":0.2,"E":-0.39,"W":-0.39,"S":1.17,"I":-0.39}');
insert into tpg_t_places values (68, 'Banffshire', 'Scotland', 'Whisky distilleries and a wild northern shore', '{"co":0.4,"be":0.39,"hi":0.06,"wi":0.55,"ci":-0.57,"su":-0.43,"af":0.31,"fo":-0.06,"he":-0.07,"cu":-0.46,"tr":-0.57,"wa":-0.21,"vi":0.11,"jo":-0.29,"td":0.41,"ch":0.02,"nw":-0.26,"ck":0.55,"E":-0.24,"W":-0.24,"S":0.71,"I":-0.24}');
insert into tpg_t_places values (69, 'Berwickshire', 'Scotland', 'Quiet Borders farmland meeting sea cliffs', '{"co":0.37,"be":0.14,"hi":-0.2,"wi":0.52,"ci":-0.53,"su":-0.31,"af":0.12,"fo":-0.08,"he":-0.1,"cu":-0.64,"tr":-0.79,"wa":-0.68,"vi":0.16,"jo":-0.4,"td":-0.23,"ch":-0.48,"nw":-0.36,"ck":0.27,"E":-0.33,"W":-0.33,"S":0.99,"I":-0.33}');
insert into tpg_t_places values (70, 'Caithness', 'Scotland', 'The top of the mainland, all cliffs and sky', '{"co":0.4,"be":0.29,"hi":-0.11,"wi":0.54,"ci":-0.43,"su":-0.64,"af":0.57,"fo":-0.34,"he":-0.34,"cu":-0.51,"tr":-0.43,"wa":0.05,"vi":-0.43,"jo":-0.54,"td":0.17,"ch":0.02,"nw":-0.5,"ck":0.24,"E":-0.18,"W":-0.18,"S":0.53,"I":-0.18}');
insert into tpg_t_places values (71, 'Clackmannanshire', 'Scotland', 'Scotland''s smallest mainland county, under the Ochils', '{"co":-0.74,"be":-0.89,"hi":0.49,"wi":-0.59,"ci":0.02,"su":-0.79,"af":0.57,"fo":-1.55,"he":-0.83,"cu":-0.45,"tr":0.41,"wa":-0.39,"vi":-0.64,"jo":-0.93,"td":-0.3,"ch":0.04,"nw":-1.23,"ck":-0.44,"E":-0.44,"W":-0.44,"S":1.31,"I":-0.44}');
insert into tpg_t_places values (72, 'Dumfriesshire', 'Scotland', 'Gentle hills, book lovers and Robert Burns', '{"co":-0.0,"be":-0.08,"hi":0.11,"wi":0.36,"ci":-0.34,"su":-0.78,"af":0.97,"fo":-0.82,"he":-0.12,"cu":-0.44,"tr":-0.67,"wa":-0.39,"vi":-0.21,"jo":-0.53,"td":0.05,"ch":0.04,"nw":-0.47,"ck":0.19,"E":-0.43,"W":-0.43,"S":1.29,"I":-0.43}');
insert into tpg_t_places values (73, 'Dunbartonshire', 'Scotland', 'Loch Lomond, with Glasgow close by', '{"co":-0.43,"be":-0.77,"hi":0.74,"wi":-0.23,"ci":0.32,"su":-0.68,"af":0.14,"fo":-0.09,"he":-0.71,"cu":0.3,"tr":0.67,"wa":1.86,"vi":-0.55,"jo":0.22,"td":-0.26,"ch":0.04,"nw":-0.41,"ck":-0.44,"E":-0.37,"W":-0.37,"S":1.12,"I":-0.37}');
insert into tpg_t_places values (74, 'Dundee', 'Scotland', 'Design, jam and journalism beside the Tay', '{"co":0.1,"be":0.08,"hi":-0.41,"wi":-0.5,"ci":0.74,"su":-0.01,"af":0.4,"fo":-0.04,"he":-0.05,"cu":0.64,"tr":0.17,"wa":-0.16,"vi":-0.61,"jo":0.11,"td":-0.12,"ch":0.3,"nw":0.11,"ck":-0.63,"E":-0.18,"W":-0.18,"S":0.54,"I":-0.18}');
insert into tpg_t_places values (75, 'East Lothian', 'Scotland', 'Golf, golden beaches and trains to Edinburgh', '{"co":0.8,"be":0.81,"hi":-0.52,"wi":-0.48,"ci":0.01,"su":0.3,"af":-0.87,"fo":0.5,"he":0.47,"cu":0.29,"tr":0.34,"wa":-0.74,"vi":0.17,"jo":-0.11,"td":-0.25,"ch":-0.52,"nw":0.83,"ck":-0.2,"E":-0.36,"W":-0.36,"S":1.07,"I":-0.36}');
insert into tpg_t_places values (76, 'Edinburgh', 'Scotland', 'Festivals, a castle and a volcano in the middle', '{"co":0.09,"be":-0.12,"hi":-0.22,"wi":-0.43,"ci":0.51,"su":-0.01,"af":-0.52,"fo":0.72,"he":0.45,"cu":0.69,"tr":0.4,"wa":-0.14,"vi":-0.37,"jo":0.51,"td":0.14,"ch":-0.46,"nw":0.62,"ck":-0.42,"E":-0.15,"W":-0.15,"S":0.46,"I":-0.15}');
insert into tpg_t_places values (77, 'Fife', 'Scotland', 'St Andrews and a string of fishing villages', '{"co":0.99,"be":1.0,"hi":-1.02,"wi":-0.6,"ci":0.02,"su":-0.02,"af":0.16,"fo":0.62,"he":1.3,"cu":0.36,"tr":0.05,"wa":-0.91,"vi":0.64,"jo":0.26,"td":-0.31,"ch":0.04,"nw":0.27,"ck":-0.06,"E":-0.44,"W":-0.44,"S":1.32,"I":-0.44}');
insert into tpg_t_places values (78, 'Glasgow', 'Scotland', 'Art, music and the best chat in Scotland', '{"co":-0.22,"be":-0.26,"hi":-0.18,"wi":-0.45,"ci":0.63,"su":-0.34,"af":0.17,"fo":0.39,"he":-0.04,"cu":0.57,"tr":0.44,"wa":-0.11,"vi":-0.43,"jo":0.54,"td":0.02,"ch":0.61,"nw":0.51,"ck":-0.44,"E":-0.13,"W":-0.13,"S":0.38,"I":-0.13}');
insert into tpg_t_places values (79, 'Inverness-shire', 'Scotland', 'Loch Ness, Ben Nevis and the Cairngorms', '{"co":0.25,"be":0.38,"hi":0.84,"wi":0.69,"ci":-0.36,"su":-0.61,"af":0.08,"fo":0.32,"he":0.3,"cu":-0.23,"tr":-0.35,"wa":1.13,"vi":-0.11,"jo":-0.28,"td":0.77,"ch":0.02,"nw":0.14,"ck":0.55,"E":-0.23,"W":-0.23,"S":0.68,"I":-0.23}');
insert into tpg_t_places values (80, 'Kirkcudbrightshire', 'Scotland', 'Artists'' harbour towns and dark-sky forest', '{"co":0.45,"be":0.44,"hi":0.3,"wi":0.61,"ci":-0.64,"su":-0.25,"af":0.1,"fo":-0.07,"he":-0.08,"cu":-0.27,"tr":-0.63,"wa":0.07,"vi":0.38,"jo":-0.32,"td":0.03,"ch":0.03,"nw":0.16,"ck":0.54,"E":-0.26,"W":-0.26,"S":0.79,"I":-0.26}');
insert into tpg_t_places values (81, 'Lanarkshire', 'Scotland', 'The Clyde Valley, New Lanark and city links', '{"co":-0.65,"be":-0.59,"hi":0.08,"wi":-0.39,"ci":0.25,"su":-0.78,"af":0.65,"fo":-1.03,"he":-0.08,"cu":-0.03,"tr":0.51,"wa":-0.26,"vi":-0.99,"jo":0.43,"td":-0.43,"ch":0.48,"nw":-0.32,"ck":-0.59,"E":-0.29,"W":-0.29,"S":0.87,"I":-0.29}');
insert into tpg_t_places values (82, 'Midlothian', 'Scotland', 'Rosslyn Chapel and hills, minutes from Edinburgh', '{"co":-0.8,"be":-0.72,"hi":-0.21,"wi":-0.48,"ci":0.3,"su":-0.33,"af":-0.2,"fo":-0.68,"he":-0.1,"cu":-0.04,"tr":0.63,"wa":-0.73,"vi":-0.87,"jo":0.53,"td":-0.25,"ch":-0.52,"nw":0.22,"ck":-0.63,"E":-0.35,"W":-0.35,"S":1.06,"I":-0.35}');
insert into tpg_t_places values (83, 'Moray', 'Scotland', 'Dolphins, distilleries and a surprisingly dry coast', '{"co":0.47,"be":0.46,"hi":0.07,"wi":0.44,"ci":-0.67,"su":-0.01,"af":0.36,"fo":-0.07,"he":-0.08,"cu":-0.29,"tr":-0.66,"wa":-0.25,"vi":-0.14,"jo":-0.34,"td":0.48,"ch":0.03,"nw":-0.31,"ck":0.52,"E":-0.28,"W":-0.28,"S":0.83,"I":-0.28}');
insert into tpg_t_places values (84, 'Orkney', 'Scotland', 'Neolithic villages, seabirds and a close community', '{"co":0.45,"be":0.33,"hi":0.05,"wi":0.61,"ci":-0.48,"su":-0.54,"af":0.26,"fo":-0.05,"he":0.59,"cu":-0.02,"tr":-0.65,"wa":0.29,"vi":-0.1,"jo":-0.43,"td":0.51,"ch":0.33,"nw":0.47,"ck":0.53,"E":-0.2,"W":-0.2,"S":0.6,"I":-0.2}');
insert into tpg_t_places values (85, 'Peeblesshire', 'Scotland', 'Tweed Valley trails and handsome towns', '{"co":-0.77,"be":-0.69,"hi":0.96,"wi":0.29,"ci":-0.26,"su":-0.61,"af":-0.19,"fo":0.48,"he":0.45,"cu":-0.66,"tr":-0.53,"wa":-0.3,"vi":0.49,"jo":-0.41,"td":-0.23,"ch":-0.5,"nw":0.21,"ck":0.19,"E":-0.34,"W":-0.34,"S":1.02,"I":-0.34}');
insert into tpg_t_places values (86, 'Perthshire', 'Scotland', 'Big trees, big lochs and grand hotels', '{"co":-0.67,"be":-0.61,"hi":0.84,"wi":0.47,"ci":-0.47,"su":-0.28,"af":-0.17,"fo":0.42,"he":0.87,"cu":-0.03,"tr":-0.22,"wa":1.47,"vi":0.43,"jo":-0.09,"td":0.28,"ch":-0.44,"nw":0.18,"ck":0.49,"E":-0.3,"W":-0.3,"S":0.89,"I":-0.3}');
insert into tpg_t_places values (87, 'Renfrewshire', 'Scotland', 'The Clyde coast, with Glasgow next door', '{"co":-0.16,"be":-0.39,"hi":-0.16,"wi":-0.56,"ci":0.45,"su":-0.73,"af":0.35,"fo":-0.96,"he":-0.08,"cu":0.22,"tr":0.48,"wa":-0.24,"vi":-0.93,"jo":0.41,"td":-0.19,"ch":0.03,"nw":-0.3,"ck":-0.66,"E":-0.27,"W":-0.27,"S":0.81,"I":-0.27}');
insert into tpg_t_places values (88, 'Ross and Cromarty', 'Scotland', 'Torridon, Applecross and some of the great drives', '{"co":0.43,"be":0.43,"hi":0.7,"wi":0.58,"ci":-0.46,"su":-0.51,"af":0.07,"fo":-0.05,"he":0.25,"cu":-0.2,"tr":-0.45,"wa":0.72,"vi":-0.09,"jo":-0.4,"td":0.64,"ch":0.02,"nw":-0.21,"ck":0.53,"E":-0.19,"W":-0.19,"S":0.57,"I":-0.19}');
insert into tpg_t_places values (89, 'Roxburghshire', 'Scotland', 'Ruined abbeys, rugby and rolling hills', '{"co":-0.78,"be":-0.7,"hi":0.68,"wi":0.54,"ci":-0.27,"su":-0.32,"af":0.45,"fo":-0.08,"he":1.0,"cu":-0.67,"tr":-0.53,"wa":0.09,"vi":0.16,"jo":-0.42,"td":0.32,"ch":0.03,"nw":-0.38,"ck":0.4,"E":-0.34,"W":-0.34,"S":1.03,"I":-0.34}');
insert into tpg_t_places values (90, 'Selkirkshire', 'Scotland', 'Hills, rivers and historic common ridings', '{"co":-0.68,"be":-0.61,"hi":0.85,"wi":0.47,"ci":-0.23,"su":-0.54,"af":0.39,"fo":-0.57,"he":-0.09,"cu":-0.86,"tr":-0.22,"wa":0.08,"vi":0.14,"jo":-0.37,"td":0.28,"ch":0.03,"nw":-0.84,"ck":0.35,"E":-0.3,"W":-0.3,"S":0.9,"I":-0.3}');
insert into tpg_t_places values (91, 'Shetland', 'Scotland', 'Fire festivals, ponies and Nordic roots', '{"co":0.52,"be":0.31,"hi":0.21,"wi":0.56,"ci":-0.45,"su":-0.66,"af":0.07,"fo":-0.05,"he":-0.05,"cu":-0.02,"tr":-0.6,"wa":0.05,"vi":-0.09,"jo":-0.39,"td":0.62,"ch":0.31,"nw":0.11,"ck":0.54,"E":-0.18,"W":-0.18,"S":0.55,"I":-0.18}');
insert into tpg_t_places values (92, 'Stirlingshire', 'Scotland', 'A great castle, with the Trossachs behind it', '{"co":-0.87,"be":-0.78,"hi":1.08,"wi":-0.24,"ci":0.01,"su":-0.69,"af":0.14,"fo":-0.09,"he":1.12,"cu":-0.04,"tr":0.36,"wa":1.45,"vi":-0.19,"jo":0.23,"td":0.05,"ch":-0.56,"nw":0.24,"ck":-0.15,"E":-0.38,"W":-0.38,"S":1.15,"I":-0.38}');
insert into tpg_t_places values (93, 'Sutherland', 'Scotland', 'Vast, empty and beautiful, beaches included', '{"co":0.4,"be":0.51,"hi":0.66,"wi":0.54,"ci":-0.43,"su":-0.48,"af":0.23,"fo":-0.34,"he":-0.05,"cu":-0.51,"tr":-0.43,"wa":0.67,"vi":-0.09,"jo":-0.54,"td":0.45,"ch":0.02,"nw":-0.2,"ck":0.44,"E":-0.18,"W":-0.18,"S":0.53,"I":-0.18}');
insert into tpg_t_places values (94, 'Western Isles', 'Scotland', 'White sand, Gaelic song and Atlantic weather', '{"co":0.48,"be":0.6,"hi":0.19,"wi":0.52,"ci":-0.41,"su":-0.61,"af":0.22,"fo":-0.04,"he":-0.32,"cu":-0.33,"tr":-0.55,"wa":0.25,"vi":-0.25,"jo":-0.36,"td":0.57,"ch":0.28,"nw":-0.19,"ck":0.45,"E":-0.17,"W":-0.17,"S":0.51,"I":-0.17}');
insert into tpg_t_places values (95, 'West Lothian', 'Scotland', 'Linlithgow Palace and handy for both big cities', '{"co":-0.32,"be":-0.58,"hi":-0.65,"wi":-0.38,"ci":0.47,"su":-0.26,"af":0.37,"fo":-1.01,"he":-0.54,"cu":-0.29,"tr":0.74,"wa":-0.58,"vi":-0.97,"jo":0.43,"td":-0.43,"ch":0.03,"nw":-0.31,"ck":-0.72,"E":-0.28,"W":-0.28,"S":0.85,"I":-0.28}');
insert into tpg_t_places values (96, 'Wigtownshire', 'Scotland', 'Scotland''s book town and mild sea air', '{"co":0.53,"be":0.39,"hi":-0.14,"wi":0.54,"ci":-0.56,"su":0.2,"af":0.53,"fo":-0.45,"he":-0.07,"cu":-0.46,"tr":-0.76,"wa":-0.48,"vi":-0.12,"jo":-0.29,"td":0.03,"ch":0.02,"nw":-0.26,"ck":0.34,"E":-0.23,"W":-0.23,"S":0.7,"I":-0.23}');
insert into tpg_t_places values (97, 'Antrim', 'Northern Ireland', 'The Giant''s Causeway, the Glens and lively Belfast', '{"co":0.83,"be":0.84,"hi":0.1,"wi":-0.23,"ci":0.62,"su":-0.34,"af":0.48,"fo":0.52,"he":0.49,"cu":0.64,"tr":0.66,"wa":0.1,"vi":-0.54,"jo":-0.11,"td":0.64,"ch":0.61,"nw":0.23,"ck":-0.19,"E":-0.37,"W":-0.37,"S":-0.37,"I":1.1}');
insert into tpg_t_places values (98, 'Armagh', 'Northern Ireland', 'Orchards and two cathedrals', '{"co":-0.87,"be":-0.55,"hi":-0.23,"wi":0.04,"ci":-0.3,"su":-0.36,"af":0.5,"fo":-0.09,"he":-0.11,"cu":-0.75,"tr":-0.28,"wa":-0.35,"vi":0.56,"jo":-0.47,"td":0.36,"ch":0.04,"nw":-1.08,"ck":0.43,"E":-0.38,"W":-0.38,"S":-0.38,"I":1.15}');
insert into tpg_t_places values (99, 'Carlow', 'Ireland', 'Barrow-side towns and the Blackstairs', '{"co":-0.9,"be":-0.81,"hi":0.1,"wi":0.05,"ci":-0.31,"su":0.33,"af":-0.23,"fo":-0.1,"he":-1.39,"cu":-0.77,"tr":-0.29,"wa":-0.82,"vi":-0.2,"jo":-0.84,"td":0.37,"ch":0.04,"nw":-1.12,"ck":0.22,"E":-0.4,"W":-0.4,"S":-0.4,"I":1.19}');
insert into tpg_t_places values (100, 'Cavan', 'Ireland', 'A lake for every day of the year, so they say', '{"co":-0.54,"be":-0.49,"hi":-0.35,"wi":0.55,"ci":-0.38,"su":-0.44,"af":0.54,"fo":-0.46,"he":-0.84,"cu":-0.69,"tr":-0.57,"wa":1.19,"vi":-0.35,"jo":-0.51,"td":0.22,"ch":0.02,"nw":-0.26,"ck":0.27,"E":-0.24,"W":-0.24,"S":-0.24,"I":0.72}');
insert into tpg_t_places values (101, 'Clare', 'Ireland', 'The Burren, the Cliffs of Moher and trad sessions', '{"co":0.55,"be":0.7,"hi":0.27,"wi":0.39,"ci":-0.39,"su":-0.23,"af":0.09,"fo":0.34,"he":0.32,"cu":-0.03,"tr":-0.38,"wa":0.07,"vi":0.12,"jo":-0.3,"td":0.82,"ch":0.79,"nw":0.57,"ck":0.65,"E":-0.24,"W":-0.24,"S":-0.24,"I":0.73}');
insert into tpg_t_places values (102, 'Cork', 'Ireland', 'A food-loving city and a long, lovely coast', '{"co":0.69,"be":0.7,"hi":0.08,"wi":0.04,"ci":0.51,"su":-0.29,"af":-0.46,"fo":0.94,"he":0.9,"cu":0.81,"tr":0.29,"wa":0.08,"vi":0.45,"jo":0.18,"td":0.78,"ch":0.99,"nw":0.72,"ck":0.29,"E":-0.31,"W":-0.31,"S":-0.31,"I":0.92}');
insert into tpg_t_places values (103, 'Derry', 'Northern Ireland', 'Walled city, big Halloween and good beaches', '{"co":0.39,"be":0.36,"hi":-0.21,"wi":-0.21,"ci":0.3,"su":-0.63,"af":0.78,"fo":-0.09,"he":0.46,"cu":0.28,"tr":0.04,"wa":-0.31,"vi":-0.51,"jo":-0.43,"td":0.89,"ch":0.58,"nw":-0.98,"ck":0.04,"E":-0.35,"W":-0.35,"S":-0.35,"I":1.04}');
insert into tpg_t_places values (104, 'Donegal', 'Ireland', 'Wild Atlantic beaches and Gaeilge', '{"co":0.5,"be":0.62,"hi":0.65,"wi":0.54,"ci":-0.42,"su":-0.47,"af":0.23,"fo":-0.04,"he":-0.05,"cu":-0.18,"tr":-0.57,"wa":0.25,"vi":0.08,"jo":-0.38,"td":0.59,"ch":0.29,"nw":0.11,"ck":0.56,"E":-0.18,"W":-0.18,"S":-0.18,"I":0.53}');
insert into tpg_t_places values (105, 'Down', 'Northern Ireland', 'The Mournes, Strangford Lough and seaside towns', '{"co":1.19,"be":0.88,"hi":0.59,"wi":-0.33,"ci":0.02,"su":-0.03,"af":0.19,"fo":-0.13,"he":0.7,"cu":0.43,"tr":0.5,"wa":-0.47,"vi":0.77,"jo":-0.17,"td":0.49,"ch":0.88,"nw":0.33,"ck":0.4,"E":-0.53,"W":-0.53,"S":-0.53,"I":1.59}');
insert into tpg_t_places values (106, 'Dublin', 'Ireland', 'Georgian squares, pubs and the sea by train', '{"co":0.25,"be":0.15,"hi":-0.09,"wi":-0.41,"ci":0.6,"su":0.12,"af":-0.77,"fo":0.45,"he":0.43,"cu":0.66,"tr":0.5,"wa":0.04,"vi":-0.5,"jo":0.49,"td":0.26,"ch":0.24,"nw":0.59,"ck":-0.38,"E":-0.15,"W":-0.15,"S":-0.15,"I":0.44}');
insert into tpg_t_places values (107, 'Fermanagh', 'Northern Ireland', 'Island-dotted lakes and a very slow boat', '{"co":-0.57,"be":-0.51,"hi":-0.15,"wi":0.58,"ci":-0.4,"su":-0.46,"af":0.33,"fo":-0.06,"he":-0.48,"cu":-0.72,"tr":-0.6,"wa":1.25,"vi":-0.12,"jo":-0.54,"td":0.24,"ch":0.02,"nw":-0.28,"ck":0.35,"E":-0.25,"W":-0.25,"S":-0.25,"I":0.76}');
insert into tpg_t_places values (108, 'Galway', 'Ireland', 'Festivals, Connemara and the Irish language', '{"co":0.68,"be":0.69,"hi":0.6,"wi":0.48,"ci":0.26,"su":-0.28,"af":-0.17,"fo":0.43,"he":0.4,"cu":1.08,"tr":0.29,"wa":0.79,"vi":0.15,"jo":-0.09,"td":1.02,"ch":0.97,"nw":1.23,"ck":0.49,"E":-0.3,"W":-0.3,"S":-0.3,"I":0.91}');
insert into tpg_t_places values (109, 'Kerry', 'Ireland', 'Killarney, Dingle and Ireland''s highest mountains', '{"co":0.49,"be":0.61,"hi":0.65,"wi":0.53,"ci":-0.42,"su":-0.32,"af":-0.26,"fo":0.54,"he":0.51,"cu":-0.02,"tr":-0.42,"wa":0.66,"vi":0.42,"jo":-0.21,"td":0.59,"ch":0.56,"nw":0.41,"ck":0.69,"E":-0.17,"W":-0.17,"S":-0.17,"I":0.52}');
insert into tpg_t_places values (110, 'Kildare', 'Ireland', 'Racehorses, the Curragh and commuter ease', '{"co":-0.63,"be":-0.57,"hi":-0.64,"wi":-0.58,"ci":0.24,"su":0.23,"af":-0.68,"fo":-0.53,"he":-0.53,"cu":-0.03,"tr":0.5,"wa":-0.58,"vi":-0.41,"jo":0.67,"td":-0.19,"ch":-0.41,"nw":0.65,"ck":-0.46,"E":-0.28,"W":-0.28,"S":-0.28,"I":0.84}');
insert into tpg_t_places values (111, 'Kilkenny', 'Ireland', 'A medieval city, craft and hurling', '{"co":-0.92,"be":-0.83,"hi":-0.24,"wi":-0.25,"ci":0.02,"su":0.34,"af":-0.61,"fo":0.57,"he":1.19,"cu":0.33,"tr":0.05,"wa":-0.36,"vi":0.59,"jo":-0.5,"td":0.38,"ch":0.04,"nw":-0.45,"ck":0.25,"E":-0.41,"W":-0.41,"S":-0.41,"I":1.22}');
insert into tpg_t_places values (112, 'Laois', 'Ireland', 'Slieve Bloom walks in the middle of things', '{"co":-0.93,"be":-0.84,"hi":0.11,"wi":0.35,"ci":-0.32,"su":-0.02,"af":-0.24,"fo":-0.1,"he":-1.45,"cu":-0.8,"tr":0.05,"wa":-0.37,"vi":-0.2,"jo":-0.5,"td":0.05,"ch":0.04,"nw":-1.16,"ck":0.18,"E":-0.41,"W":-0.41,"S":-0.41,"I":1.23}');
insert into tpg_t_places values (113, 'Leitrim', 'Ireland', 'Lakes, quiet lanes and an arty streak', '{"co":-0.36,"be":-0.3,"hi":0.42,"wi":0.65,"ci":-0.34,"su":-0.57,"af":0.48,"fo":-0.76,"he":-0.75,"cu":-0.41,"tr":-0.51,"wa":0.8,"vi":-0.11,"jo":-0.26,"td":0.54,"ch":0.02,"nw":0.13,"ck":0.46,"E":-0.21,"W":-0.21,"S":-0.21,"I":0.64}');
insert into tpg_t_places values (114, 'Limerick', 'Ireland', 'Rugby, the Shannon and storybook Adare', '{"co":-0.21,"be":-0.76,"hi":0.1,"wi":-0.23,"ci":0.63,"su":-0.35,"af":0.49,"fo":-0.09,"he":-0.11,"cu":0.65,"tr":0.35,"wa":0.1,"vi":-0.55,"jo":0.56,"td":0.65,"ch":0.62,"nw":0.23,"ck":-0.19,"E":-0.37,"W":-0.37,"S":-0.37,"I":1.12}');
insert into tpg_t_places values (115, 'Longford', 'Ireland', 'Calm water, bogland and good value', '{"co":-0.56,"be":-0.5,"hi":-0.78,"wi":0.57,"ci":-0.39,"su":-0.23,"af":0.55,"fo":-0.87,"he":-0.86,"cu":-0.7,"tr":-0.18,"wa":0.93,"vi":-0.36,"jo":-0.52,"td":0.03,"ch":0.02,"nw":-0.69,"ck":0.2,"E":-0.24,"W":-0.24,"S":-0.24,"I":0.73}');
insert into tpg_t_places values (116, 'Louth', 'Ireland', 'Carlingford, the Cooleys and two cities in reach', '{"co":0.74,"be":0.69,"hi":0.17,"wi":-0.41,"ci":0.03,"su":0.55,"af":0.24,"fo":-1.26,"he":-0.19,"cu":-0.07,"tr":0.62,"wa":-0.59,"vi":-0.33,"jo":-0.21,"td":0.62,"ch":0.06,"nw":-0.73,"ck":0.02,"E":-0.66,"W":-0.66,"S":-0.66,"I":1.98}');
insert into tpg_t_places values (117, 'Mayo', 'Ireland', 'Croagh Patrick, Achill and Westport', '{"co":0.41,"be":0.52,"hi":0.51,"wi":0.55,"ci":-0.44,"su":-0.49,"af":0.24,"fo":-0.04,"he":0.24,"cu":-0.19,"tr":-0.43,"wa":0.47,"vi":0.09,"jo":-0.39,"td":0.46,"ch":0.58,"nw":0.42,"ck":0.55,"E":-0.18,"W":-0.18,"S":-0.18,"I":0.54}');
insert into tpg_t_places values (118, 'Meath', 'Ireland', 'Newgrange, Tara and Dublin next door', '{"co":-0.24,"be":-0.34,"hi":-0.97,"wi":-0.26,"ci":0.02,"su":0.35,"af":-0.64,"fo":-0.8,"he":1.23,"cu":-0.43,"tr":0.4,"wa":-0.38,"vi":-0.21,"jo":0.25,"td":0.39,"ch":-0.62,"nw":0.98,"ck":-0.05,"E":-0.42,"W":-0.42,"S":-0.42,"I":1.26}');
insert into tpg_t_places values (119, 'Monaghan', 'Ireland', 'Drumlins, lakes and Kavanagh''s poetry', '{"co":-0.63,"be":-0.57,"hi":-0.17,"wi":0.44,"ci":-0.45,"su":-0.26,"af":0.63,"fo":-0.99,"he":-0.98,"cu":-0.54,"tr":-0.44,"wa":-0.25,"vi":-0.14,"jo":-0.6,"td":0.03,"ch":0.03,"nw":-0.79,"ck":0.26,"E":-0.28,"W":-0.28,"S":-0.28,"I":0.84}');
insert into tpg_t_places values (120, 'Offaly', 'Ireland', 'Clonmacnoise, the Shannon and Birr''s great telescope', '{"co":-0.7,"be":-0.63,"hi":-0.45,"wi":0.49,"ci":-0.49,"su":-0.29,"af":0.4,"fo":-0.59,"he":-0.59,"cu":-0.6,"tr":-0.22,"wa":0.81,"vi":-0.45,"jo":-0.66,"td":0.04,"ch":0.03,"nw":-0.87,"ck":0.2,"E":-0.31,"W":-0.31,"S":-0.31,"I":0.93}');
insert into tpg_t_places values (121, 'Roscommon', 'Ireland', 'Easy-going lakeland with ancient royal sites', '{"co":-0.59,"be":-0.53,"hi":-0.6,"wi":0.6,"ci":-0.41,"su":-0.24,"af":0.58,"fo":-0.49,"he":-0.07,"cu":-0.74,"tr":-0.4,"wa":0.98,"vi":-0.38,"jo":-0.55,"td":0.45,"ch":0.03,"nw":-0.28,"ck":0.36,"E":-0.26,"W":-0.26,"S":-0.26,"I":0.77}');
insert into tpg_t_places values (122, 'Sligo', 'Ireland', 'Yeats, surf and Benbulben', '{"co":0.58,"be":0.74,"hi":0.51,"wi":0.59,"ci":-0.41,"su":-0.46,"af":0.34,"fo":0.36,"he":0.34,"cu":-0.03,"tr":-0.4,"wa":0.37,"vi":0.12,"jo":-0.31,"td":0.66,"ch":0.43,"nw":0.16,"ck":0.62,"E":-0.26,"W":-0.26,"S":-0.26,"I":0.77}');
insert into tpg_t_places values (123, 'Tipperary', 'Ireland', 'The Rock of Cashel and the Galtee Mountains', '{"co":-0.74,"be":-0.67,"hi":0.65,"wi":0.28,"ci":-0.25,"su":-0.02,"af":0.12,"fo":0.46,"he":0.96,"cu":-0.64,"tr":-0.24,"wa":0.47,"vi":0.16,"jo":-0.4,"td":0.57,"ch":0.54,"nw":-0.36,"ck":0.47,"E":-0.33,"W":-0.33,"S":-0.33,"I":0.98}');
insert into tpg_t_places values (124, 'Tyrone', 'Northern Ireland', 'The Sperrins and a fine folk park', '{"co":-0.56,"be":-0.5,"hi":0.28,"wi":0.57,"ci":-0.39,"su":-0.23,"af":0.55,"fo":-0.47,"he":-0.07,"cu":-0.71,"tr":-0.38,"wa":0.07,"vi":-0.36,"jo":-0.3,"td":0.23,"ch":0.41,"nw":-0.69,"ck":0.31,"E":-0.25,"W":-0.25,"S":-0.25,"I":0.74}');
insert into tpg_t_places values (125, 'Waterford', 'Ireland', 'Ireland''s oldest city and the Copper Coast', '{"co":0.77,"be":1.04,"hi":0.51,"wi":0.05,"ci":-0.36,"su":0.79,"af":0.17,"fo":0.65,"he":0.61,"cu":-0.05,"tr":-0.33,"wa":-0.41,"vi":0.22,"jo":-0.14,"td":0.43,"ch":0.76,"nw":0.28,"ck":0.45,"E":-0.46,"W":-0.46,"S":-0.46,"I":1.38}');
insert into tpg_t_places values (126, 'Westmeath', 'Ireland', 'Lough Ennell, Athlone and very old pubs', '{"co":-0.96,"be":-0.87,"hi":-0.98,"wi":0.36,"ci":-0.33,"su":-0.02,"af":0.16,"fo":-0.1,"he":-0.81,"cu":-0.44,"tr":0.05,"wa":2.11,"vi":-0.63,"jo":-0.52,"td":0.05,"ch":0.04,"nw":0.26,"ck":0.06,"E":-0.42,"W":-0.42,"S":-0.42,"I":1.27}');
insert into tpg_t_places values (127, 'Wexford', 'Ireland', 'The sunny south-east, with long beaches and opera', '{"co":0.81,"be":1.04,"hi":-0.52,"wi":0.31,"ci":-0.28,"su":0.94,"af":-0.21,"fo":0.51,"he":0.48,"cu":-0.37,"tr":-0.26,"wa":-0.32,"vi":0.53,"jo":-0.44,"td":0.34,"ch":0.04,"nw":0.84,"ck":0.47,"E":-0.36,"W":-0.36,"S":-0.36,"I":1.08}');
insert into tpg_t_places values (128, 'Wicklow', 'Ireland', 'Glendalough, gardens and mountains by Dublin', '{"co":0.68,"be":0.67,"hi":1.5,"wi":0.34,"ci":-0.32,"su":0.34,"af":-1.0,"fo":-0.1,"he":0.54,"cu":-0.04,"tr":0.38,"wa":0.11,"vi":0.59,"jo":-0.13,"td":0.05,"ch":0.04,"nw":0.95,"ck":0.41,"E":-0.41,"W":-0.41,"S":-0.41,"I":1.22}');
insert into tpg_t_weights values (1, 0, '{"be":2.4,"co":1.6,"hi":-0.6,"wi":-0.2,"ci":-0.4,"cu":-0.2,"fo":-0.6,"vi":-0.4,"wa":-0.6}');
insert into tpg_t_weights values (1, 1, '{"be":-0.6,"co":-0.4,"hi":2.4,"wi":0.8,"ci":-0.4,"cu":-0.2,"fo":-0.6,"vi":-0.4,"wa":-0.6}');
insert into tpg_t_weights values (1, 2, '{"be":-0.6,"co":-0.4,"hi":-0.6,"wi":-0.2,"ci":1.6,"cu":0.8,"fo":0.4,"vi":-0.4,"wa":-0.6}');
insert into tpg_t_weights values (1, 3, '{"be":-0.6,"co":-0.4,"hi":-0.6,"wi":-0.2,"ci":-0.4,"cu":-0.2,"fo":1.4,"vi":1.6,"wa":-0.6}');
insert into tpg_t_weights values (1, 4, '{"be":-0.6,"co":-0.4,"hi":-0.6,"wi":-0.2,"ci":-0.4,"cu":-0.2,"fo":-0.6,"vi":-0.4,"wa":2.4}');
insert into tpg_t_weights values (2, 0, '{"co":2.6,"wi":0.4,"hi":-0.6,"vi":-0.4,"fo":-0.2,"wa":-0.6,"ci":-0.6,"he":-0.2}');
insert into tpg_t_weights values (2, 1, '{"co":-0.4,"wi":1.4,"hi":2.4,"vi":-0.4,"fo":-0.2,"wa":-0.6,"ci":-0.6,"he":-0.2}');
insert into tpg_t_weights values (2, 2, '{"co":-1.4,"wi":-0.6,"hi":0.4,"vi":1.6,"fo":0.8,"wa":-0.6,"ci":-0.6,"he":-0.2}');
insert into tpg_t_weights values (2, 3, '{"co":-0.4,"wi":-0.6,"hi":-1.6,"vi":-0.4,"fo":-0.2,"wa":2.4,"ci":-0.6,"he":-0.2}');
insert into tpg_t_weights values (2, 4, '{"co":-0.4,"wi":-0.6,"hi":-0.6,"vi":-0.4,"fo":-0.2,"wa":-0.6,"ci":2.4,"he":0.8}');
insert into tpg_t_weights values (3, 0, '{"be":2.2,"co":1.4,"cu":-0.8,"wa":-1.0,"su":-0.8,"ci":-0.2}');
insert into tpg_t_weights values (3, 1, '{"be":-0.8,"co":-0.6,"cu":0.2,"wa":2.0,"su":-0.8,"ci":-0.2}');
insert into tpg_t_weights values (3, 2, '{"be":0.2,"co":-0.6,"cu":0.2,"wa":-1.0,"su":2.2,"ci":-0.2}');
insert into tpg_t_weights values (3, 3, '{"be":-0.8,"co":1.4,"cu":0.2,"wa":1.0,"su":-0.8,"ci":-0.2}');
insert into tpg_t_weights values (3, 4, '{"be":-0.8,"co":-1.6,"cu":0.2,"wa":-1.0,"su":0.2,"ci":0.8}');
insert into tpg_t_weights values (4, 0, '{"td":2.4,"ch":0.4,"cu":-0.8,"ci":-0.2,"fo":-0.6,"af":-0.2,"wi":-0.6}');
insert into tpg_t_weights values (4, 1, '{"td":-0.6,"ch":-0.6,"cu":2.2,"ci":1.8,"fo":-0.6,"af":-0.2,"wi":-0.6}');
insert into tpg_t_weights values (4, 2, '{"td":-0.6,"ch":-0.6,"cu":-0.8,"ci":-0.2,"fo":2.4,"af":-0.2,"wi":-0.6}');
insert into tpg_t_weights values (4, 3, '{"td":-0.6,"ch":1.4,"cu":0.2,"ci":0.8,"fo":-0.6,"af":0.8,"wi":-0.6}');
insert into tpg_t_weights values (4, 4, '{"td":-0.6,"ch":-0.6,"cu":-0.8,"ci":-2.2,"fo":-0.6,"af":-0.2,"wi":2.4}');
insert into tpg_t_weights values (5, 0, '{"he":2.4,"cu":-0.6,"ci":-0.2,"co":-0.6,"wi":-0.4,"tr":0.2,"fo":-0.6,"vi":-0.2,"be":-0.6,"af":-0.2}');
insert into tpg_t_weights values (5, 1, '{"he":-0.6,"cu":2.4,"ci":0.8,"co":-0.6,"wi":-0.4,"tr":0.2,"fo":-0.6,"vi":-0.2,"be":-0.6,"af":-0.2}');
insert into tpg_t_weights values (5, 2, '{"he":-0.6,"cu":-0.6,"ci":-0.2,"co":2.4,"wi":1.6,"tr":-0.8,"fo":-0.6,"vi":-0.2,"be":-0.6,"af":-0.2}');
insert into tpg_t_weights values (5, 3, '{"he":-0.6,"cu":-0.6,"ci":-0.2,"co":-0.6,"wi":-0.4,"tr":0.2,"fo":2.4,"vi":0.8,"be":-0.6,"af":-0.2}');
insert into tpg_t_weights values (5, 4, '{"he":-0.6,"cu":-0.6,"ci":-0.2,"co":-0.6,"wi":-0.4,"tr":0.2,"fo":-0.6,"vi":-0.2,"be":2.4,"af":0.8}');
insert into tpg_t_weights values (6, 0, '{"co":2.4,"be":0.8,"vi":-0.8,"su":-0.6,"hi":-0.2,"ci":-0.2,"td":-0.6,"fo":-0.6}');
insert into tpg_t_weights values (6, 1, '{"co":-0.6,"be":-0.2,"vi":1.2,"su":0.4,"hi":0.8,"ci":-0.2,"td":-0.6,"fo":-0.6}');
insert into tpg_t_weights values (6, 2, '{"co":-0.6,"be":-0.2,"vi":1.2,"su":1.4,"hi":-0.2,"ci":-1.2,"td":-0.6,"fo":-0.6}');
insert into tpg_t_weights values (6, 3, '{"co":-0.6,"be":-0.2,"vi":-0.8,"su":-0.6,"hi":-0.2,"ci":-0.2,"td":2.4,"fo":-0.6}');
insert into tpg_t_weights values (6, 4, '{"co":-0.6,"be":-0.2,"vi":-0.8,"su":-0.6,"hi":-0.2,"ci":1.8,"td":-0.6,"fo":2.4}');
insert into tpg_t_weights values (7, 0, '{"ci":2.4,"cu":0.6,"ch":-0.4,"vi":-0.2,"ck":-0.4,"co":-0.4,"be":-0.2,"S":-0.2,"su":-0.2,"hi":-0.6,"wi":-0.2,"he":-0.2}');
insert into tpg_t_weights values (7, 1, '{"ci":-0.6,"cu":-0.4,"ch":1.6,"vi":0.8,"ck":1.6,"co":-0.4,"be":-0.2,"S":-0.2,"su":-0.2,"hi":-0.6,"wi":-0.2,"he":-0.2}');
insert into tpg_t_weights values (7, 2, '{"ci":-0.6,"cu":-0.4,"ch":-0.4,"vi":-0.2,"ck":-0.4,"co":1.6,"be":0.8,"S":0.8,"su":0.8,"hi":-0.6,"wi":-0.2,"he":-0.2}');
insert into tpg_t_weights values (7, 3, '{"ci":-0.6,"cu":-0.4,"ch":-0.4,"vi":-0.2,"ck":-0.4,"co":-0.4,"be":-0.2,"S":-0.2,"su":-0.2,"hi":2.4,"wi":0.8,"he":-0.2}');
insert into tpg_t_weights values (7, 4, '{"ci":-0.6,"cu":0.6,"ch":-0.4,"vi":-0.2,"ck":-0.4,"co":-0.4,"be":-0.2,"S":-0.2,"su":-0.2,"hi":-0.6,"wi":-0.2,"he":0.8}');
insert into tpg_t_weights values (8, 0, '{"hi":1.6,"wi":1.6,"su":-2.2,"cu":-0.6,"ci":-0.4,"fo":-0.4,"vi":-0.4,"co":-0.6}');
insert into tpg_t_weights values (8, 1, '{"hi":-0.4,"wi":-0.4,"su":-0.2,"cu":2.4,"ci":1.6,"fo":-0.4,"vi":-0.4,"co":-0.6}');
insert into tpg_t_weights values (8, 2, '{"hi":-0.4,"wi":-0.4,"su":-0.2,"cu":-0.6,"ci":-0.4,"fo":1.6,"vi":1.6,"co":-0.6}');
insert into tpg_t_weights values (8, 3, '{"hi":-0.4,"wi":-0.4,"su":3.8,"cu":-0.6,"ci":-0.4,"fo":-0.4,"vi":-0.4,"co":-0.6}');
insert into tpg_t_weights values (8, 4, '{"hi":-0.4,"wi":-0.4,"su":-1.2,"cu":-0.6,"ci":-0.4,"fo":-0.4,"vi":-0.4,"co":2.4}');
insert into tpg_t_weights values (9, 0, '{"cu":2.4,"td":0.8,"vi":-0.6,"ck":-0.2,"wi":-0.6,"tr":-0.4,"su":-0.4,"ch":-0.2,"jo":-0.2,"ci":-0.2}');
insert into tpg_t_weights values (9, 1, '{"cu":-0.6,"td":-0.2,"vi":2.4,"ck":0.8,"wi":-0.6,"tr":-0.4,"su":-0.4,"ch":-0.2,"jo":-0.2,"ci":-0.2}');
insert into tpg_t_weights values (9, 2, '{"cu":-0.6,"td":-0.2,"vi":-0.6,"ck":-0.2,"wi":2.4,"tr":-1.4,"su":-0.4,"ch":-0.2,"jo":-0.2,"ci":-0.2}');
insert into tpg_t_weights values (9, 3, '{"cu":-0.6,"td":-0.2,"vi":-0.6,"ck":-0.2,"wi":-0.6,"tr":-0.4,"su":1.6,"ch":0.8,"jo":0.8,"ci":-0.2}');
insert into tpg_t_weights values (9, 4, '{"cu":-0.6,"td":-0.2,"vi":-0.6,"ck":-0.2,"wi":-0.6,"tr":2.6,"su":-0.4,"ch":-0.2,"jo":-0.2,"ci":0.8}');
insert into tpg_t_weights values (10, 0, '{"vi":2.0,"af":0.75,"su":-0.25,"be":-0.5,"hi":-0.5,"wa":-0.25,"wi":-0.5,"co":-0.25,"td":-0.25}');
insert into tpg_t_weights values (10, 1, '{"vi":-1.0,"af":-0.25,"su":2.75,"be":1.5,"hi":-0.5,"wa":-0.25,"wi":-0.5,"co":-0.25,"td":-0.25}');
insert into tpg_t_weights values (10, 2, '{"vi":0.0,"af":-0.25,"su":-0.25,"be":-0.5,"hi":1.5,"wa":0.75,"wi":-0.5,"co":-0.25,"td":-0.25}');
insert into tpg_t_weights values (10, 3, '{"vi":-1.0,"af":-0.25,"su":-2.25,"be":-0.5,"hi":-0.5,"wa":-0.25,"wi":1.5,"co":0.75,"td":0.75}');
insert into tpg_t_weights values (11, 0, '{"hi":1.6,"co":1.6,"wi":0.8,"wa":-0.4,"vi":-0.4,"ci":-0.4,"cu":-0.2,"ck":-0.6,"ch":-0.2,"su":-0.8}');
insert into tpg_t_weights values (11, 1, '{"hi":-0.4,"co":-0.4,"wi":-0.2,"wa":1.6,"vi":1.6,"ci":-1.4,"cu":-0.2,"ck":-0.6,"ch":-0.2,"su":-0.8}');
insert into tpg_t_weights values (11, 2, '{"hi":-0.4,"co":-0.4,"wi":-0.2,"wa":-0.4,"vi":-0.4,"ci":2.6,"cu":0.8,"ck":-0.6,"ch":-0.2,"su":-0.8}');
insert into tpg_t_weights values (11, 3, '{"hi":-0.4,"co":-0.4,"wi":-0.2,"wa":-0.4,"vi":-0.4,"ci":-0.4,"cu":-0.2,"ck":2.4,"ch":0.8,"su":-0.8}');
insert into tpg_t_weights values (11, 4, '{"hi":-0.4,"co":-0.4,"wi":-0.2,"wa":-0.4,"vi":-0.4,"ci":-0.4,"cu":-0.2,"ck":-0.6,"ch":-0.2,"su":3.2}');
insert into tpg_t_weights values (12, 0, '{"wi":3.0,"ci":-2.4,"vi":-0.8,"co":-0.8,"jo":-0.2,"tr":-0.4}');
insert into tpg_t_weights values (12, 1, '{"wi":0.0,"ci":-0.4,"vi":2.2,"co":-0.8,"jo":-0.2,"tr":-0.4}');
insert into tpg_t_weights values (12, 2, '{"wi":-1.0,"ci":-0.4,"vi":-0.8,"co":3.2,"jo":-0.2,"tr":-0.4}');
insert into tpg_t_weights values (12, 3, '{"wi":-1.0,"ci":-0.4,"vi":0.2,"co":-0.8,"jo":0.8,"tr":1.6}');
insert into tpg_t_weights values (12, 4, '{"wi":-1.0,"ci":3.6,"vi":-0.8,"co":-0.8,"jo":-0.2,"tr":-0.4}');
insert into tpg_t_weights values (13, 0, '{"hi":2.4,"co":0.8,"wi":-0.4,"ci":0.2,"vi":-0.2,"cu":-0.6,"ch":-0.6,"af":-0.8}');
insert into tpg_t_weights values (13, 1, '{"hi":-0.6,"co":-0.2,"wi":1.6,"ci":-1.8,"vi":0.8,"cu":-0.6,"ch":-0.6,"af":-0.8}');
insert into tpg_t_weights values (13, 2, '{"hi":-0.6,"co":-0.2,"wi":-0.4,"ci":1.2,"vi":-0.2,"cu":2.4,"ch":-0.6,"af":-0.8}');
insert into tpg_t_weights values (13, 3, '{"hi":-0.6,"co":-0.2,"wi":-0.4,"ci":0.2,"vi":-0.2,"cu":-0.6,"ch":2.4,"af":-0.8}');
insert into tpg_t_weights values (13, 4, '{"hi":-0.6,"co":-0.2,"wi":-0.4,"ci":0.2,"vi":-0.2,"cu":-0.6,"ch":-0.6,"af":3.2}');
insert into tpg_t_weights values (14, 0, '{"wi":1.5,"su":-2.5,"S":0.75,"td":-0.5,"vi":-0.25,"ch":-0.25,"ci":-0.75,"cu":-0.25}');
insert into tpg_t_weights values (14, 1, '{"wi":-0.5,"su":-0.5,"S":-0.25,"td":1.5,"vi":0.75,"ch":0.75,"ci":-0.75,"cu":-0.25}');
insert into tpg_t_weights values (14, 2, '{"wi":-0.5,"su":-0.5,"S":-0.25,"td":-0.5,"vi":-0.25,"ch":-0.25,"ci":2.25,"cu":0.75}');
insert into tpg_t_weights values (14, 3, '{"wi":-0.5,"su":3.5,"S":-0.25,"td":-0.5,"vi":-0.25,"ch":-0.25,"ci":-0.75,"cu":-0.25}');
insert into tpg_t_weights values (15, 0, '{"wi":2.4,"vi":0.0,"ci":-2.2,"fo":-0.4,"jo":-0.8,"tr":-0.8,"cu":-0.4}');
insert into tpg_t_weights values (15, 1, '{"wi":-0.6,"vi":1.0,"ci":-0.2,"fo":1.6,"jo":-0.8,"tr":-0.8,"cu":-0.4}');
insert into tpg_t_weights values (15, 2, '{"wi":-0.6,"vi":0.0,"ci":-0.2,"fo":-0.4,"jo":0.2,"tr":0.2,"cu":-0.4}');
insert into tpg_t_weights values (15, 3, '{"wi":-0.6,"vi":0.0,"ci":-0.2,"fo":-0.4,"jo":1.2,"tr":2.2,"cu":-0.4}');
insert into tpg_t_weights values (15, 4, '{"wi":-0.6,"vi":-1.0,"ci":2.8,"fo":-0.4,"jo":0.2,"tr":-0.8,"cu":1.6}');
insert into tpg_t_weights values (16, 0, '{"vi":2.4,"he":1.4,"co":-0.6,"be":-0.4,"wi":-0.6,"ci":-0.2,"cu":-0.2,"jo":-0.4,"tr":-0.4,"af":-0.2}');
insert into tpg_t_weights values (16, 1, '{"vi":-0.6,"he":-0.6,"co":2.4,"be":1.6,"wi":-0.6,"ci":-0.2,"cu":-0.2,"jo":-0.4,"tr":-0.4,"af":-0.2}');
insert into tpg_t_weights values (16, 2, '{"vi":-0.6,"he":-0.6,"co":-0.6,"be":-0.4,"wi":2.4,"ci":-2.2,"cu":-0.2,"jo":-0.4,"tr":-0.4,"af":-0.2}');
insert into tpg_t_weights values (16, 3, '{"vi":-0.6,"he":0.4,"co":-0.6,"be":-0.4,"wi":-0.6,"ci":2.8,"cu":0.8,"jo":-0.4,"tr":-0.4,"af":-0.2}');
insert into tpg_t_weights values (16, 4, '{"vi":-0.6,"he":-0.6,"co":-0.6,"be":-0.4,"wi":-0.6,"ci":-0.2,"cu":-0.2,"jo":1.6,"tr":1.6,"af":0.8}');
insert into tpg_t_weights values (17, 0, '{"wi":2.4,"I":0.4,"S":0.4,"W":0.6,"ci":-0.2,"jo":-0.6,"tr":-0.8,"vi":-0.4,"hi":-0.2,"E":-0.4}');
insert into tpg_t_weights values (17, 1, '{"wi":-0.6,"I":1.4,"S":1.4,"W":0.6,"ci":0.8,"jo":-0.6,"tr":-0.8,"vi":-0.4,"hi":-0.2,"E":-0.4}');
insert into tpg_t_weights values (17, 2, '{"wi":-0.6,"I":-0.6,"S":-0.6,"W":-0.4,"ci":-0.2,"jo":1.4,"tr":1.2,"vi":-0.4,"hi":-0.2,"E":-0.4}');
insert into tpg_t_weights values (17, 3, '{"wi":-0.6,"I":-0.6,"S":-0.6,"W":-0.4,"ci":-0.2,"jo":-0.6,"tr":0.2,"vi":1.6,"hi":0.8,"E":-0.4}');
insert into tpg_t_weights values (17, 4, '{"wi":-0.6,"I":-0.6,"S":-0.6,"W":-0.4,"ci":-0.2,"jo":0.4,"tr":0.2,"vi":-0.4,"hi":-0.2,"E":1.6}');
insert into tpg_t_weights values (18, 0, '{"td":2.4,"he":0.0,"co":-0.4,"wi":-0.4,"su":0.0,"cu":-0.8,"vi":-0.4}');
insert into tpg_t_weights values (18, 1, '{"td":-0.6,"he":3.0,"co":-0.4,"wi":-0.4,"su":0.0,"cu":-0.8,"vi":-0.4}');
insert into tpg_t_weights values (18, 2, '{"td":-0.6,"he":-1.0,"co":1.6,"wi":1.6,"su":-2.0,"cu":-0.8,"vi":-0.4}');
insert into tpg_t_weights values (18, 3, '{"td":-0.6,"he":-1.0,"co":-0.4,"wi":-0.4,"su":0.0,"cu":3.2,"vi":-0.4}');
insert into tpg_t_weights values (18, 4, '{"td":-0.6,"he":-1.0,"co":-0.4,"wi":-0.4,"su":2.0,"cu":-0.8,"vi":1.6}');
insert into tpg_t_weights values (19, 0, '{"wi":2.25,"ci":-3.5,"vi":-0.5,"fo":-0.25,"tr":-1.0}');
insert into tpg_t_weights values (19, 1, '{"wi":-0.75,"ci":-0.5,"vi":1.5,"fo":0.75,"tr":-1.0}');
insert into tpg_t_weights values (19, 2, '{"wi":-0.75,"ci":0.5,"vi":-0.5,"fo":-0.25,"tr":1.0}');
insert into tpg_t_weights values (19, 3, '{"wi":-0.75,"ci":3.5,"vi":-0.5,"fo":-0.25,"tr":1.0}');
insert into tpg_t_weights values (20, 0, '{"co":3.2,"hi":-0.8,"fo":-0.6,"ci":-0.2,"he":-0.8,"tr":-0.8}');
insert into tpg_t_weights values (20, 1, '{"co":-0.8,"hi":3.2,"fo":-0.6,"ci":-0.2,"he":-0.8,"tr":-0.8}');
insert into tpg_t_weights values (20, 2, '{"co":-0.8,"hi":-0.8,"fo":2.4,"ci":0.8,"he":-0.8,"tr":-0.8}');
insert into tpg_t_weights values (20, 3, '{"co":-0.8,"hi":-0.8,"fo":-0.6,"ci":-0.2,"he":3.2,"tr":-0.8}');
insert into tpg_t_weights values (20, 4, '{"co":-0.8,"hi":-0.8,"fo":-0.6,"ci":-0.2,"he":-0.8,"tr":3.2}');
insert into tpg_t_weights values (21, 0, '{"af":3.0,"he":-0.4,"vi":-0.4,"co":-0.4,"hi":-0.4,"ci":-0.4,"wi":-0.6}');
insert into tpg_t_weights values (21, 1, '{"af":-1.0,"he":1.6,"vi":1.6,"co":-0.4,"hi":-0.4,"ci":-0.4,"wi":-0.6}');
insert into tpg_t_weights values (21, 2, '{"af":-1.0,"he":-0.4,"vi":-0.4,"co":1.6,"hi":1.6,"ci":-0.4,"wi":-0.6}');
insert into tpg_t_weights values (21, 3, '{"af":-1.0,"he":-0.4,"vi":-0.4,"co":-0.4,"hi":-0.4,"ci":2.6,"wi":-0.6}');
insert into tpg_t_weights values (21, 4, '{"af":0.0,"he":-0.4,"vi":-0.4,"co":-0.4,"hi":-0.4,"ci":-1.4,"wi":2.4}');
insert into tpg_t_weights values (22, 0, '{"jo":3.2,"tr":0.8,"vi":-0.4,"co":-0.6,"hi":-0.4,"af":-0.2,"nw":-0.4,"fo":-0.4,"wi":-0.4,"su":-0.4,"ci":0.2}');
insert into tpg_t_weights values (22, 1, '{"jo":-0.8,"tr":-0.2,"vi":0.6,"co":0.4,"hi":0.6,"af":0.8,"nw":-0.4,"fo":-0.4,"wi":-0.4,"su":-0.4,"ci":0.2}');
insert into tpg_t_weights values (22, 2, '{"jo":-0.8,"tr":-0.2,"vi":0.6,"co":-0.6,"hi":-0.4,"af":-0.2,"nw":1.6,"fo":1.6,"wi":-0.4,"su":-0.4,"ci":0.2}');
insert into tpg_t_weights values (22, 3, '{"jo":-0.8,"tr":-0.2,"vi":-0.4,"co":0.4,"hi":0.6,"af":-0.2,"nw":-0.4,"fo":-0.4,"wi":1.6,"su":-0.4,"ci":0.2}');
insert into tpg_t_weights values (22, 4, '{"jo":-0.8,"tr":-0.2,"vi":-0.4,"co":0.4,"hi":-0.4,"af":-0.2,"nw":-0.4,"fo":-0.4,"wi":-0.4,"su":1.6,"ci":-0.8}');
insert into tpg_t_weights values (23, 0, '{"tr":3.0,"E":1.6,"he":-0.2,"vi":-0.2,"wi":-0.4,"S":-0.6,"I":-0.6,"W":-0.4,"ci":-0.2}');
insert into tpg_t_weights values (23, 1, '{"tr":2.0,"E":-0.4,"he":-0.2,"vi":-0.2,"wi":-0.4,"S":-0.6,"I":-0.6,"W":-0.4,"ci":-0.2}');
insert into tpg_t_weights values (23, 2, '{"tr":-1.0,"E":-0.4,"he":0.8,"vi":0.8,"wi":-0.4,"S":-0.6,"I":-0.6,"W":-0.4,"ci":-0.2}');
insert into tpg_t_weights values (23, 3, '{"tr":-3.0,"E":-0.4,"he":-0.2,"vi":-0.2,"wi":1.6,"S":0.4,"I":0.4,"W":-0.4,"ci":-0.2}');
insert into tpg_t_weights values (23, 4, '{"tr":-1.0,"E":-0.4,"he":-0.2,"vi":-0.2,"wi":-0.4,"S":1.4,"I":1.4,"W":1.6,"ci":0.8}');
insert into tpg_t_weights values (24, 0, '{"af":-4.25,"jo":0.75,"fo":-0.25,"vi":-0.25}');
insert into tpg_t_weights values (24, 1, '{"af":-1.25,"jo":-0.25,"fo":0.75,"vi":0.75}');
insert into tpg_t_weights values (24, 2, '{"af":1.75,"jo":-0.25,"fo":-0.25,"vi":-0.25}');
insert into tpg_t_weights values (24, 3, '{"af":3.75,"jo":-0.25,"fo":-0.25,"vi":-0.25}');
insert into tpg_t_weights values (25, 0, '{"ci":2.2,"tr":-0.8,"wi":-0.6,"hi":0.4,"su":-0.4,"co":-0.4,"wa":-0.4}');
insert into tpg_t_weights values (25, 1, '{"ci":-0.8,"tr":3.2,"wi":-0.6,"hi":0.4,"su":-0.4,"co":-0.4,"wa":-0.4}');
insert into tpg_t_weights values (25, 2, '{"ci":-0.8,"tr":-0.8,"wi":2.4,"hi":0.4,"su":-0.4,"co":-0.4,"wa":-0.4}');
insert into tpg_t_weights values (25, 3, '{"ci":0.2,"tr":-0.8,"wi":-0.6,"hi":-1.6,"su":1.6,"co":-0.4,"wa":-0.4}');
insert into tpg_t_weights values (25, 4, '{"ci":-0.8,"tr":-0.8,"wi":-0.6,"hi":0.4,"su":-0.4,"co":1.6,"wa":1.6}');
insert into tpg_t_weights values (26, 0, '{"ci":3.25,"jo":0.5,"tr":-0.5,"wi":-1.5,"vi":-0.25}');
insert into tpg_t_weights values (26, 1, '{"ci":-0.75,"jo":0.5,"tr":1.5,"wi":-1.5,"vi":-0.25}');
insert into tpg_t_weights values (26, 2, '{"ci":-0.75,"jo":-0.5,"tr":-0.5,"wi":0.5,"vi":0.75}');
insert into tpg_t_weights values (26, 3, '{"ci":-1.75,"jo":-0.5,"tr":-0.5,"wi":2.5,"vi":-0.25}');
insert into tpg_t_weights values (27, 0, '{"su":2.2,"co":0.0,"S":0.8,"af":0.2,"I":-0.4,"W":-0.2,"wi":-0.4,"ci":-0.4,"cu":-0.2}');
insert into tpg_t_weights values (27, 1, '{"su":3.2,"co":-1.0,"S":-0.2,"af":-0.8,"I":-0.4,"W":-0.2,"wi":-0.4,"ci":-0.4,"cu":-0.2}');
insert into tpg_t_weights values (27, 2, '{"su":-1.8,"co":0.0,"S":-0.2,"af":0.2,"I":1.6,"W":0.8,"wi":-0.4,"ci":-0.4,"cu":-0.2}');
insert into tpg_t_weights values (27, 3, '{"su":-2.8,"co":2.0,"S":-0.2,"af":0.2,"I":-0.4,"W":-0.2,"wi":1.6,"ci":-0.4,"cu":-0.2}');
insert into tpg_t_weights values (27, 4, '{"su":-0.8,"co":-1.0,"S":-0.2,"af":0.2,"I":-0.4,"W":-0.2,"wi":-0.4,"ci":1.6,"cu":0.8}');
insert into tpg_t_weights values (28, 0, '{"wi":1.4,"ci":-2.2,"cu":-0.2,"tr":0.6,"af":0.6,"jo":-0.4,"su":0.6,"hi":-0.2,"td":-0.2}');
insert into tpg_t_weights values (28, 1, '{"wi":-0.6,"ci":2.8,"cu":0.8,"tr":0.6,"af":0.6,"jo":-0.4,"su":0.6,"hi":-0.2,"td":-0.2}');
insert into tpg_t_weights values (28, 2, '{"wi":0.4,"ci":-0.2,"cu":-0.2,"tr":-2.4,"af":0.6,"jo":-0.4,"su":0.6,"hi":-0.2,"td":-0.2}');
insert into tpg_t_weights values (28, 3, '{"wi":-0.6,"ci":-0.2,"cu":-0.2,"tr":0.6,"af":-2.4,"jo":1.6,"su":0.6,"hi":-0.2,"td":-0.2}');
insert into tpg_t_weights values (28, 4, '{"wi":-0.6,"ci":-0.2,"cu":-0.2,"tr":0.6,"af":0.6,"jo":-0.4,"su":-2.4,"hi":0.8,"td":0.8}');
insert into tpg_t_weights values (29, 0, '{"be":0.8,"he":1.6,"co":0.6,"nw":0.4,"vi":-0.2,"af":-0.6,"wi":-0.2,"fo":-0.4,"ci":-0.6}');
insert into tpg_t_weights values (29, 1, '{"be":-0.2,"he":-0.4,"co":1.6,"nw":-0.6,"vi":0.8,"af":-0.6,"wi":-0.2,"fo":-0.4,"ci":-0.6}');
insert into tpg_t_weights values (29, 2, '{"be":-0.2,"he":-1.4,"co":-1.4,"nw":-0.6,"vi":-0.2,"af":2.4,"wi":0.8,"fo":-0.4,"ci":-0.6}');
insert into tpg_t_weights values (29, 3, '{"be":-0.2,"he":0.6,"co":-0.4,"nw":1.4,"vi":-0.2,"af":-0.6,"wi":-0.2,"fo":1.6,"ci":-0.6}');
insert into tpg_t_weights values (29, 4, '{"be":-0.2,"he":-0.4,"co":-0.4,"nw":-0.6,"vi":-0.2,"af":-0.6,"wi":-0.2,"fo":-0.4,"ci":2.4}');
insert into tpg_t_weights values (30, 0, '{"E":1.6,"tr":1.4,"wi":-0.4,"co":-0.2,"I":-0.8,"nw":-0.2,"cu":-0.2}');
insert into tpg_t_weights values (30, 1, '{"E":-0.4,"tr":1.4,"wi":-0.4,"co":-0.2,"I":-0.8,"nw":-0.2,"cu":-0.2}');
insert into tpg_t_weights values (30, 2, '{"E":-0.4,"tr":-1.6,"wi":1.6,"co":0.8,"I":-0.8,"nw":-0.2,"cu":-0.2}');
insert into tpg_t_weights values (30, 3, '{"E":-0.4,"tr":-0.6,"wi":-0.4,"co":-0.2,"I":3.2,"nw":-0.2,"cu":-0.2}');
insert into tpg_t_weights values (30, 4, '{"E":-0.4,"tr":-0.6,"wi":-0.4,"co":-0.2,"I":-0.8,"nw":0.8,"cu":0.8}');
insert into tpg_t_weights values (31, 0, '{"ch":3.6,"ck":1.0,"vi":-0.2,"jo":-0.2,"wi":-0.8}');
insert into tpg_t_weights values (31, 1, '{"ch":2.6,"ck":0.0,"vi":-0.2,"jo":-0.2,"wi":-0.8}');
insert into tpg_t_weights values (31, 2, '{"ch":-1.4,"ck":0.0,"vi":0.8,"jo":0.8,"wi":-0.8}');
insert into tpg_t_weights values (31, 3, '{"ch":-4.4,"ck":0.0,"vi":-0.2,"jo":-0.2,"wi":-0.8}');
insert into tpg_t_weights values (31, 4, '{"ch":-0.4,"ck":-1.0,"vi":-0.2,"jo":-0.2,"wi":3.2}');
insert into tpg_t_weights values (32, 0, '{"ch":2.4,"ck":2.2,"td":-0.4,"vi":-0.2,"ci":-0.6,"nw":-0.8}');
insert into tpg_t_weights values (32, 1, '{"ch":1.4,"ck":0.2,"td":1.6,"vi":-0.2,"ci":-0.6,"nw":-0.8}');
insert into tpg_t_weights values (32, 2, '{"ch":-2.6,"ck":0.2,"td":-0.4,"vi":0.8,"ci":-0.6,"nw":-0.8}');
insert into tpg_t_weights values (32, 3, '{"ch":-0.6,"ck":-2.8,"td":-0.4,"vi":-0.2,"ci":2.4,"nw":-0.8}');
insert into tpg_t_weights values (32, 4, '{"ch":-0.6,"ck":0.2,"td":-0.4,"vi":-0.2,"ci":-0.6,"nw":3.2}');
insert into tpg_t_weights values (33, 0, '{"ck":3.5,"ch":-0.5,"nw":-0.5,"ci":-0.5}');
insert into tpg_t_weights values (33, 1, '{"ck":1.5,"ch":1.5,"nw":-0.5,"ci":-0.5}');
insert into tpg_t_weights values (33, 2, '{"ck":-0.5,"ch":-0.5,"nw":1.5,"ci":0.5}');
insert into tpg_t_weights values (33, 3, '{"ck":-4.5,"ch":-0.5,"nw":-0.5,"ci":0.5}');
insert into tpg_t_weights values (34, 0, '{"ck":0.75,"wi":1.5,"nw":-3.75,"td":-0.25,"ci":-0.75}');
insert into tpg_t_weights values (34, 1, '{"ck":1.75,"wi":-0.5,"nw":-0.75,"td":0.75,"ci":-0.75}');
insert into tpg_t_weights values (34, 2, '{"ck":-1.25,"wi":-0.5,"nw":3.25,"td":-0.25,"ci":-0.75}');
insert into tpg_t_weights values (34, 3, '{"ck":-1.25,"wi":-0.5,"nw":1.25,"td":-0.25,"ci":2.25}');
insert into tpg_t_weights values (35, 0, '{"ch":1.0,"vi":0.6,"jo":0.2,"td":-0.4,"ci":-0.2,"ck":-0.6,"wi":-0.2}');
insert into tpg_t_weights values (35, 1, '{"ch":2.0,"vi":-0.4,"jo":-0.8,"td":1.6,"ci":-0.2,"ck":-0.6,"wi":-0.2}');
insert into tpg_t_weights values (35, 2, '{"ch":-0.0,"vi":-0.4,"jo":2.2,"td":-0.4,"ci":0.8,"ck":-0.6,"wi":-0.2}');
insert into tpg_t_weights values (35, 3, '{"ch":-0.0,"vi":0.6,"jo":-0.8,"td":-0.4,"ci":-0.2,"ck":2.4,"wi":-0.2}');
insert into tpg_t_weights values (35, 4, '{"ch":-3.0,"vi":-0.4,"jo":-0.8,"td":-0.4,"ci":-0.2,"ck":-0.6,"wi":0.8}');
insert into tpg_t_weights values (36, 0, '{"ch":3.5,"ci":-0.5,"vi":-0.5}');
insert into tpg_t_weights values (36, 1, '{"ch":2.5,"ci":0.5,"vi":-0.5}');
insert into tpg_t_weights values (36, 2, '{"ch":-1.5,"ci":-0.5,"vi":1.5}');
insert into tpg_t_weights values (36, 3, '{"ch":-4.5,"ci":0.5,"vi":-0.5}');
insert into tpg_t_weights values (37, 0, '{"nw":2.4,"ci":2.4,"vi":-0.4,"ck":-0.6,"td":-0.2,"jo":-0.2,"ch":-0.2,"af":-0.2,"he":-0.2}');
insert into tpg_t_weights values (37, 1, '{"nw":2.4,"ci":-0.6,"vi":0.6,"ck":-0.6,"td":-0.2,"jo":-0.2,"ch":-0.2,"af":-0.2,"he":-0.2}');
insert into tpg_t_weights values (37, 2, '{"nw":-3.6,"ci":-0.6,"vi":-0.4,"ck":2.4,"td":0.8,"jo":-0.2,"ch":-0.2,"af":-0.2,"he":-0.2}');
insert into tpg_t_weights values (37, 3, '{"nw":-0.6,"ci":-0.6,"vi":0.6,"ck":-0.6,"td":-0.2,"jo":0.8,"ch":0.8,"af":-0.2,"he":-0.2}');
insert into tpg_t_weights values (37, 4, '{"nw":-0.6,"ci":-0.6,"vi":-0.4,"ck":-0.6,"td":-0.2,"jo":-0.2,"ch":-0.2,"af":0.8,"he":0.8}');
insert into tpg_t_weights values (38, 0, '{"td":2.75,"W":1.5,"I":0.75,"ch":-0.25,"vi":-0.75,"E":-0.25,"ci":-0.75,"cu":-0.5}');
insert into tpg_t_weights values (38, 1, '{"td":1.75,"W":-0.5,"I":-0.25,"ch":0.75,"vi":-0.75,"E":-0.25,"ci":-0.75,"cu":-0.5}');
insert into tpg_t_weights values (38, 2, '{"td":-1.25,"W":-0.5,"I":-0.25,"ch":-0.25,"vi":2.25,"E":0.75,"ci":-0.75,"cu":-0.5}');
insert into tpg_t_weights values (38, 3, '{"td":-3.25,"W":-0.5,"I":-0.25,"ch":-0.25,"vi":-0.75,"E":-0.25,"ci":2.25,"cu":1.5}');
insert into tpg_t_weights values (39, 0, '{"ch":3.5,"ck":-0.5,"ci":-0.5}');
insert into tpg_t_weights values (39, 1, '{"ch":2.5,"ck":1.5,"ci":-0.5}');
insert into tpg_t_weights values (39, 2, '{"ch":-2.5,"ck":-0.5,"ci":-0.5}');
insert into tpg_t_weights values (39, 3, '{"ch":-3.5,"ck":-0.5,"ci":1.5}');
insert into tpg_t_weights values (40, 0, '{"ck":2.4,"ch":2.4,"fo":-0.6,"vi":-0.2,"ci":-0.4,"nw":-0.4,"co":-0.4,"hi":-0.2,"wi":-0.6}');
insert into tpg_t_weights values (40, 1, '{"ck":-0.6,"ch":-0.6,"fo":1.4,"vi":0.8,"ci":-0.4,"nw":-0.4,"co":-0.4,"hi":-0.2,"wi":-0.6}');
insert into tpg_t_weights values (40, 2, '{"ck":-0.6,"ch":-0.6,"fo":-0.6,"vi":-0.2,"ci":2.6,"nw":1.6,"co":-0.4,"hi":-0.2,"wi":-0.6}');
insert into tpg_t_weights values (40, 3, '{"ck":-0.6,"ch":-0.6,"fo":0.4,"vi":-0.2,"ci":-0.4,"nw":-0.4,"co":1.6,"hi":0.8,"wi":-0.6}');
insert into tpg_t_weights values (40, 4, '{"ck":-0.6,"ch":-0.6,"fo":-0.6,"vi":-0.2,"ci":-1.4,"nw":-0.4,"co":-0.4,"hi":-0.2,"wi":2.4}');
