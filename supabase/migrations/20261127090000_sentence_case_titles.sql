-- Quest titles keep the case they were typed in, instead of being stored in capitals.
-- Categories stay in capitals. Decided on 16 Nov 2026; the three functions below are
-- the ones from quest_functions.sql and edit_quest.sql with only the title line changed,
-- so their grants stay as they were.

create or replace function private.give_daily_quest(
  p_user uuid,
  p_title text,
  p_description text,
  p_objective text,
  p_icon_name text,
  p_category text,
  p_replace boolean
)
returns jsonb
language plpgsql
set search_path = ''
as $$
declare
  v_today date := (now() at time zone private.time_zone(p_user))::date;
  v_title text := btrim(coalesce(p_title, ''));
  v_category text := upper(btrim(coalesce(p_category, '')));
  v_archetype text;
  v_id uuid;
begin
  perform private.lock_progress(p_user);

  if v_title = '' or char_length(v_title) > 200
    or char_length(coalesce(p_description, '')) > 1000
    or char_length(coalesce(p_objective, '')) > 1000
    or coalesce(p_icon_name, '') !~ '^[A-Za-z0-9]{1,100}$'
    or not private.is_category(v_category) then
    perform private.fail('invalid_input');
  end if;

  if p_replace then
    -- After the aspiration or archetype changes. One that's been started or finished
    -- today stays, so changing them can't earn a second daily quest.
    if exists (
      select 1 from public.quests
      where user_id = p_user and type = 'daily'
        and (status = 'ACTIVE' or (status = 'COMPLETED' and generated_on = v_today))
    ) then
      return jsonb_build_object('quest', null, 'player', private.player_json(p_user));
    end if;
  else
    -- A daily that's been started stays until it's finished, and one a day is given.
    if exists (
      select 1 from public.quests
      where user_id = p_user and type = 'daily'
        and (generated_on = v_today or status = 'ACTIVE')
    ) then
      return jsonb_build_object('quest', null, 'player', private.player_json(p_user));
    end if;
  end if;

  delete from public.quests where user_id = p_user and type = 'daily' and status = 'AVAILABLE';

  select archetype into v_archetype from public.profiles where id = p_user;

  insert into public.quests (
    user_id, type, title, description, objective, icon_name, category, difficulty,
    duration_minutes, xp_reward, attribute_rewards, status, generated_on
  ) values (
    p_user, 'daily', v_title, nullif(btrim(coalesce(p_description, '')), ''),
    nullif(btrim(coalesce(p_objective, '')), ''), p_icon_name, v_category, 'MODERATE',
    30, private.timed_xp(30, 'MODERATE'), private.daily_attributes(v_archetype, v_category),
    'AVAILABLE', v_today
  )
  returning id into v_id;

  return jsonb_build_object('quest', private.quest_json(v_id), 'player', private.player_json(p_user));
end;
$$;


