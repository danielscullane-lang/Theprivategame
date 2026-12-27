-- Transformation, version 2 of the matching. Changes no answers.
--   * Keeps the first set of results, exactly as shown, in tpg_t_versions.
--     To add another version later: save the current results there the same
--     way, then change tpg_t_best.
--   * Uses published house prices and the official 2016 referendum count.
--   * Lets the players rule places out. Limits and ruled-out places are the
--     players' own business, so they are set in the database, not here.
-- Prices: UK House Price Index semi-detached average, October 2026 (Northern
-- Ireland: national figure); Ireland: CSO mean sale price for all homes, year
-- to October 2026, at about 1.20 euros to the pound. Leave share: Electoral
-- Commission count by voting area, added up by county; null in Ireland.

create table tpg_t_profiles (
  place_id int primary key references tpg_t_places(id), price int not null,
  price_kind text not null, leave numeric, bonus numeric not null, v jsonb not null);
create table tpg_t_limits (id int primary key default 1 check (id = 1), max_price int, max_leave numeric);
create table tpg_t_out (place_id int primary key references tpg_t_places(id), player_id int references tpg_players(id));
create table tpg_t_versions (
  version int primary key, made_at timestamptz not null default now(),
  together json not null, tops json not null);   -- tops: {"1": [...], "2": [...]}

alter table tpg_t_profiles enable row level security;
alter table tpg_t_limits   enable row level security;
alter table tpg_t_out      enable row level security;
alter table tpg_t_versions enable row level security;
revoke all on tpg_t_profiles, tpg_t_limits, tpg_t_out, tpg_t_versions from public, anon, authenticated;

insert into tpg_t_versions (version, together, tops)
select 1, tpg_t_result(array[1, 2]), json_build_object('1', tpg_t_result(array[1]), '2', tpg_t_result(array[2]))
 where (select count(*) from tpg_t_done) = 2;

create function tpg_t_best(p_players int[])
returns json language sql stable security definer set search_path = public, extensions as $$
  with sums as (
    select a.player_id, w.key, sum(w.value::numeric) as w
      from tpg_t_answers a
      join tpg_t_weights q on q.question_id = a.question_id and q.choice = a.choice
      cross join lateral jsonb_each_text(q.w) w
     group by 1, 2
  ), taste as (      -- damped, so one repeated theme can't drown out the rest
    select player_id, key, sign(w) * power(abs(w), 0.75) as w from sums where w <> 0
  ), part as (
    select t.player_id, p.place_id as id, t.key, t.w, t.w * (p.v->>t.key)::numeric as s
      from taste t cross join tpg_t_profiles p
  ), raw as (
    select player_id, id, sum(s) as s from part group by 1, 2
  ), scale as (
    select player_id, avg(s) as m, nullif(stddev_pop(s), 0) as sd from raw group by 1
  ), score as (
    select r.player_id, r.id, (r.s - c.m) / c.sd + p.bonus as s
      from raw r join scale c using (player_id) join tpg_t_profiles p on p.place_id = r.id
      left join tpg_t_limits l on true
     where p.price <= coalesce(l.max_price, p.price)
       and coalesce(p.leave, 0) < coalesce(l.max_leave, 101)
       and not exists (select 1 from tpg_t_out x where x.place_id = r.id)
  ), ranked as (
    select *, rank() over (partition by player_id order by s desc) as n from score where s is not null
  ), best as (       -- lowest combined places, with the less keen player's place counted twice
    select id, sum(n) + max(n) as s, json_object_agg(player_id, n) as ranks
      from ranked where player_id = any(p_players) group by id order by 2, id limit 5
  ), why as (
    select r.id, r.label, row_number() over (partition by r.id order by r.s desc) as n
      from (select x.id, x.s, case when x.w > 0 then t.high else t.low end as label
              from (select k.id, k.key, sum(k.s / c.sd) as s, sum(k.w / c.sd) as w
                      from part k join best b using (id) join scale c using (player_id)
                     where k.player_id = any(p_players) group by 1, 2) x
              join tpg_t_traits t using (key)
             where x.s > 0) r
     where r.label is not null
  )
  select coalesce(json_agg(json_build_object(
           'id', b.id, 'name', p.name, 'nation', p.nation, 'blurb', p.blurb,
           'price', f.price, 'price_kind', f.price_kind, 'leave', f.leave, 'ranks', b.ranks,
           'why', (select json_agg(label order by n) from why where why.id = b.id and n <= 3))
           order by b.s, b.id), '[]')
    from best b join tpg_t_places p using (id) join tpg_t_profiles f on f.place_id = b.id;
$$;

create or replace function tpg_t_state(p_token uuid)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare p tpg_players; o tpg_players; mine boolean; theirs boolean; both_done boolean;
begin
  p := tpg_player(p_token);
  select * into o from tpg_players where id = 3 - p.id;
  mine := exists (select 1 from tpg_t_done where player_id = p.id);
  theirs := exists (select 1 from tpg_t_done where player_id = o.id);
  both_done := mine and theirs;
  return json_build_object(
    'submitted', mine, 'partner_submitted', theirs, 'revealed', both_done,
    'questions', (select json_agg(json_build_object(
          'id', q.id, 'section', q.section, 'body', q.body, 'options', q.options,
          'answered', a.question_id is not null, 'choice', a.choice,
          'partner_choice', case when both_done then b.choice end) order by q.id)
        from tpg_t_questions q
        left join tpg_t_answers a on a.question_id = q.id and a.player_id = p.id
        left join tpg_t_answers b on b.question_id = q.id and b.player_id = o.id),
    'together', case when both_done then tpg_t_best(array[1, 2]) end,
    'my_top', case when both_done then tpg_t_best(array[p.id]) end,
    'partner_top', case when both_done then tpg_t_best(array[o.id]) end,
    'version', case when both_done then (select coalesce(max(version), 0) + 1 from tpg_t_versions) end,
    'earlier', case when both_done then (select json_agg(json_build_object(
          'version', v.version, 'together', v.together,
          'my_top', v.tops->(p.id::text), 'partner_top', v.tops->(o.id::text)) order by v.version desc)
        from tpg_t_versions v) end,
    'limits', case when both_done then (select json_build_object('price', max_price, 'leave', max_leave) from tpg_t_limits) end,
    'ruled_out', case when both_done then (select json_agg(json_build_object('id', c.id, 'name', c.name) order by c.name)
        from tpg_t_out x join tpg_t_places c on c.id = x.place_id) end);
end $$;

create function tpg_t_rule_out(p_token uuid, p_place int, p_out boolean)
returns void language plpgsql security definer set search_path = public, extensions as $$
declare p tpg_players;
begin
  p := tpg_player(p_token);
  if (select count(*) from tpg_t_done) < 2 then raise exception 'Your matches are not ready yet'; end if;
  if p_out then
    insert into tpg_t_out (place_id, player_id)
    select id, p.id from tpg_t_places where id = p_place on conflict do nothing;
  else
    delete from tpg_t_out where place_id = p_place;
  end if;
end $$;

revoke execute on function tpg_t_best(int[]), tpg_t_state(uuid), tpg_t_rule_out(uuid, int, boolean)
  from public, anon, authenticated;
grant execute on function tpg_t_state(uuid), tpg_t_rule_out(uuid, int, boolean) to anon;