create or replace function public.create_quest(
  p_type text,
  p_title text,
  p_description text default null,
  p_category text default 'Other',
  p_duration_minutes integer default null,
  p_steps text[] default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user uuid := private.user_id();
  v_type text := lower(btrim(coalesce(p_type, '')));
  v_title text := btrim(coalesce(p_title, ''));
  v_description text := nullif(btrim(coalesce(p_description, '')), '');
  v_category text := upper(btrim(coalesce(p_category, '')));
  v_steps text[] := coalesce(p_steps, '{}');
  v_step_count integer := coalesce(array_length(p_steps, 1), 0);
  v_open_limit integer := case when lower(btrim(coalesce(p_type, ''))) = 'main' then 1 else 5 end;
  v_difficulty text;
  v_id uuid;
begin
  perform private.lock_progress(v_user);

  if v_type not in ('main', 'personal')
    or v_title = '' or char_length(v_title) > 200
    or char_length(coalesce(v_description, '')) > 1000
    or not private.is_category(v_category) then
    perform private.fail('invalid_input');
  end if;

  if v_type = 'main' then
    if p_duration_minutes is not null or v_step_count not between 3 and 10 or exists (
      select 1 from unnest(v_steps) s where btrim(coalesce(s, '')) = '' or char_length(btrim(s)) > 200
    ) then
      perform private.fail('invalid_input');
    end if;
  elsif v_step_count > 0 or coalesce(p_duration_minutes, 0) not in (15, 30, 60, 120) then
    perform private.fail('invalid_input');
  end if;

  -- One main quest and five personal quests can be open at a time
  if (select count(*) from public.quests
      where user_id = v_user and type = v_type and status <> 'COMPLETED') >= v_open_limit then
    perform private.fail('limit_reached');
  end if;

  v_difficulty := private.estimate_difficulty(v_title, v_description);

  insert into public.quests (
    user_id, type, title, description, icon_name, category, difficulty, duration_minutes,
    xp_reward, attribute_rewards, status
  ) values (
    v_user, v_type, v_title, v_description,
    case v_type when 'main' then 'iconQuestBook' else 'iconQuestHammer' end,
    v_category, v_difficulty, p_duration_minutes,
    case v_type
      when 'main' then private.xp_per_step(v_difficulty) * v_step_count
      else private.timed_xp(p_duration_minutes, v_difficulty)
    end,
    private.quest_attributes(v_category, v_difficulty, p_duration_minutes),
    'AVAILABLE'
  )
  returning id into v_id;

  insert into public.quest_steps (quest_id, user_id, position, title)
  select v_id, v_user, (s.ord - 1)::integer, btrim(s.title)
  from unnest(v_steps) with ordinality as s(title, ord);

  return jsonb_build_object('quest', private.quest_json(v_id), 'player', private.player_json(v_user));
end;
$$;


create or replace function public.update_quest(
  p_quest uuid,
  p_title text,
  p_description text default null,
  p_category text default 'Other',
  p_duration_minutes integer default null,
  p_steps text[] default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user uuid := private.user_id();
  v_quest public.quests;
  v_title text := btrim(coalesce(p_title, ''));
  v_description text := nullif(btrim(coalesce(p_description, '')), '');
  v_category text := upper(btrim(coalesce(p_category, '')));
  v_steps text[] := coalesce(p_steps, '{}');
  v_step_count integer := coalesce(array_length(p_steps, 1), 0);
  v_is_untouched boolean;
  v_difficulty text;
begin
  perform private.lock_progress(v_user);
  v_quest := private.own_quest(v_user, p_quest);

  if v_quest.type = 'daily' or v_quest.status = 'COMPLETED' then
    perform private.fail('not_allowed');
  end if;

  if v_title = '' or char_length(v_title) > 200 or char_length(coalesce(v_description, '')) > 1000 then
    perform private.fail('invalid_input');
  end if;

  v_is_untouched := v_quest.status = 'AVAILABLE' and not exists (
    select 1 from public.quest_steps where quest_id = p_quest and done_at is not null
  );

  if not v_is_untouched then
    update public.quests set title = v_title, description = v_description where id = p_quest;
    return jsonb_build_object('quest', private.quest_json(p_quest), 'player', private.player_json(v_user));
  end if;

  -- The same checks as create_quest
  if not private.is_category(v_category) then
    perform private.fail('invalid_input');
  end if;

  if v_quest.type = 'main' then
    if p_duration_minutes is not null or v_step_count not between 3 and 10 or exists (
      select 1 from unnest(v_steps) s where btrim(coalesce(s, '')) = '' or char_length(btrim(s)) > 200
    ) then
      perform private.fail('invalid_input');
    end if;
  elsif v_step_count > 0 or coalesce(p_duration_minutes, 0) not in (15, 30, 60, 120) then
    perform private.fail('invalid_input');
  end if;

  v_difficulty := private.estimate_difficulty(v_title, v_description);

  update public.quests
  set title = v_title,
    description = v_description,
    category = v_category,
    difficulty = v_difficulty,
    duration_minutes = p_duration_minutes,
    xp_reward = case v_quest.type
      when 'main' then private.xp_per_step(v_difficulty) * v_step_count
      else private.timed_xp(p_duration_minutes, v_difficulty)
    end,
    attribute_rewards = private.quest_attributes(v_category, v_difficulty, p_duration_minutes)
  where id = p_quest;

  if v_quest.type = 'main' then
    delete from public.quest_steps where quest_id = p_quest;
    insert into public.quest_steps (quest_id, user_id, position, title)
    select p_quest, v_user, (s.ord - 1)::integer, btrim(s.title)
    from unnest(v_steps) with ordinality as s(title, ord);
  end if;

  return jsonb_build_object('quest', private.quest_json(p_quest), 'player', private.player_json(v_user));
end;
$$;


-- Titles saved before this change are all capitals. Turn them into sentence case:
-- the first letter stays a capital and the rest become small letters. Steps were never
-- changed, so they're left alone. Names such as SwiftUI come out as "Swiftui" and can
-- be fixed by editing the quest.
update public.quests
set title = upper(left(lower(title), 1)) || substr(lower(title), 2)
where title = upper(title) and title <> lower(title);