insert into tpg_t_profiles values (1, 360000, 'semi', 55.1, -1.743, '{"co":-0.504,"be":-0.454,"hi":-0.514,"wi":-0.463,"ci":0.009,"su":0.382,"af":-0.313,"fo":-1.16,"he":-1.14,"cu":-0.229,"tr":0.582,"wa":-0.46,"vi":-0.11,"jo":0.335,"td":-0.557,"ch":-0.303,"nw":0.082,"ck":-0.316,"E":0.533,"W":-0.178,"S":-0.178,"I":-0.178}');
insert into tpg_t_profiles values (2, 484000, 'semi', 47.3, -0.288, '{"co":-0.528,"be":-0.475,"hi":-0.538,"wi":-0.655,"ci":0.199,"su":0.605,"af":-0.609,"fo":0.329,"he":-0.067,"cu":0.189,"tr":0.804,"wa":0.064,"vi":0.112,"jo":0.986,"td":-0.583,"ch":-0.481,"nw":0.326,"ck":-0.391,"E":0.559,"W":-0.186,"S":-0.186,"I":-0.186}');
insert into tpg_t_profiles values (3, 447000, 'semi', 38.3, 0.087, '{"co":-0.234,"be":-0.42,"hi":-0.299,"wi":-0.729,"ci":1.016,"su":0.353,"af":-0.471,"fo":0.631,"he":-0.06,"cu":0.924,"tr":0.538,"wa":-0.184,"vi":-0.703,"jo":0.87,"td":-0.381,"ch":0.009,"nw":0.5,"ck":-0.679,"E":0.493,"W":-0.164,"S":-0.164,"I":-0.164}');
insert into tpg_t_profiles values (4, 431000, 'semi', 49.5, -0.456, '{"co":-0.561,"be":-0.505,"hi":-0.148,"wi":-0.515,"ci":0.009,"su":0.425,"af":-0.53,"fo":-0.061,"he":-0.471,"cu":-0.027,"tr":0.855,"wa":-0.222,"vi":0.601,"jo":0.823,"td":-0.62,"ch":-0.511,"nw":-0.163,"ck":-0.228,"E":0.594,"W":-0.198,"S":-0.198,"I":-0.198}');
insert into tpg_t_profiles values (5, 308000, 'semi', 50.5, -0.426, '{"co":-0.514,"be":-0.463,"hi":-0.913,"wi":-0.306,"ci":0.379,"su":0.789,"af":-0.174,"fo":-0.056,"he":0.665,"cu":0.393,"tr":0.593,"wa":0.328,"vi":0.109,"jo":0.96,"td":-0.42,"ch":-0.309,"nw":0.551,"ck":-0.313,"E":0.544,"W":-0.181,"S":-0.181,"I":-0.181}');
insert into tpg_t_profiles values (6, 272000, 'semi', 52.3, -0.486, '{"co":-0.477,"be":-0.572,"hi":-0.408,"wi":-0.584,"ci":0.24,"su":-0.014,"af":-0.072,"fo":0.396,"he":-0.081,"cu":-0.03,"tr":0.734,"wa":-0.251,"vi":0.408,"jo":0.677,"td":-0.702,"ch":-0.185,"nw":-0.185,"ck":-0.325,"E":0.673,"W":-0.224,"S":-0.224,"I":-0.224}');
insert into tpg_t_profiles values (7, 276000, 'semi', 56.5, -0.053, '{"co":0.671,"be":0.835,"hi":-0.142,"wi":0.202,"ci":-0.381,"su":0.83,"af":-0.076,"fo":0.732,"he":-0.069,"cu":0.194,"tr":-0.571,"wa":-0.493,"vi":0.812,"jo":-0.508,"td":0.333,"ch":0.01,"nw":0.088,"ck":0.416,"E":0.572,"W":-0.191,"S":-0.191,"I":-0.191}');
insert into tpg_t_profiles values (8, 217000, 'semi', 56.4, -0.177, '{"co":0.276,"be":-0.047,"hi":0.908,"wi":0.568,"ci":-0.393,"su":-0.663,"af":0.164,"fo":0.347,"he":-0.071,"cu":-0.253,"tr":-0.178,"wa":1.22,"vi":0.598,"jo":-0.301,"td":-0.136,"ch":0.011,"nw":-0.162,"ck":0.291,"E":0.59,"W":-0.197,"S":-0.197,"I":-0.197}');
insert into tpg_t_profiles values (9, 223000, 'semi', 59.1, -0.631, '{"co":-0.701,"be":-0.631,"hi":0.611,"wi":0.035,"ci":0.265,"su":-0.288,"af":0.172,"fo":-0.076,"he":0.409,"cu":-0.033,"tr":0.293,"wa":-0.277,"vi":0.752,"jo":0.185,"td":-0.372,"ch":0.231,"nw":-0.204,"ck":0.001,"E":0.742,"W":-0.247,"S":-0.247,"I":-0.247}');
insert into tpg_t_profiles values (10, 304000, 'semi', 55.3, 0.099, '{"co":0.589,"be":0.757,"hi":0.293,"wi":0.222,"ci":0.01,"su":0.913,"af":-0.187,"fo":0.805,"he":-0.076,"cu":0.213,"tr":-0.19,"wa":-0.235,"vi":0.893,"jo":-0.082,"td":-0.316,"ch":0.012,"nw":0.097,"ck":0.121,"E":0.629,"W":-0.21,"S":-0.21,"I":-0.21}');
insert into tpg_t_profiles values (11, 347000, 'semi', 56.5, -0.270, '{"co":0.579,"be":0.744,"hi":-0.154,"wi":-0.159,"ci":0.01,"su":1.124,"af":-0.323,"fo":0.364,"he":-0.075,"cu":-0.028,"tr":0.029,"wa":-0.533,"vi":0.877,"jo":-0.08,"td":-0.478,"ch":-0.17,"nw":0.095,"ck":-0.02,"E":0.618,"W":-0.206,"S":-0.206,"I":-0.206}');
insert into tpg_t_profiles values (12, 153000, 'semi', 59.5, -0.839, '{"co":0.161,"be":0.123,"hi":0.324,"wi":0.033,"ci":0.011,"su":-0.269,"af":0.607,"fo":-1.031,"he":0.849,"cu":-0.031,"tr":0.274,"wa":-0.26,"vi":-0.143,"jo":-0.09,"td":-0.16,"ch":0.42,"nw":-0.489,"ck":-0.017,"E":0.694,"W":-0.231,"S":-0.231,"I":-0.231}');
insert into tpg_t_profiles values (13, 197000, 'semi', 63.0, -1.424, '{"co":0.505,"be":0.496,"hi":-0.693,"wi":-0.185,"ci":0.011,"su":0.25,"af":0.318,"fo":-0.571,"he":-0.57,"cu":-0.308,"tr":-0.217,"wa":-0.62,"vi":0.144,"jo":-0.094,"td":-0.361,"ch":0.013,"nw":-0.507,"ck":-0.114,"E":0.719,"W":-0.24,"S":-0.24,"I":-0.24}');
insert into tpg_t_profiles values (14, 418000, 'semi', 47.1, 0.525, '{"co":0.537,"be":0.248,"hi":-0.142,"wi":-0.322,"ci":0.594,"su":1.042,"af":-0.481,"fo":0.337,"he":0.316,"cu":0.853,"tr":0.226,"wa":-0.773,"vi":0.347,"jo":0.142,"td":-0.287,"ch":-0.157,"nw":0.58,"ck":-0.267,"E":0.573,"W":-0.191,"S":-0.191,"I":-0.191}');
insert into tpg_t_profiles values (15, 386000, 'semi', 62.3, -1.378, '{"co":0.412,"be":0.254,"hi":-0.775,"wi":-0.509,"ci":0.209,"su":1.066,"af":-0.413,"fo":-0.465,"he":-0.465,"cu":-0.026,"tr":0.64,"wa":-0.219,"vi":0.117,"jo":0.59,"td":-0.612,"ch":0.011,"nw":-0.161,"ck":-0.308,"E":0.586,"W":-0.195,"S":-0.195,"I":-0.195}');
insert into tpg_t_profiles values (16, 340000, 'semi', 51.5, 0.169, '{"co":-0.471,"be":-0.565,"hi":0.072,"wi":-0.171,"ci":0.237,"su":0.475,"af":-0.324,"fo":0.849,"he":0.366,"cu":0.48,"tr":0.031,"wa":0.076,"vi":0.942,"jo":0.417,"td":-0.333,"ch":-0.182,"nw":0.102,"ck":-0.033,"E":0.664,"W":-0.221,"S":-0.221,"I":-0.221}');
insert into tpg_t_profiles values (17, 707000, 'semi', 40.1, 0.161, '{"co":-0.414,"be":-0.373,"hi":-0.58,"wi":-0.648,"ci":0.904,"su":0.475,"af":-0.762,"fo":0.864,"he":0.537,"cu":0.822,"tr":0.632,"wa":0.05,"vi":-0.804,"jo":0.774,"td":-0.458,"ch":-0.506,"nw":0.633,"ck":-0.751,"E":0.439,"W":-0.146,"S":-0.146,"I":-0.146}');
insert into tpg_t_profiles values (18, 277000, 'semi', 53.5, -0.553, '{"co":-0.46,"be":-0.415,"hi":-0.121,"wi":-0.72,"ci":1.004,"su":-0.368,"af":-0.068,"fo":0.623,"he":-0.386,"cu":0.913,"tr":0.701,"wa":-0.42,"vi":-0.695,"jo":0.86,"td":-0.245,"ch":0.295,"nw":0.494,"ck":-0.59,"E":0.487,"W":-0.162,"S":-0.162,"I":-0.162}');
insert into tpg_t_profiles values (19, 369000, 'semi', 54.0, -0.293, '{"co":0.444,"be":0.112,"hi":-0.383,"wi":-0.355,"ci":0.441,"su":0.917,"af":-0.397,"fo":-0.065,"he":0.348,"cu":0.214,"tr":0.69,"wa":0.072,"vi":0.383,"jo":0.636,"td":-0.66,"ch":-0.359,"nw":-0.174,"ck":-0.364,"E":0.632,"W":-0.211,"S":-0.211,"I":-0.211}');
insert into tpg_t_profiles values (20, 282000, 'semi', 59.2, -0.816, '{"co":-0.631,"be":-0.568,"hi":0.073,"wi":0.439,"ci":-0.444,"su":0.232,"af":-0.113,"fo":0.393,"he":-0.081,"cu":-0.286,"tr":-0.667,"wa":0.076,"vi":0.676,"jo":-0.593,"td":-0.516,"ch":-0.183,"nw":-0.47,"ck":0.157,"E":0.668,"W":-0.223,"S":-0.223,"I":-0.223}');
insert into tpg_t_profiles values (21, 566000, 'semi', 50.3, -0.646, '{"co":-0.53,"be":-0.477,"hi":-0.541,"wi":-0.658,"ci":0.2,"su":0.608,"af":-0.762,"fo":-0.058,"he":-0.068,"cu":-0.025,"tr":0.808,"wa":-0.484,"vi":0.112,"jo":0.777,"td":-0.586,"ch":-0.483,"nw":0.328,"ck":-0.393,"E":0.561,"W":-0.187,"S":-0.187,"I":-0.187}');
insert into tpg_t_profiles values (22, 264000, 'semi', 61.9, -0.979, '{"co":0.676,"be":0.546,"hi":-0.349,"wi":-0.148,"ci":-0.383,"su":1.048,"af":-0.033,"fo":-0.457,"he":-0.07,"cu":-0.026,"tr":-0.776,"wa":-0.778,"vi":0.349,"jo":-0.73,"td":-0.289,"ch":0.011,"nw":-0.159,"ck":0.073,"E":0.576,"W":-0.192,"S":-0.192,"I":-0.192}');
insert into tpg_t_profiles values (23, 374000, 'semi', 59.2, -0.272, '{"co":0.55,"be":0.254,"hi":-0.356,"wi":-0.509,"ci":0.209,"su":1.067,"af":-0.382,"fo":0.345,"he":0.718,"cu":0.199,"tr":0.64,"wa":-0.506,"vi":0.594,"jo":0.368,"td":-0.453,"ch":-0.161,"nw":0.091,"ck":-0.186,"E":0.587,"W":-0.196,"S":-0.196,"I":-0.196}');
insert into tpg_t_profiles values (24, 204000, 'semi', 59.0, -0.871, '{"co":0.371,"be":0.344,"hi":0.087,"wi":-0.205,"ci":0.283,"su":-0.601,"af":0.305,"fo":-0.082,"he":-0.63,"cu":0.269,"tr":0.314,"wa":-0.685,"vi":-0.164,"jo":0.198,"td":-0.183,"ch":0.48,"nw":-0.219,"ck":-0.139,"E":0.795,"W":-0.265,"S":-0.265,"I":-0.265}');
insert into tpg_t_profiles values (25, 265000, 'semi', 54.7, -0.625, '{"co":-0.587,"be":-0.529,"hi":-0.377,"wi":-0.539,"ci":0.645,"su":0.216,"af":-0.039,"fo":0.795,"he":-0.075,"cu":0.211,"tr":0.462,"wa":-0.536,"vi":-0.128,"jo":0.626,"td":-0.48,"ch":-0.171,"nw":0.363,"ck":-0.477,"E":0.621,"W":-0.207,"S":-0.207,"I":-0.207}');
insert into tpg_t_profiles values (26, 190000, 'semi', 66.0, -1.596, '{"co":0.316,"be":0.467,"hi":-0.652,"wi":0.238,"ci":-0.22,"su":0.733,"af":0.341,"fo":-0.536,"he":-0.082,"cu":-0.549,"tr":-0.204,"wa":-0.583,"vi":0.135,"jo":-0.344,"td":-0.523,"ch":-0.186,"nw":-0.476,"ck":-0.056,"E":0.676,"W":-0.225,"S":-0.225,"I":-0.225}');
insert into tpg_t_profiles values (27, 236000, 'semi', 48.0, -0.237, '{"co":0.245,"be":0.228,"hi":-0.695,"wi":-0.777,"ci":0.904,"su":-0.204,"af":0.071,"fo":0.309,"he":-0.063,"cu":0.986,"tr":0.574,"wa":-0.197,"vi":-0.963,"jo":0.529,"td":0.021,"ch":0.472,"nw":0.081,"ck":-0.518,"E":0.526,"W":-0.175,"S":-0.175,"I":-0.175}');
insert into tpg_t_profiles values (28, 260000, 'semi', 58.3, -0.571, '{"co":0.545,"be":0.7,"hi":-0.976,"wi":0.028,"ci":0.009,"su":0.844,"af":-0.018,"fo":0.342,"he":0.32,"cu":-0.026,"tr":-0.378,"wa":0.918,"vi":0.589,"jo":-0.076,"td":-0.449,"ch":-0.16,"nw":-0.16,"ck":-0.038,"E":0.581,"W":-0.194,"S":-0.194,"I":-0.194}');
insert into tpg_t_profiles values (29, 270000, 'semi', 59.1, -1.578, '{"co":-0.594,"be":-0.535,"hi":-0.606,"wi":-0.354,"ci":0.01,"su":0.45,"af":-0.06,"fo":-0.933,"he":-0.498,"cu":-0.27,"tr":0.467,"wa":-0.235,"vi":0.126,"jo":0.395,"td":-0.656,"ch":-0.357,"nw":-0.173,"ck":-0.288,"E":0.629,"W":-0.21,"S":-0.21,"I":-0.21}');
insert into tpg_t_profiles values (30, 207000, 'semi', 54.1, -0.217, '{"co":0.572,"be":0.734,"hi":0.503,"wi":0.773,"ci":-0.406,"su":-0.237,"af":0.219,"fo":-0.484,"he":0.746,"cu":-0.496,"tr":-0.184,"wa":-0.228,"vi":0.37,"jo":-0.542,"td":-0.141,"ch":0.19,"nw":-0.43,"ck":0.306,"E":0.61,"W":-0.203,"S":-0.203,"I":-0.203}');
insert into tpg_t_profiles values (31, 258000, 'semi', 55.0, 0.316, '{"co":0.306,"be":0.284,"hi":0.774,"wi":0.431,"ci":0.01,"su":-0.013,"af":-0.011,"fo":0.838,"he":0.801,"cu":-0.029,"tr":0.03,"wa":-0.245,"vi":0.93,"jo":0.163,"td":-0.151,"ch":0.012,"nw":-0.18,"ck":0.214,"E":0.655,"W":-0.218,"S":-0.218,"I":-0.218}');
insert into tpg_t_profiles values (32, 215000, 'semi', 57.9, -1.046, '{"co":-0.579,"be":-0.521,"hi":-0.591,"wi":-0.532,"ci":0.845,"su":0.213,"af":0.18,"fo":-0.063,"he":-0.074,"cu":0.678,"tr":0.455,"wa":-0.229,"vi":-0.376,"jo":0.617,"td":-0.474,"ch":0.191,"nw":0.095,"ck":-0.532,"E":0.613,"W":-0.204,"S":-0.204,"I":-0.204}');
insert into tpg_t_profiles values (33, 430000, 'semi', 43.2, 0.462, '{"co":-0.515,"be":-0.464,"hi":-0.331,"wi":-0.473,"ci":0.38,"su":0.591,"af":-0.485,"fo":0.321,"he":0.667,"cu":0.603,"tr":0.595,"wa":0.329,"vi":0.774,"jo":0.756,"td":-0.422,"ch":-0.47,"nw":0.553,"ck":-0.227,"E":0.545,"W":-0.182,"S":-0.182,"I":-0.182}');
insert into tpg_t_profiles values (34, 288000, 'semi', 50.6, -0.943, '{"co":-0.553,"be":-0.498,"hi":-0.564,"wi":-0.329,"ci":-0.589,"su":0.419,"af":-0.12,"fo":-0.06,"he":-0.858,"cu":-0.701,"tr":-0.177,"wa":0.639,"vi":0.593,"jo":-0.298,"td":-0.611,"ch":-0.161,"nw":-0.413,"ck":0.03,"E":0.586,"W":-0.195,"S":-0.195,"I":-0.195}');
insert into tpg_t_profiles values (35, 247000, 'semi', 59.0, -0.633, '{"co":-0.675,"be":-0.608,"hi":0.333,"wi":0.252,"ci":-0.232,"su":0.249,"af":0.041,"fo":0.42,"he":0.394,"cu":-0.306,"tr":-0.216,"wa":0.082,"vi":0.724,"jo":-0.364,"td":-0.552,"ch":0.013,"nw":-0.504,"ck":0.09,"E":0.715,"W":-0.238,"S":-0.238,"I":-0.238}');
insert into tpg_t_profiles values (36, 331000, 'semi', 52.3, 0.337, '{"co":0.16,"be":0.122,"hi":0.322,"wi":0.033,"ci":0.011,"su":0.749,"af":-0.306,"fo":0.884,"he":0.381,"cu":0.499,"tr":0.032,"wa":0.079,"vi":0.981,"jo":-0.09,"td":-0.16,"ch":0.013,"nw":0.107,"ck":0.156,"E":0.691,"W":-0.23,"S":-0.23,"I":-0.23}');
insert into tpg_t_profiles values (37, 196000, 'semi', 61.6, -1.447, '{"co":-0.52,"be":-0.469,"hi":0.06,"wi":-0.646,"ci":0.947,"su":-0.011,"af":0.249,"fo":-0.056,"he":-0.807,"cu":0.609,"tr":0.409,"wa":-0.475,"vi":-0.785,"jo":0.554,"td":-0.276,"ch":0.333,"nw":0.085,"ck":-0.584,"E":0.551,"W":-0.184,"S":-0.184,"I":-0.184}');
insert into tpg_t_profiles values (38, 226000, 'semi', 64.1, -1.649, '{"co":-0.665,"be":-0.599,"hi":-0.175,"wi":-0.396,"ci":0.251,"su":-0.014,"af":0.147,"fo":-0.558,"he":-0.558,"cu":-0.032,"tr":0.523,"wa":-0.263,"vi":-0.145,"jo":0.442,"td":-0.544,"ch":0.013,"nw":-0.496,"ck":-0.334,"E":0.704,"W":-0.235,"S":-0.235,"I":-0.235}');
insert into tpg_t_profiles values (39, 280000, 'semi', 57.2, -0.362, '{"co":0.422,"be":0.415,"hi":-1.01,"wi":-0.155,"ci":-0.195,"su":0.873,"af":-0.094,"fo":0.769,"he":0.332,"cu":-0.027,"tr":0.028,"wa":-0.225,"vi":0.854,"jo":0.15,"td":-0.465,"ch":-0.165,"nw":-0.165,"ck":0.041,"E":0.601,"W":-0.2,"S":-0.2,"I":-0.2}');
insert into tpg_t_profiles values (40, 544000, 'semi', 47.8, -0.421, '{"co":-0.523,"be":-0.471,"hi":-0.138,"wi":-0.649,"ci":0.009,"su":0.804,"af":-0.714,"fo":-0.057,"he":-0.439,"cu":-0.025,"tr":0.797,"wa":0.063,"vi":0.336,"jo":0.767,"td":-0.728,"ch":-0.639,"nw":0.085,"ck":-0.356,"E":0.554,"W":-0.185,"S":-0.185,"I":-0.185}');
insert into tpg_t_profiles values (41, 198000, 'semi', 56.2, -0.670, '{"co":0.249,"be":0.368,"hi":-0.513,"wi":-0.787,"ci":0.916,"su":-0.207,"af":0.231,"fo":0.313,"he":-0.064,"cu":0.999,"tr":0.396,"wa":-0.199,"vi":-0.976,"jo":0.536,"td":0.31,"ch":0.478,"nw":0.082,"ck":-0.436,"E":0.533,"W":-0.178,"S":-0.178,"I":-0.178}');
insert into tpg_t_profiles values (42, 298000, 'semi', 54.8, -0.431, '{"co":-0.583,"be":-0.525,"hi":-0.595,"wi":-0.536,"ci":0.01,"su":0.442,"af":-0.163,"fo":-0.063,"he":0.755,"cu":0.446,"tr":0.459,"wa":-0.231,"vi":0.625,"jo":0.621,"td":-0.644,"ch":-0.17,"nw":0.095,"ck":-0.185,"E":0.617,"W":-0.206,"S":-0.206,"I":-0.206}');
insert into tpg_t_profiles values (43, 263000, 'semi', 58.6, -1.232, '{"co":-0.438,"be":-0.394,"hi":-0.613,"wi":-0.685,"ci":0.955,"su":-0.009,"af":-0.023,"fo":0.913,"he":-0.679,"cu":0.691,"tr":0.667,"wa":-0.173,"vi":-1.038,"jo":0.642,"td":-0.358,"ch":0.008,"nw":0.47,"ck":-0.716,"E":0.464,"W":-0.155,"S":-0.155,"I":-0.155}');
insert into tpg_t_profiles values (44, 427000, 'semi', 53.3, -0.188, '{"co":0.424,"be":0.262,"hi":-0.15,"wi":-0.524,"ci":0.01,"su":1.1,"af":-0.53,"fo":-0.062,"he":0.333,"cu":-0.027,"tr":0.659,"wa":-0.521,"vi":0.612,"jo":0.379,"td":-0.631,"ch":-0.343,"nw":0.093,"ck":-0.206,"E":0.604,"W":-0.201,"S":-0.201,"I":-0.201}');
insert into tpg_t_profiles values (45, 233000, 'semi', 54.8, -0.389, '{"co":-0.522,"be":-0.47,"hi":0.06,"wi":-0.648,"ci":0.95,"su":-0.214,"af":0.086,"fo":0.707,"he":-0.067,"cu":0.823,"tr":0.603,"wa":-0.476,"vi":-0.339,"jo":0.766,"td":-0.128,"ch":0.172,"nw":0.323,"ck":-0.47,"E":0.553,"W":-0.184,"S":-0.184,"I":-0.184}');
insert into tpg_t_profiles values (46, 317000, 'semi', 53.1, -0.334, '{"co":-0.611,"be":-0.55,"hi":-0.161,"wi":-0.167,"ci":-0.21,"su":0.701,"af":-0.239,"fo":-0.066,"he":0.791,"cu":-0.277,"tr":0.255,"wa":-0.242,"vi":0.918,"jo":0.161,"td":-0.5,"ch":-0.367,"nw":-0.178,"ck":0.017,"E":0.647,"W":-0.216,"S":-0.216,"I":-0.216}');
insert into tpg_t_profiles values (47, 287000, 'semi', 57.4, -0.827, '{"co":-0.719,"be":-0.648,"hi":0.083,"wi":-0.428,"ci":0.012,"su":0.545,"af":-0.152,"fo":-0.078,"he":-0.092,"cu":-0.034,"tr":0.3,"wa":0.459,"vi":0.462,"jo":0.189,"td":-0.589,"ch":-0.209,"nw":-0.21,"ck":-0.19,"E":0.761,"W":-0.254,"S":-0.254,"I":-0.254}');
insert into tpg_t_profiles values (48, 208000, 'semi', 50.9, -0.493, '{"co":0.606,"be":0.612,"hi":-0.161,"wi":0.228,"ci":-0.43,"su":-0.013,"af":0.226,"fo":-0.513,"he":-0.078,"cu":-0.525,"tr":-0.871,"wa":0.074,"vi":0.129,"jo":-0.574,"td":0.727,"ch":0.012,"nw":-0.178,"ck":0.416,"E":-0.215,"W":0.646,"S":-0.215,"I":-0.215}');
insert into tpg_t_profiles values (49, 213000, 'semi', 53.7, -0.673, '{"co":-0.598,"be":-0.539,"hi":0.975,"wi":0.61,"ci":-0.422,"su":-0.246,"af":0.196,"fo":-0.065,"he":-0.502,"cu":-0.515,"tr":-0.412,"wa":0.072,"vi":0.127,"jo":-0.563,"td":0.369,"ch":-0.174,"nw":-0.174,"ck":0.339,"E":-0.211,"W":0.633,"S":-0.211,"I":-0.211}');
insert into tpg_t_profiles values (50, 214000, 'semi', 48.2, 0.395, '{"co":0.421,"be":0.568,"hi":0.924,"wi":0.395,"ci":-0.399,"su":-0.454,"af":0.181,"fo":-0.062,"he":0.734,"cu":-0.257,"tr":-0.599,"wa":0.069,"vi":0.364,"jo":-0.533,"td":0.675,"ch":0.011,"nw":-0.165,"ck":0.467,"E":-0.2,"W":0.6,"S":-0.2,"I":-0.2}');
insert into tpg_t_profiles values (51, 337000, 'semi', 40.0, -0.076, '{"co":-0.002,"be":-0.45,"hi":-0.51,"wi":-0.782,"ci":0.91,"su":-0.011,"af":-0.25,"fo":0.311,"he":-0.064,"cu":0.992,"tr":0.393,"wa":-0.198,"vi":-0.97,"jo":0.733,"td":0.165,"ch":0.165,"nw":0.309,"ck":-0.521,"E":-0.176,"W":0.529,"S":-0.176,"I":-0.176}');
insert into tpg_t_profiles values (52, 215000, 'semi', 45.4, -0.037, '{"co":0.577,"be":0.583,"hi":0.508,"wi":0.593,"ci":-0.41,"su":-0.012,"af":0.181,"fo":-0.489,"he":-0.488,"cu":-0.028,"tr":-0.615,"wa":-0.23,"vi":-0.127,"jo":-0.781,"td":0.693,"ch":0.011,"nw":0.36,"ck":0.407,"E":-0.205,"W":0.616,"S":-0.205,"I":-0.205}');
insert into tpg_t_profiles values (53, 183000, 'semi', 53.7, -0.501, '{"co":0.334,"be":0.493,"hi":0.078,"wi":0.252,"ci":-0.475,"su":-0.014,"af":0.406,"fo":-0.073,"he":-0.086,"cu":-0.306,"tr":-0.713,"wa":-0.267,"vi":0.143,"jo":-0.635,"td":0.803,"ch":0.013,"nw":-0.197,"ck":0.46,"E":-0.238,"W":0.714,"S":-0.238,"I":-0.238}');
insert into tpg_t_profiles values (54, 191000, 'semi', 56.9, -0.728, '{"co":0.184,"be":0.345,"hi":0.655,"wi":0.038,"ci":-0.258,"su":-0.016,"af":0.394,"fo":-0.631,"he":-0.096,"cu":-0.341,"tr":-0.517,"wa":0.091,"vi":0.159,"jo":-0.706,"td":0.248,"ch":0.015,"nw":-0.219,"ck":0.193,"E":-0.265,"W":0.795,"S":-0.265,"I":-0.265}');
insert into tpg_t_profiles values (55, 196000, 'semi', 56.4, -1.451, '{"co":-0.002,"be":-0.054,"hi":-0.167,"wi":-0.377,"ci":0.011,"su":-0.014,"af":0.303,"fo":-0.996,"he":-0.983,"cu":-0.545,"tr":0.265,"wa":-0.578,"vi":-0.411,"jo":-0.087,"td":-0.155,"ch":0.012,"nw":-0.185,"ck":-0.196,"E":-0.224,"W":0.671,"S":-0.224,"I":-0.224}');
insert into tpg_t_profiles values (56, 209000, 'semi', 54.6, -0.727, '{"co":0.317,"be":0.294,"hi":0.317,"wi":-0.382,"ci":0.473,"su":0.236,"af":0.232,"fo":-0.07,"he":-0.994,"cu":0.23,"tr":0.268,"wa":-0.585,"vi":-0.416,"jo":0.426,"td":0.579,"ch":0.41,"nw":-0.187,"ck":-0.05,"E":-0.226,"W":0.679,"S":-0.226,"I":-0.226}');
insert into tpg_t_profiles values (57, 204000, 'semi', 41.9, 0.297, '{"co":0.39,"be":0.526,"hi":0.855,"wi":0.704,"ci":-0.559,"su":-0.42,"af":0.213,"fo":-0.441,"he":0.306,"cu":-0.451,"tr":-0.748,"wa":0.335,"vi":0.337,"jo":-0.704,"td":0.625,"ch":0.01,"nw":-0.153,"ck":0.543,"E":-0.185,"W":0.555,"S":-0.185,"I":-0.185}');
insert into tpg_t_profiles values (58, 307000, 'semi', 49.6, 0.128, '{"co":-0.354,"be":-0.443,"hi":0.081,"wi":0.036,"ci":-0.242,"su":0.534,"af":-0.234,"fo":0.954,"he":0.411,"cu":-0.034,"tr":-0.225,"wa":-0.279,"vi":0.755,"jo":-0.097,"td":-0.172,"ch":0.014,"nw":0.115,"ck":0.181,"E":-0.249,"W":0.746,"S":-0.249,"I":-0.249}');
insert into tpg_t_profiles values (59, 213000, 'semi', 53.7, -0.847, '{"co":-0.6,"be":-0.541,"hi":0.751,"wi":0.612,"ci":-0.423,"su":-0.247,"af":0.197,"fo":-0.504,"he":-0.504,"cu":-0.516,"tr":-0.634,"wa":0.073,"vi":0.127,"jo":-0.564,"td":0.198,"ch":-0.175,"nw":-0.175,"ck":0.287,"E":-0.212,"W":0.635,"S":-0.212,"I":-0.212}');
insert into tpg_t_profiles values (60, 205000, 'semi', 57.1, -0.228, '{"co":0.72,"be":0.897,"hi":0.067,"wi":0.404,"ci":-0.408,"su":0.439,"af":0.23,"fo":0.361,"he":0.338,"cu":-0.263,"tr":-0.827,"wa":-0.229,"vi":0.622,"jo":-0.545,"td":0.191,"ch":0.011,"nw":0.095,"ck":0.375,"E":-0.205,"W":0.614,"S":-0.205,"I":-0.205}');
insert into tpg_t_profiles values (61, 213000, 'semi', 53.7, -1.022, '{"co":-0.53,"be":-0.478,"hi":0.663,"wi":0.712,"ci":-0.565,"su":-0.218,"af":0.174,"fo":-0.445,"he":-0.822,"cu":-0.672,"tr":-0.756,"wa":-0.21,"vi":0.112,"jo":-0.711,"td":-0.13,"ch":-0.154,"nw":-0.396,"ck":0.244,"E":-0.187,"W":0.561,"S":-0.187,"I":-0.187}');
insert into tpg_t_profiles values (62, 215000, 'semi', 51.5, -0.200, '{"co":0.759,"be":0.78,"hi":0.071,"wi":-0.562,"ci":0.672,"su":0.225,"af":0.19,"fo":-0.066,"he":-0.078,"cu":0.717,"tr":0.03,"wa":-0.242,"vi":-0.66,"jo":0.407,"td":0.202,"ch":0.202,"nw":0.1,"ck":-0.335,"E":-0.216,"W":0.648,"S":-0.216,"I":-0.216}');
insert into tpg_t_profiles values (63, 192000, 'semi', 38.9, -0.173, '{"co":0.42,"be":0.259,"hi":-0.791,"wi":-0.519,"ci":0.825,"su":-0.452,"af":0.291,"fo":-0.061,"he":-0.474,"cu":0.892,"tr":0.236,"wa":-0.224,"vi":-0.61,"jo":0.376,"td":-0.138,"ch":0.011,"nw":0.092,"ck":-0.494,"E":-0.199,"W":-0.199,"S":0.598,"I":-0.199}');
insert into tpg_t_profiles values (64, 176000, 'semi', 45.0, 0.342, '{"co":0.497,"be":0.307,"hi":0.33,"wi":0.465,"ci":-0.712,"su":-0.274,"af":0.449,"fo":-0.073,"he":0.865,"cu":-0.303,"tr":-0.214,"wa":-0.264,"vi":0.142,"jo":0.176,"td":0.412,"ch":-0.194,"nw":-0.195,"ck":0.414,"E":-0.236,"W":-0.236,"S":0.707,"I":-0.236}');
insert into tpg_t_profiles values (65, 203000, 'semi', 44.7, 0.111, '{"co":0.564,"be":0.348,"hi":0.662,"wi":0.283,"ci":-0.534,"su":-0.312,"af":0.315,"fo":-0.082,"he":-0.097,"cu":-0.344,"tr":-0.243,"wa":-0.692,"vi":-0.166,"jo":-0.105,"td":0.032,"ch":0.015,"nw":-0.221,"ck":0.182,"E":-0.268,"W":-0.268,"S":0.803,"I":-0.268}');
insert into tpg_t_profiles values (66, 220000, 'semi', 39.4, 0.439, '{"co":0.524,"be":0.386,"hi":0.661,"wi":0.709,"ci":-0.563,"su":-0.835,"af":0.142,"fo":0.329,"he":0.308,"cu":-0.455,"tr":-0.559,"wa":0.883,"vi":0.112,"jo":-0.497,"td":0.477,"ch":0.01,"nw":0.086,"ck":0.454,"E":-0.186,"W":-0.186,"S":0.559,"I":-0.186}');
insert into tpg_t_profiles values (67, 177000, 'semi', 41.9, -0.163, '{"co":0.506,"be":0.682,"hi":-0.179,"wi":-0.185,"ci":-0.234,"su":-0.545,"af":0.451,"fo":-0.074,"he":-1.055,"cu":0.244,"tr":0.033,"wa":-0.269,"vi":-0.149,"jo":-0.094,"td":0.224,"ch":0.224,"nw":-0.198,"ck":0.109,"E":-0.24,"W":-0.24,"S":0.72,"I":-0.24}');
insert into tpg_t_profiles values (68, 183000, 'semi', 46.2, -0.076, '{"co":0.476,"be":0.468,"hi":0.074,"wi":0.653,"ci":-0.682,"su":-0.513,"af":0.386,"fo":-0.07,"he":-0.082,"cu":-0.551,"tr":-0.677,"wa":-0.253,"vi":0.136,"jo":-0.345,"td":0.395,"ch":0.012,"nw":-0.187,"ck":0.459,"E":-0.226,"W":-0.226,"S":0.678,"I":-0.226}');
insert into tpg_t_profiles values (69, 238000, 'semi', 41.5, -0.102, '{"co":0.354,"be":0.134,"hi":-0.189,"wi":0.499,"ci":-0.505,"su":-0.295,"af":0.091,"fo":-0.078,"he":-0.092,"cu":-0.617,"tr":-0.758,"wa":-0.654,"vi":0.152,"jo":-0.387,"td":-0.175,"ch":-0.209,"nw":-0.209,"ck":0.178,"E":-0.253,"W":-0.253,"S":0.759,"I":-0.253}');
insert into tpg_t_profiles values (70, 218000, 'semi', 44.0, -0.516, '{"co":0.536,"be":0.395,"hi":-0.142,"wi":0.726,"ci":-0.576,"su":-0.854,"af":0.155,"fo":-0.454,"he":-0.454,"cu":-0.685,"tr":-0.571,"wa":0.065,"vi":-0.583,"jo":-0.725,"td":0.178,"ch":0.01,"nw":-0.403,"ck":0.225,"E":-0.191,"W":-0.191,"S":0.572,"I":-0.191}');
insert into tpg_t_profiles values (71, 197000, 'semi', 42.2, -0.591, '{"co":-0.467,"be":-0.561,"hi":0.307,"wi":-0.371,"ci":0.011,"su":-0.498,"af":0.292,"fo":-0.978,"he":-0.522,"cu":-0.283,"tr":0.26,"wa":-0.246,"vi":-0.404,"jo":-0.585,"td":-0.152,"ch":0.012,"nw":-0.464,"ck":-0.192,"E":-0.22,"W":-0.22,"S":0.659,"I":-0.22}');
insert into tpg_t_profiles values (72, 172000, 'semi', 46.9, -0.354, '{"co":-0.003,"be":-0.066,"hi":0.09,"wi":0.292,"ci":-0.269,"su":-0.626,"af":0.559,"fo":-0.657,"he":-0.1,"cu":-0.355,"tr":-0.539,"wa":-0.31,"vi":-0.171,"jo":-0.422,"td":0.033,"ch":0.015,"nw":-0.228,"ck":0.104,"E":-0.276,"W":-0.276,"S":0.828,"I":-0.276}');
insert into tpg_t_profiles values (73, 264000, 'semi', 32.5, -0.136, '{"co":-0.303,"be":-0.543,"hi":0.526,"wi":-0.164,"ci":0.228,"su":-0.483,"af":-0.036,"fo":-0.065,"he":-0.506,"cu":0.216,"tr":0.474,"wa":1.32,"vi":-0.391,"jo":0.159,"td":-0.147,"ch":0.012,"nw":-0.176,"ck":-0.218,"E":-0.213,"W":-0.213,"S":0.639,"I":-0.213}');
insert into tpg_t_profiles values (74, 195000, 'semi', 40.2, -0.148, '{"co":0.138,"be":0.105,"hi":-0.575,"wi":-0.699,"ci":1.025,"su":-0.012,"af":0.274,"fo":-0.061,"he":-0.072,"cu":0.888,"tr":0.235,"wa":-0.223,"vi":-0.85,"jo":0.148,"td":-0.138,"ch":0.186,"nw":0.092,"ck":-0.607,"E":-0.199,"W":-0.199,"S":0.596,"I":-0.199}');
insert into tpg_t_profiles values (75, 335000, 'semi', 35.4, 0.333, '{"co":0.686,"be":0.693,"hi":-0.444,"wi":-0.412,"ci":0.012,"su":0.255,"af":-0.339,"fo":0.431,"he":0.404,"cu":0.248,"tr":0.289,"wa":-0.631,"vi":0.146,"jo":-0.095,"td":-0.169,"ch":-0.201,"nw":0.427,"ck":-0.122,"E":-0.244,"W":-0.244,"S":0.732,"I":-0.244}');
insert into tpg_t_profiles values (76, 465000, 'semi', 25.6, 0.609, '{"co":0.12,"be":-0.174,"hi":-0.314,"wi":-0.607,"ci":0.713,"su":-0.01,"af":-0.529,"fo":1.019,"he":0.633,"cu":0.97,"tr":0.564,"wa":-0.193,"vi":-0.527,"jo":0.717,"td":0.161,"ch":-0.294,"nw":0.524,"ck":-0.41,"E":-0.172,"W":-0.172,"S":0.517,"I":-0.172}');
insert into tpg_t_profiles values (77, 210000, 'semi', 41.4, 0.453, '{"co":0.647,"be":0.654,"hi":-0.665,"wi":-0.388,"ci":0.011,"su":-0.014,"af":0.23,"fo":0.406,"he":0.844,"cu":0.234,"tr":0.032,"wa":-0.595,"vi":0.419,"jo":0.172,"td":-0.159,"ch":0.013,"nw":0.107,"ck":-0.028,"E":-0.23,"W":-0.23,"S":0.69,"I":-0.23}');
insert into tpg_t_profiles values (78, 313000, 'semi', 33.4, 0.048, '{"co":-0.348,"be":-0.418,"hi":-0.298,"wi":-0.726,"ci":1.012,"su":-0.552,"af":-0.17,"fo":0.628,"he":-0.059,"cu":0.92,"tr":0.707,"wa":-0.184,"vi":-0.7,"jo":0.867,"td":0.02,"ch":0.441,"nw":0.498,"ck":-0.492,"E":-0.164,"W":-0.164,"S":0.491,"I":-0.164}');
insert into tpg_t_profiles values (79, 218000, 'semi', 44.0, 0.416, '{"co":0.264,"be":0.39,"hi":0.871,"wi":0.717,"ci":-0.376,"su":-0.636,"af":0.153,"fo":0.333,"he":0.312,"cu":-0.243,"tr":-0.368,"wa":1.169,"vi":-0.117,"jo":-0.288,"td":0.636,"ch":0.01,"nw":0.087,"ck":0.402,"E":-0.189,"W":-0.189,"S":0.566,"I":-0.189}');
insert into tpg_t_profiles values (80, 172000, 'semi', 46.9, 0.072, '{"co":0.492,"be":0.484,"hi":0.327,"wi":0.675,"ci":-0.706,"su":-0.272,"af":0.473,"fo":-0.072,"he":-0.085,"cu":-0.301,"tr":-0.7,"wa":0.08,"vi":0.425,"jo":-0.357,"td":0.028,"ch":0.013,"nw":0.108,"ck":0.416,"E":-0.234,"W":-0.234,"S":0.701,"I":-0.234}');
insert into tpg_t_profiles values (81, 211000, 'semi', 37.6, -0.649, '{"co":-0.588,"be":-0.53,"hi":0.068,"wi":-0.35,"ci":0.222,"su":-0.7,"af":0.203,"fo":-0.925,"he":-0.075,"cu":-0.028,"tr":0.463,"wa":-0.233,"vi":-0.888,"jo":0.391,"td":-0.313,"ch":0.194,"nw":-0.171,"ck":-0.374,"E":-0.208,"W":-0.208,"S":0.623,"I":-0.208}');
insert into tpg_t_profiles values (82, 306000, 'semi', 37.9, -0.526, '{"co":-0.657,"be":-0.592,"hi":-0.173,"wi":-0.391,"ci":0.248,"su":-0.27,"af":-0.215,"fo":-0.552,"he":-0.084,"cu":-0.031,"tr":0.516,"wa":-0.599,"vi":-0.709,"jo":0.436,"td":-0.16,"ch":-0.191,"nw":0.107,"ck":-0.359,"E":-0.232,"W":-0.232,"S":0.695,"I":-0.232}');
insert into tpg_t_profiles values (83, 202000, 'semi', 49.9, -0.302, '{"co":0.516,"be":0.507,"hi":0.08,"wi":0.483,"ci":-0.739,"su":-0.015,"af":0.294,"fo":-0.075,"he":-0.089,"cu":-0.315,"tr":-0.734,"wa":-0.275,"vi":-0.152,"jo":-0.374,"td":0.428,"ch":0.013,"nw":-0.202,"ck":0.399,"E":-0.245,"W":-0.245,"S":0.735,"I":-0.245}');
insert into tpg_t_profiles values (84, 216000, 'semi', 36.8, 0.318, '{"co":0.556,"be":0.41,"hi":0.065,"wi":0.753,"ci":-0.597,"su":-0.667,"af":0.17,"fo":-0.061,"he":0.726,"cu":-0.027,"tr":-0.799,"wa":0.358,"vi":-0.123,"jo":-0.527,"td":0.507,"ch":0.185,"nw":0.347,"ck":0.456,"E":-0.198,"W":-0.198,"S":0.593,"I":-0.198}');
insert into tpg_t_profiles values (85, 238000, 'semi', 41.5, 0.194, '{"co":-0.648,"be":-0.583,"hi":0.81,"wi":0.242,"ci":-0.223,"su":-0.518,"af":0.082,"fo":0.404,"he":0.378,"cu":-0.557,"tr":-0.446,"wa":-0.256,"vi":0.416,"jo":-0.349,"td":-0.158,"ch":-0.188,"nw":0.106,"ck":0.115,"E":-0.229,"W":-0.229,"S":0.686,"I":-0.229}');
insert into tpg_t_profiles values (86, 243000, 'semi', 38.9, 0.433, '{"co":-0.567,"be":-0.511,"hi":0.71,"wi":0.395,"ci":-0.4,"su":-0.233,"af":0.051,"fo":0.353,"he":0.735,"cu":-0.027,"tr":-0.181,"wa":1.241,"vi":0.364,"jo":-0.078,"td":0.187,"ch":-0.165,"nw":0.093,"ck":0.291,"E":-0.2,"W":-0.2,"S":0.601,"I":-0.2}');
insert into tpg_t_profiles values (87, 243000, 'semi', 32.6, -0.527, '{"co":-0.151,"be":-0.375,"hi":-0.157,"wi":-0.548,"ci":0.44,"su":-0.71,"af":0.054,"fo":-0.937,"he":-0.076,"cu":0.214,"tr":0.469,"wa":-0.236,"vi":-0.9,"jo":0.396,"td":-0.146,"ch":0.012,"nw":-0.174,"ck":-0.448,"E":-0.21,"W":-0.21,"S":0.631,"I":-0.21}');
insert into tpg_t_profiles values (88, 218000, 'semi', 44.0, 0.380, '{"co":0.522,"be":0.528,"hi":0.858,"wi":0.707,"ci":-0.561,"su":-0.626,"af":0.151,"fo":-0.057,"he":0.307,"cu":-0.239,"tr":-0.557,"wa":0.88,"vi":-0.115,"jo":-0.495,"td":0.627,"ch":0.01,"nw":-0.153,"ck":0.452,"E":-0.186,"W":-0.186,"S":0.557,"I":-0.186}');
insert into tpg_t_profiles values (89, 238000, 'semi', 41.5, 0.064, '{"co":-0.656,"be":-0.591,"hi":0.572,"wi":0.457,"ci":-0.226,"su":-0.269,"af":0.084,"fo":-0.071,"he":0.849,"cu":-0.564,"tr":-0.452,"wa":0.079,"vi":0.139,"jo":-0.354,"td":0.216,"ch":0.013,"nw":-0.191,"ck":0.238,"E":-0.231,"W":-0.231,"S":0.694,"I":-0.231}');
insert into tpg_t_profiles values (90, 238000, 'semi', 41.5, -0.278, '{"co":-0.629,"be":-0.566,"hi":0.787,"wi":0.438,"ci":-0.216,"su":-0.503,"af":0.08,"fo":-0.528,"he":-0.08,"cu":-0.797,"tr":-0.201,"wa":0.076,"vi":0.133,"jo":-0.339,"td":0.207,"ch":0.012,"nw":-0.469,"ck":0.228,"E":-0.222,"W":-0.222,"S":0.666,"I":-0.222}');
insert into tpg_t_profiles values (91, 189000, 'semi', 43.5, 0.193, '{"co":0.691,"be":0.406,"hi":0.275,"wi":0.747,"ci":-0.592,"su":-0.878,"af":0.302,"fo":-0.06,"he":-0.071,"cu":-0.026,"tr":-0.793,"wa":0.067,"vi":-0.122,"jo":-0.523,"td":0.662,"ch":0.183,"nw":0.091,"ck":0.502,"E":-0.196,"W":-0.196,"S":0.589,"I":-0.196}');
insert into tpg_t_profiles values (92, 233000, 'semi', 39.1, 0.183, '{"co":-0.614,"be":-0.553,"hi":0.768,"wi":-0.167,"ci":0.01,"su":-0.492,"af":0.102,"fo":-0.067,"he":0.795,"cu":-0.029,"tr":0.257,"wa":1.027,"vi":-0.134,"jo":0.162,"td":0.026,"ch":-0.179,"nw":0.1,"ck":-0.076,"E":-0.217,"W":-0.217,"S":0.65,"I":-0.217}');
insert into tpg_t_profiles values (93, 218000, 'semi', 44.0, 0.026, '{"co":0.504,"be":0.648,"hi":0.828,"wi":0.682,"ci":-0.541,"su":-0.605,"af":0.145,"fo":-0.427,"he":-0.065,"cu":-0.644,"tr":-0.537,"wa":0.849,"vi":-0.111,"jo":-0.682,"td":0.459,"ch":0.01,"nw":-0.148,"ck":0.391,"E":-0.179,"W":-0.179,"S":0.538,"I":-0.179}');
insert into tpg_t_profiles values (94, 115000, 'semi', 44.8, -0.113, '{"co":0.632,"be":0.787,"hi":0.251,"wi":0.683,"ci":-0.542,"su":-0.804,"af":0.733,"fo":-0.055,"he":-0.427,"cu":-0.438,"tr":-0.726,"wa":0.325,"vi":-0.33,"jo":-0.479,"td":0.606,"ch":0.168,"nw":-0.148,"ck":0.414,"E":-0.18,"W":-0.18,"S":0.539,"I":-0.18}');
insert into tpg_t_profiles values (95, 231000, 'semi', 41.7, -0.924, '{"co":-0.284,"be":-0.51,"hi":-0.578,"wi":-0.337,"ci":0.418,"su":-0.233,"af":0.103,"fo":-0.891,"he":-0.476,"cu":-0.257,"tr":0.655,"wa":-0.517,"vi":-0.855,"jo":0.377,"td":-0.301,"ch":0.011,"nw":-0.165,"ck":-0.445,"E":-0.2,"W":-0.2,"S":0.6,"I":-0.2}');
insert into tpg_t_profiles values (96, 172000, 'semi', 46.9, -0.320, '{"co":0.604,"be":0.445,"hi":-0.16,"wi":0.62,"ci":-0.648,"su":0.224,"af":0.435,"fo":-0.511,"he":-0.078,"cu":-0.524,"tr":-0.868,"wa":-0.555,"vi":-0.133,"jo":-0.328,"td":0.026,"ch":0.012,"nw":-0.177,"ck":0.275,"E":-0.215,"W":-0.215,"S":0.644,"I":-0.215}');
insert into tpg_t_profiles values (97, 210000, 'semi', 50.4, 0.057, '{"co":0.68,"be":0.687,"hi":0.079,"wi":-0.187,"ci":0.506,"su":-0.281,"af":0.242,"fo":0.427,"he":0.4,"cu":0.524,"tr":0.539,"wa":0.083,"vi":-0.444,"jo":-0.094,"td":0.422,"ch":0.226,"nw":0.112,"ck":-0.108,"E":-0.242,"W":-0.242,"S":-0.242,"I":0.725}');
insert into tpg_t_profiles values (98, 210000, 'semi', 44.8, -0.269, '{"co":-0.735,"be":-0.462,"hi":-0.194,"wi":0.037,"ci":-0.253,"su":-0.302,"af":0.26,"fo":-0.08,"he":-0.094,"cu":-0.633,"tr":-0.235,"wa":-0.291,"vi":0.472,"jo":-0.396,"td":0.242,"ch":0.014,"nw":-0.549,"ck":0.254,"E":-0.259,"W":-0.259,"S":-0.259,"I":0.778}');
insert into tpg_t_profiles values (99, 256000, 'all', null, -0.568, '{"co":-0.637,"be":-0.574,"hi":0.073,"wi":0.032,"ci":-0.219,"su":0.235,"af":-0.003,"fo":-0.069,"he":-0.988,"cu":-0.548,"tr":-0.204,"wa":-0.581,"vi":-0.139,"jo":-0.599,"td":0.21,"ch":0.012,"nw":-0.475,"ck":0.108,"E":-0.225,"W":-0.225,"S":-0.225,"I":0.674}');
insert into tpg_t_profiles values (100, 227000, 'all', null, -0.932, '{"co":-0.527,"be":-0.474,"hi":-0.338,"wi":0.537,"ci":-0.371,"su":-0.422,"af":0.112,"fo":-0.443,"he":-0.817,"cu":-0.667,"tr":-0.557,"wa":1.153,"vi":-0.342,"jo":-0.495,"td":0.174,"ch":0.01,"nw":-0.153,"ck":0.182,"E":-0.186,"W":-0.186,"S":-0.186,"I":0.558}');
insert into tpg_t_profiles values (101, 274000, 'all', null, 0.448, '{"co":0.619,"be":0.796,"hi":0.308,"wi":0.435,"ci":-0.44,"su":-0.256,"af":-0.079,"fo":0.389,"he":0.364,"cu":-0.03,"tr":-0.43,"wa":0.076,"vi":0.132,"jo":-0.337,"td":0.743,"ch":0.4,"nw":0.386,"ck":0.514,"E":-0.22,"W":-0.22,"S":-0.22,"I":0.661}');
insert into tpg_t_profiles values (102, 337000, 'all', null, 0.873, '{"co":0.591,"be":0.597,"hi":0.069,"wi":0.03,"ci":0.44,"su":-0.245,"af":-0.298,"fo":0.807,"he":0.771,"cu":0.698,"tr":0.249,"wa":0.072,"vi":0.382,"jo":0.157,"td":0.538,"ch":0.381,"nw":0.368,"ck":0.174,"E":-0.21,"W":-0.21,"S":-0.21,"I":0.63}');
insert into tpg_t_profiles values (103, 210000, 'semi', 34.8, 0.065, '{"co":0.365,"be":0.338,"hi":-0.194,"wi":-0.201,"ci":0.279,"su":-0.59,"af":0.261,"fo":-0.08,"he":0.43,"cu":0.265,"tr":0.036,"wa":-0.292,"vi":-0.479,"jo":-0.398,"td":0.666,"ch":0.243,"nw":-0.55,"ck":0.027,"E":-0.26,"W":-0.26,"S":-0.26,"I":0.781}');
insert into tpg_t_profiles values (104, 206000, 'all', null, 0.375, '{"co":0.649,"be":0.808,"hi":0.852,"wi":0.702,"ci":-0.557,"su":-0.622,"af":0.203,"fo":-0.057,"he":-0.067,"cu":-0.237,"tr":-0.745,"wa":0.333,"vi":0.111,"jo":-0.491,"td":0.622,"ch":0.172,"nw":0.085,"ck":0.518,"E":-0.184,"W":-0.184,"S":-0.184,"I":0.553}');
insert into tpg_t_profiles values (105, 210000, 'semi', 45.0, 0.464, '{"co":0.772,"be":0.569,"hi":0.384,"wi":-0.212,"ci":0.013,"su":-0.017,"af":0.275,"fo":-0.084,"he":0.454,"cu":0.279,"tr":0.325,"wa":-0.308,"vi":0.5,"jo":-0.107,"td":0.256,"ch":0.257,"nw":0.127,"ck":0.18,"E":-0.275,"W":-0.275,"S":-0.275,"I":0.824}');
insert into tpg_t_profiles values (106, 475000, 'all', null, 0.565, '{"co":0.359,"be":0.222,"hi":-0.127,"wi":-0.6,"ci":0.879,"su":0.178,"af":-0.542,"fo":0.654,"he":0.626,"cu":0.959,"tr":0.736,"wa":0.059,"vi":-0.729,"jo":0.709,"td":0.298,"ch":0.159,"nw":0.518,"ck":-0.393,"E":-0.17,"W":-0.17,"S":-0.17,"I":0.511}');
insert into tpg_t_profiles values (107, 210000, 'semi', 41.4, -0.579, '{"co":-0.553,"be":-0.498,"hi":-0.146,"wi":0.564,"ci":-0.39,"su":-0.443,"af":0.195,"fo":-0.06,"he":-0.464,"cu":-0.701,"tr":-0.585,"wa":1.211,"vi":-0.121,"jo":-0.52,"td":0.182,"ch":0.011,"nw":-0.161,"ck":0.24,"E":-0.195,"W":-0.195,"S":-0.195,"I":0.586}');
insert into tpg_t_profiles values (108, 340000, 'all', null, 0.762, '{"co":0.57,"be":0.575,"hi":0.501,"wi":0.4,"ci":0.217,"su":-0.236,"af":-0.297,"fo":0.358,"he":0.335,"cu":0.906,"tr":0.24,"wa":0.663,"vi":0.122,"jo":-0.079,"td":0.683,"ch":0.367,"nw":0.616,"ck":0.29,"E":-0.203,"W":-0.203,"S":-0.203,"I":0.608}');
insert into tpg_t_profiles values (109, 284000, 'all', null, 1.025, '{"co":0.605,"be":0.754,"hi":0.794,"wi":0.654,"ci":-0.519,"su":-0.39,"af":-0.094,"fo":0.66,"he":0.631,"cu":-0.023,"tr":-0.515,"wa":0.815,"vi":0.523,"jo":-0.263,"td":0.58,"ch":0.312,"nw":0.301,"ck":0.591,"E":-0.172,"W":-0.172,"S":-0.172,"I":0.516}');
insert into tpg_t_profiles values (110, 374000, 'all', null, -0.689, '{"co":-0.604,"be":-0.544,"hi":-0.616,"wi":-0.555,"ci":0.228,"su":0.222,"af":-0.416,"fo":-0.507,"he":-0.507,"cu":-0.029,"tr":0.475,"wa":-0.551,"vi":-0.392,"jo":0.644,"td":-0.148,"ch":-0.176,"nw":0.373,"ck":-0.309,"E":-0.213,"W":-0.213,"S":-0.213,"I":0.639}');
insert into tpg_t_profiles values (111, 313000, 'all', null, 0.259, '{"co":-0.695,"be":-0.626,"hi":-0.183,"wi":-0.189,"ci":0.012,"su":0.256,"af":-0.255,"fo":0.433,"he":0.9,"cu":0.249,"tr":0.034,"wa":-0.275,"vi":0.446,"jo":-0.375,"td":0.229,"ch":0.013,"nw":-0.202,"ck":0.13,"E":-0.245,"W":-0.245,"S":-0.245,"I":0.736}');
insert into tpg_t_profiles values (112, 283000, 'all', null, -0.568, '{"co":-0.671,"be":-0.604,"hi":0.077,"wi":0.251,"ci":-0.231,"su":-0.014,"af":-0.124,"fo":-0.073,"he":-1.04,"cu":-0.577,"tr":0.033,"wa":-0.265,"vi":-0.147,"jo":-0.362,"td":0.029,"ch":0.013,"nw":-0.5,"ck":0.09,"E":-0.237,"W":-0.237,"S":-0.237,"I":0.71}');
insert into tpg_t_profiles values (113, 201000, 'all', null, -0.639, '{"co":-0.395,"be":-0.331,"hi":0.459,"wi":0.706,"ci":-0.371,"su":-0.626,"af":0.228,"fo":-0.827,"he":-0.816,"cu":-0.453,"tr":-0.556,"wa":0.879,"vi":-0.115,"jo":-0.284,"td":0.475,"ch":0.01,"nw":0.086,"ck":0.349,"E":-0.186,"W":-0.186,"S":-0.186,"I":0.557}');
insert into tpg_t_profiles values (114, 278000, 'all', null, -0.040, '{"co":-0.192,"be":-0.682,"hi":0.087,"wi":-0.206,"ci":0.559,"su":-0.311,"af":-0.116,"fo":-0.082,"he":-0.097,"cu":0.579,"tr":0.316,"wa":0.092,"vi":-0.491,"jo":0.503,"td":0.467,"ch":0.25,"nw":0.124,"ck":-0.12,"E":-0.267,"W":-0.267,"S":-0.267,"I":0.802}');
insert into tpg_t_profiles values (115, 182000, 'all', null, -1.165, '{"co":-0.523,"be":-0.471,"hi":-0.732,"wi":0.533,"ci":-0.369,"su":-0.215,"af":0.32,"fo":-0.822,"he":-0.811,"cu":-0.663,"tr":-0.167,"wa":0.875,"vi":-0.339,"jo":-0.492,"td":0.022,"ch":0.01,"nw":-0.39,"ck":0.135,"E":-0.185,"W":-0.185,"S":-0.185,"I":0.554}');
insert into tpg_t_profiles values (116, 296000, 'all', null, -0.098, '{"co":0.439,"be":0.407,"hi":0.102,"wi":-0.242,"ci":0.015,"su":0.327,"af":-0.237,"fo":-0.746,"he":-0.114,"cu":-0.042,"tr":0.371,"wa":-0.351,"vi":-0.194,"jo":-0.122,"td":0.293,"ch":0.017,"nw":-0.259,"ck":0.009,"E":-0.313,"W":-0.313,"S":-0.313,"I":0.94}');
insert into tpg_t_profiles values (117, 222000, 'all', null, 0.388, '{"co":0.537,"be":0.689,"hi":0.676,"wi":0.726,"ci":-0.576,"su":-0.643,"af":0.137,"fo":-0.059,"he":0.316,"cu":-0.245,"tr":-0.572,"wa":0.624,"vi":0.115,"jo":-0.508,"td":0.489,"ch":0.346,"nw":0.334,"ck":0.512,"E":-0.191,"W":-0.191,"S":-0.191,"I":0.572}');
insert into tpg_t_profiles values (118, 363000, 'all', null, -0.234, '{"co":-0.176,"be":-0.249,"hi":-0.711,"wi":-0.19,"ci":0.012,"su":0.256,"af":-0.442,"fo":-0.585,"he":0.902,"cu":-0.316,"tr":0.291,"wa":-0.276,"vi":-0.152,"jo":0.183,"td":0.23,"ch":-0.203,"nw":0.431,"ck":-0.024,"E":-0.246,"W":-0.246,"S":-0.246,"I":0.737}');
insert into tpg_t_profiles values (119, 218000, 'all', null, -0.856, '{"co":-0.586,"be":-0.527,"hi":-0.154,"wi":0.408,"ci":-0.412,"su":-0.241,"af":0.167,"fo":-0.92,"he":-0.908,"cu":-0.504,"tr":-0.403,"wa":-0.232,"vi":-0.128,"jo":-0.551,"td":0.025,"ch":0.011,"nw":-0.437,"ck":0.171,"E":-0.207,"W":-0.207,"S":-0.207,"I":0.62}');
insert into tpg_t_profiles values (120, 249000, 'all', null, -0.757, '{"co":-0.617,"be":-0.556,"hi":-0.396,"wi":0.43,"ci":-0.435,"su":-0.253,"af":0.028,"fo":-0.518,"he":-0.518,"cu":-0.531,"tr":-0.197,"wa":0.712,"vi":-0.4,"jo":-0.58,"td":0.026,"ch":0.012,"nw":-0.46,"ck":0.126,"E":-0.218,"W":-0.218,"S":-0.218,"I":0.653}');
insert into tpg_t_profiles values (121, 214000, 'all', null, -0.768, '{"co":-0.57,"be":-0.513,"hi":-0.581,"wi":0.581,"ci":-0.401,"su":-0.234,"af":0.182,"fo":-0.478,"he":-0.073,"cu":-0.721,"tr":-0.392,"wa":0.952,"vi":-0.37,"jo":-0.536,"td":0.351,"ch":0.011,"nw":-0.166,"ck":0.247,"E":-0.201,"W":-0.201,"S":-0.201,"I":0.603}');
insert into tpg_t_profiles values (122, 250000, 'all', null, 0.507, '{"co":0.61,"be":0.783,"hi":0.536,"wi":0.627,"ci":-0.433,"su":-0.492,"af":0.024,"fo":0.383,"he":0.359,"cu":-0.029,"tr":-0.423,"wa":0.392,"vi":0.13,"jo":-0.331,"td":0.555,"ch":0.203,"nw":0.1,"ck":0.457,"E":-0.217,"W":-0.217,"S":-0.217,"I":0.651}');
insert into tpg_t_profiles values (123, 233000, 'all', null, 0.179, '{"co":-0.648,"be":-0.584,"hi":0.566,"wi":0.242,"ci":-0.223,"su":-0.014,"af":0.107,"fo":0.404,"he":0.839,"cu":-0.558,"tr":-0.207,"wa":0.414,"vi":0.137,"jo":-0.349,"td":0.4,"ch":0.214,"nw":-0.189,"ck":0.287,"E":-0.229,"W":-0.229,"S":-0.229,"I":0.686}');
insert into tpg_t_profiles values (124, 210000, 'semi', 36.5, -0.531, '{"co":-0.627,"be":-0.564,"hi":0.309,"wi":0.639,"ci":-0.441,"su":-0.257,"af":0.221,"fo":-0.526,"he":-0.08,"cu":-0.794,"tr":-0.431,"wa":0.076,"vi":-0.407,"jo":-0.338,"td":0.206,"ch":0.207,"nw":-0.467,"ck":0.244,"E":-0.221,"W":-0.221,"S":-0.221,"I":0.663}');
insert into tpg_t_profiles values (125, 273000, 'all', null, 0.409, '{"co":0.563,"be":0.76,"hi":0.374,"wi":0.038,"ci":-0.26,"su":0.574,"af":-0.091,"fo":0.472,"he":0.442,"cu":-0.036,"tr":-0.242,"wa":-0.3,"vi":0.16,"jo":-0.104,"td":0.25,"ch":0.25,"nw":0.124,"ck":0.228,"E":-0.267,"W":-0.267,"S":-0.267,"I":0.802}');
insert into tpg_t_profiles values (126, 271000, 'all', null, -0.638, '{"co":-0.605,"be":-0.545,"hi":-0.618,"wi":0.226,"ci":-0.208,"su":-0.013,"af":-0.065,"fo":-0.066,"he":-0.508,"cu":-0.275,"tr":0.03,"wa":1.324,"vi":-0.393,"jo":-0.326,"td":0.026,"ch":0.012,"nw":0.099,"ck":0.027,"E":-0.214,"W":-0.214,"S":-0.214,"I":0.641}');
insert into tpg_t_profiles values (127, 271000, 'all', null, 0.273, '{"co":0.646,"be":0.83,"hi":-0.418,"wi":0.243,"ci":-0.224,"su":0.747,"af":-0.07,"fo":0.406,"he":0.38,"cu":-0.296,"tr":-0.208,"wa":-0.258,"vi":0.418,"jo":-0.351,"td":0.215,"ch":0.013,"nw":0.402,"ck":0.26,"E":-0.23,"W":-0.23,"S":-0.23,"I":0.689}');
insert into tpg_t_profiles values (128, 442000, 'all', null, 0.539, '{"co":0.494,"be":0.486,"hi":1.084,"wi":0.248,"ci":-0.229,"su":0.245,"af":-0.659,"fo":-0.072,"he":0.388,"cu":-0.032,"tr":0.278,"wa":0.081,"vi":0.427,"jo":-0.092,"td":0.028,"ch":0.013,"nw":0.411,"ck":0.206,"E":-0.235,"W":-0.235,"S":-0.235,"I":0.704}');
