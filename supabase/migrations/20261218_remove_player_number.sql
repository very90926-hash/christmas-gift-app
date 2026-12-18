-- Christmas Gift Exchange V3: remove player-number dependency
-- selected_number column is intentionally retained for compatibility/rollback.
BEGIN;
CREATE OR REPLACE FUNCTION public.v3_host_pair_players(p_room_code text, p_host_token text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions'
AS $function$
declare
  v_room_id uuid;
  v_count integer;
  v_pair_count integer;
  v_group_no integer := 0;
  v_group_id uuid;
  v_group_size integer;
  v_idx integer := 1;
  v_players uuid[];
  i integer;
  j integer;
begin
  v_room_id := public.v3_assert_host(p_room_code,p_host_token);
  perform 1 from public.v3_rooms where id=v_room_id and status='lobby' for update;
  if not found then raise exception '房間目前不是等待加入狀態'; end if;

  select count(*) into v_count
  from public.v3_players
  where room_id=v_room_id and is_active ;
  if v_count < 2 or v_count > 19 then raise exception '至少 2 人，最多 19 人，'; end if;
  if (select count(*) from public.v3_players where room_id=v_room_id and is_active) <> v_count then
    raise exception '';
  end if;
  if (select count(*) from public.v3_players where room_id=v_room_id and is_active and seat_order is not null) <> v_count then
    raise exception '請先由主持人確認座位順序';
  end if;

  delete from public.v3_pairing_members where room_id=v_room_id;
  delete from public.v3_pairing_groups where room_id=v_room_id;

  select array_agg(id order by random()) into v_players
  from public.v3_players
  where room_id=v_room_id and is_active ;

  -- 先建立雙人組；若人數除以 2 餘 1，最後一組建立三人。
  v_pair_count := v_count / 2;
  if mod(v_count,2)=1 then v_pair_count := v_pair_count - 1; end if;

  for i in 1..v_pair_count loop
    v_group_no := v_group_no + 1;
    insert into public.v3_pairing_groups(room_id,group_no,member_count)
      values(v_room_id,v_group_no,2) returning id into v_group_id;
    for j in 1..2 loop
      insert into public.v3_pairing_members(room_id,group_id,player_id,position_in_group)
      values(v_room_id,v_group_id,v_players[v_idx],j);
      v_idx := v_idx + 1;
    end loop;
  end loop;

  if mod(v_count,2)=1 then
    v_group_no := v_group_no + 1;
    insert into public.v3_pairing_groups(room_id,group_no,member_count)
      values(v_room_id,v_group_no,3) returning id into v_group_id;
    for j in 1..3 loop
      insert into public.v3_pairing_members(room_id,group_id,player_id,position_in_group)
      values(v_room_id,v_group_id,v_players[v_idx],j);
      v_idx := v_idx + 1;
    end loop;
  end if;

  update public.v3_rooms set status='paired', updated_at=now() where id=v_room_id;
  return jsonb_build_object(
    'success',true,
    'player_count',v_count,
    'pair_groups',v_group_no,
    'two_player_groups',(select count(*) from public.v3_pairing_groups where room_id=v_room_id and member_count=2),
    'three_player_groups',(select count(*) from public.v3_pairing_groups where room_id=v_room_id and member_count=3)
  );
end;
$function$
;
CREATE OR REPLACE FUNCTION public.v3_set_seat_order(p_room_code text, p_host_token text, p_player_ids uuid[])
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions'
AS $function$
declare
  v_room_id uuid;
  v_count integer;
  v_distinct integer;
  i integer;
begin
  v_room_id := public.v3_assert_host(p_room_code, p_host_token);
  perform 1 from public.v3_rooms where id=v_room_id and status='lobby' for update;
  if not found then raise exception '目前不能調整座位順序'; end if;
  v_count := coalesce(array_length(p_player_ids,1),0);
  select count(distinct x) into v_distinct from unnest(coalesce(p_player_ids,'{}'::uuid[])) x;
  if v_count < 2 or v_count > 19 or v_count <> v_distinct then
    raise exception '座位名單需為 2 至 19 位不重複玩家';
  end if;
  if exists (
    select 1 from unnest(p_player_ids) x
    left join public.v3_players p on p.id=x and p.room_id=v_room_id
    where p.id is null or p.is_active=false
  ) then raise exception '名單含有不屬於此房間或已停用的玩家'; end if;
  if (select count(*) from public.v3_players where room_id=v_room_id and is_active) <> v_count then
    raise exception '座位名單必須包含所有已加入玩家';
  end if;
  update public.v3_players set seat_order=null where room_id=v_room_id;
  for i in 1..v_count loop
    update public.v3_players set seat_order=i where id=p_player_ids[i] and room_id=v_room_id;
  end loop;
  return jsonb_build_object('success',true,'player_count',v_count);
end;
$function$
;
CREATE OR REPLACE FUNCTION public.v3_host_initialize_gifts(p_room_code text, p_host_token text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions'
AS $function$
declare
  v_room_id uuid;
  v_status text;
  v_player_count integer;
  v_group_count integer;
  v_member_count integer;
  v_inserted integer := 0;
  v_rows integer := 0;
begin
  v_room_id := public.v3_assert_host(p_room_code, p_host_token);

  select status into v_status
  from public.v3_rooms
  where id = v_room_id
  for update;

  if v_status <> 'paired' then
    raise exception '請先完成玩家配對，才能初始化禮物';
  end if;

  if exists (
    select 1 from public.v3_game_state
    where room_id = v_room_id and first_player_selected = true
  ) then
    raise exception '已抽出第一位玩家，不能重新初始化禮物';
  end if;

  if exists (select 1 from public.v3_gift_ownership where room_id = v_room_id) then
    raise exception '此房間的初始禮物已初始化，為避免覆蓋遊戲資料，不能重複執行';
  end if;

  select count(*) into v_player_count
  from public.v3_players
  where room_id = v_room_id and is_active ;

  select count(*) into v_group_count
  from public.v3_pairing_groups
  where room_id = v_room_id;

  select count(*) into v_member_count
  from public.v3_pairing_members
  where room_id = v_room_id;

  if v_player_count < 2 or v_group_count = 0 or v_member_count <> v_player_count then
    raise exception '配對資料不完整，無法初始化禮物';
  end if;

  if exists (
    select 1
    from public.v3_pairing_groups g
    where g.room_id = v_room_id
      and g.member_count not in (2,3)
  ) then
    raise exception '配對組別人數異常，只允許 2 人組或 3 人組';
  end if;

  if exists (
    select 1
    from public.v3_pairing_groups g
    where g.room_id = v_room_id
      and g.member_count <> (
        select count(*) from public.v3_pairing_members pm where pm.group_id = g.id
      )
  ) then
    raise exception '配對組別成員數與設定不一致';
  end if;

  -- 2 人組：彼此交換原始禮物。
  insert into public.v3_gift_ownership
    (room_id, gift_owner_player_id, current_holder_player_id, transfer_count)
  select v_room_id, a.player_id, b.player_id, 0
  from public.v3_pairing_members a
  join public.v3_pairing_members b
    on b.group_id = a.group_id
   and b.position_in_group <> a.position_in_group
  join public.v3_pairing_groups g on g.id = a.group_id
  where g.room_id = v_room_id and g.member_count = 2;
  get diagnostics v_inserted = row_count;

  -- 3 人組：A 的禮物給 B、B 的禮物給 C、C 的禮物給 A。
  insert into public.v3_gift_ownership
    (room_id, gift_owner_player_id, current_holder_player_id, transfer_count)
  select v_room_id, a.player_id, b.player_id, 0
  from public.v3_pairing_members a
  join public.v3_pairing_members b
    on b.group_id = a.group_id
   and b.position_in_group = case when a.position_in_group = 3 then 1 else a.position_in_group + 1 end
  join public.v3_pairing_groups g on g.id = a.group_id
  where g.room_id = v_room_id and g.member_count = 3;
  get diagnostics v_rows = row_count;
  v_inserted := v_inserted + v_rows;

  if v_inserted <> v_player_count then
    raise exception '禮物初始化筆數不正確：預期 % 份，實際 % 份', v_player_count, v_inserted;
  end if;

  -- 同步保留舊欄位供相容性使用；正式禮物歸屬以 v3_gift_ownership 為準。
  update public.v3_players p
  set current_gift_player_id = go.gift_owner_player_id,
      gift_transfer_count = go.transfer_count
  from public.v3_gift_ownership go
  where go.room_id = v_room_id
    and go.current_holder_player_id = p.id
    and p.room_id = v_room_id;

  return jsonb_build_object(
    'success', true,
    'player_count', v_player_count,
    'gift_count', v_inserted,
    'two_player_groups', (
      select count(*) from public.v3_pairing_groups
      where room_id = v_room_id and member_count = 2
    ),
    'three_player_groups', (
      select count(*) from public.v3_pairing_groups
      where room_id = v_room_id and member_count = 3
    )
  );
end;
$function$
;
CREATE OR REPLACE FUNCTION public.v3_host_draw_first_player(p_room_code text, p_host_token text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions'
AS $function$
DECLARE
  v_room_id uuid;
  v_order uuid[];
  v_player_id uuid;
  v_player_name text;
BEGIN
  v_room_id := public.v3_assert_host(p_room_code, p_host_token);

  PERFORM 1 FROM public.v3_rooms
  WHERE id = v_room_id AND status = 'paired'
  FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION '請先完成隨機配對'; END IF;

  PERFORM 1 FROM public.v3_game_state
  WHERE room_id = v_room_id
  FOR UPDATE;

  IF (SELECT first_player_selected FROM public.v3_game_state WHERE room_id = v_room_id) THEN
    RAISE EXCEPTION '第一位玩家已經抽出';
  END IF;

  SELECT array_agg(p.id ORDER BY random())
    INTO v_order
  FROM public.v3_players p
  WHERE p.room_id = v_room_id
    AND p.is_active
    ;

  IF COALESCE(cardinality(v_order), 0) = 0 THEN
    RAISE EXCEPTION '找不到有效玩家';
  END IF;

  v_player_id := v_order[1];
  SELECT display_id
    INTO v_player_name
  FROM public.v3_players
  WHERE id = v_player_id AND room_id = v_room_id;

  UPDATE public.v3_game_state
  SET first_player_id = v_player_id,
      current_player_id = v_player_id,
      first_player_selected = true,
      turn_number = 1,
      turn_order = v_order,
      updated_at = now()
  WHERE room_id = v_room_id;

  UPDATE public.v3_rooms
  SET status = 'playing', updated_at = now()
  WHERE id = v_room_id;

  RETURN jsonb_build_object(
    'success', true,
    'player_id', v_player_id,
    'display_id', v_player_name,
    'turn_order', to_jsonb(v_order)
  );
END;
$function$
;
CREATE OR REPLACE FUNCTION public.v3_host_draw_next_player(p_room_code text, p_host_token text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions'
AS $function$
DECLARE
  v_room_id uuid;
  v_player_id uuid;
  v_name text;
BEGIN
  v_room_id := public.v3_assert_host(p_room_code, p_host_token);
  PERFORM 1 FROM public.v3_rooms
  WHERE id = v_room_id AND status = 'playing'
  FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION '房間目前不是遊戲中'; END IF;

  PERFORM 1 FROM public.v3_game_state
  WHERE room_id = v_room_id
    AND current_player_id IS NULL
    AND pending_rps IS NULL
    AND pending_roll_event_type IS NULL
  FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION '目前不需要主持人抽選下一位玩家'; END IF;

  v_player_id := public.v3_pick_next_unrolled_player(v_room_id, NULL);
  IF v_player_id IS NULL THEN
    UPDATE public.v3_game_state
    SET current_player_id = NULL, updated_at = now()
    WHERE room_id = v_room_id;
    UPDATE public.v3_rooms SET status = 'finished', updated_at = now()
    WHERE id = v_room_id;
    RETURN jsonb_build_object('success', true, 'finished', true, 'message', '所有玩家都已完成擲骰');
  END IF;

  SELECT display_id INTO v_name
  FROM public.v3_players
  WHERE id = v_player_id AND room_id = v_room_id;

  UPDATE public.v3_game_state
  SET current_player_id = v_player_id,
      turn_number = turn_number + 1,
      updated_at = now()
  WHERE room_id = v_room_id;

  RETURN jsonb_build_object(
    'success', true,
    'player_id', v_player_id,
    'display_id', v_name,
    'display_id', v_name
  );
END;
$function$
;
CREATE OR REPLACE FUNCTION public.v3_get_room_snapshot(p_room_code text, p_host_token text DEFAULT NULL::text, p_player_id uuid DEFAULT NULL::uuid, p_player_token text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions'
AS $function$
DECLARE
  v_room public.v3_rooms%ROWTYPE;
  v_authorized boolean := false;
  v_result jsonb;
BEGIN
  SELECT * INTO v_room
  FROM public.v3_rooms
  WHERE room_code = upper(trim(p_room_code));
  IF NOT FOUND THEN RAISE EXCEPTION '找不到此房間'; END IF;

  IF p_host_token IS NOT NULL AND length(trim(p_host_token)) > 0 THEN
    v_authorized := v_room.host_token_hash = encode(digest(p_host_token,'sha256'),'hex');
  ELSIF p_player_id IS NOT NULL AND p_player_token IS NOT NULL THEN
    v_authorized := EXISTS (
      SELECT 1 FROM public.v3_players p
      WHERE p.id = p_player_id AND p.room_id = v_room.id
        AND p.player_token_hash = encode(digest(p_player_token,'sha256'),'hex')
        AND p.is_active
    );
  END IF;
  IF NOT v_authorized THEN RAISE EXCEPTION '房間身分驗證失敗'; END IF;

  SELECT jsonb_build_object(
    'room_code',v_room.room_code,
    'status',v_room.status,
    'max_players',v_room.max_players,
    'players',COALESCE((
      SELECT jsonb_agg(jsonb_build_object(
        'id',p.id,
        'display_id',p.display_id,
        'seat_order',p.seat_order,
        'joined_at',p.joined_at,
        'is_active',p.is_active,
        'gift_description_1',p.gift_description_1,
        'gift_description_2',p.gift_description_2,
        'gift_description_3',p.gift_description_3,
        'has_rolled',EXISTS(
          SELECT 1 FROM public.v3_game_events e
          WHERE e.room_id=v_room.id AND e.actor_player_id=p.id
            AND e.status='completed' AND e.event_type BETWEEN 1 AND 6
            AND e.result ->> 'rps_stage' IS DISTINCT FROM 'swap_requested'
        )
      ) ORDER BY p.seat_order NULLS LAST,p.joined_at)
      FROM public.v3_players p
      WHERE p.room_id=v_room.id AND p.is_active
    ),'[]'::jsonb),
    'pairing_groups',COALESCE((
      SELECT jsonb_agg(jsonb_build_object(
        'group_no',g.group_no,
        'member_count',g.member_count,
        'members',COALESCE((
          SELECT jsonb_agg(jsonb_build_object(
            'player_id',pm.player_id,
            'display_id',p.display_id,
                'position_in_group',pm.position_in_group
          ) ORDER BY pm.position_in_group)
          FROM public.v3_pairing_members pm
          JOIN public.v3_players p ON p.id=pm.player_id
          WHERE pm.group_id=g.id
        ),'[]'::jsonb)
      ) ORDER BY g.group_no)
      FROM public.v3_pairing_groups g WHERE g.room_id=v_room.id
    ),'[]'::jsonb),
    'gift_ownership',COALESCE((
      SELECT jsonb_agg(jsonb_build_object(
        'gift_id',go.id,
        'gift_owner_player_id',go.gift_owner_player_id,
        'gift_owner_display_id',owner_p.display_id,
        'current_holder_player_id',go.current_holder_player_id,
        'current_holder_display_id',holder_p.display_id,
        'updated_at',go.updated_at
      ) ORDER BY owner_p.seat_order NULLS LAST,owner_p.display_id)
      FROM public.v3_gift_ownership go
      JOIN public.v3_players owner_p ON owner_p.id=go.gift_owner_player_id
      JOIN public.v3_players holder_p ON holder_p.id=go.current_holder_player_id
      WHERE go.room_id=v_room.id
    ),'[]'::jsonb),
    'pending_event',(
      SELECT jsonb_build_object(
        'id',e.id,
        'actor_player_id',e.actor_player_id,
        'actor_display_id',actor_p.display_id,
        'event_type',e.event_type,
        'description',e.description,
        'target_player_ids',to_jsonb(e.target_player_ids),
        'target_players',COALESCE((
          SELECT jsonb_agg(jsonb_build_object(
            'id',target_p.id,
            'display_id',target_p.display_id,
          ) ORDER BY target_list.ordinality)
          FROM unnest(e.target_player_ids) WITH ORDINALITY AS target_list(player_id,ordinality)
          JOIN public.v3_players target_p ON target_p.id=target_list.player_id
        ),'[]'::jsonb),
        'result',e.result,
        'created_at',e.created_at,
        'status',e.status
      )
      FROM public.v3_game_events e
      LEFT JOIN public.v3_players actor_p ON actor_p.id=e.actor_player_id
      WHERE e.room_id=v_room.id AND e.status='pending'
      ORDER BY e.created_at DESC LIMIT 1
    ),
    'events',COALESCE((
      SELECT jsonb_agg(jsonb_build_object(
        'id',e.id,
        'actor_player_id',e.actor_player_id,
        'actor_display_id',actor_p.display_id,
        'event_type',e.event_type,
        'description',e.description,
        'target_player_ids',to_jsonb(e.target_player_ids),
        'target_players',COALESCE((
          SELECT jsonb_agg(jsonb_build_object(
            'id',target_p.id,
            'display_id',target_p.display_id,
          ) ORDER BY target_list.ordinality)
          FROM unnest(e.target_player_ids) WITH ORDINALITY AS target_list(player_id,ordinality)
          JOIN public.v3_players target_p ON target_p.id=target_list.player_id
        ),'[]'::jsonb),
        'status',e.status,
        'result',e.result,
        'created_at',e.created_at,
        'reviewed_at',e.reviewed_at,
        'reviewed_by',e.reviewed_by
      ) ORDER BY e.created_at DESC)
      FROM (
        SELECT * FROM public.v3_game_events
        WHERE room_id=v_room.id
        ORDER BY created_at DESC LIMIT 50
      ) e
      LEFT JOIN public.v3_players actor_p ON actor_p.id=e.actor_player_id
    ),'[]'::jsonb),
    'game_state',(
      SELECT jsonb_build_object(
        'current_player_id',gs.current_player_id,
        'first_player_id',gs.first_player_id,
        'turn_number',gs.turn_number,
        'last_dice',gs.last_dice,
        'first_player_selected',COALESCE(gs.first_player_selected,false),
        'pending_roll_player_id',gs.pending_roll_player_id,
        'pending_roll_event_type',gs.pending_roll_event_type,
        'turn_order',to_jsonb(COALESCE(gs.turn_order,'{}'::uuid[])),
        'pending_rps',CASE WHEN gs.pending_rps IS NULL THEN NULL ELSE jsonb_build_object(
          'event_id',gs.pending_rps -> 'event_id',
          'player_ids',gs.pending_rps -> 'player_ids',
          'stage',COALESCE(gs.pending_rps -> 'stage','""playing""'::jsonb),
          'winner_player_id',gs.pending_rps -> 'winner_player_id',
          'winner_display_id',gs.pending_rps -> 'winner_display_id',
          'loser_player_id',gs.pending_rps -> 'loser_player_id',
          'loser_display_id',gs.pending_rps -> 'loser_display_id',
          'participants',COALESCE((
            SELECT jsonb_agg(jsonb_build_object(
              'player_id',rps_ids.player_id,
              'display_id',rps_p.display_id,
              'has_submitted',COALESCE((gs.pending_rps -> 'moves') ? rps_ids.player_id::text,false)
            ) ORDER BY rps_ids.ordinality)
            FROM jsonb_array_elements_text(gs.pending_rps -> 'player_ids')
              WITH ORDINALITY AS rps_ids(player_id,ordinality)
            JOIN public.v3_players rps_p ON rps_p.id=rps_ids.player_id::uuid
          ),'[]'::jsonb)
        ) END,
        'updated_at',gs.updated_at
      )
      FROM public.v3_game_state gs WHERE gs.room_id=v_room.id
    )
  ) INTO v_result;

  RETURN v_result;
END;
$function$
;
CREATE OR REPLACE FUNCTION public.v3_player_submit_event_targets(p_room_code text, p_player_id uuid, p_player_token text, p_target_player_ids uuid[])
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions'
AS $function$
DECLARE
  v_room_id uuid;
  v_state public.v3_game_state%ROWTYPE;
  v_expected integer;
  v_distinct integer;
  v_event_id uuid;
  v_description text;
BEGIN
  v_room_id := public.v3_assert_player(p_room_code, p_player_id, p_player_token);
  PERFORM 1 FROM public.v3_rooms
  WHERE id = v_room_id AND status = 'playing'
  FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION '房間尚未開始'; END IF;

  SELECT * INTO v_state
  FROM public.v3_game_state
  WHERE room_id = v_room_id
  FOR UPDATE;

  IF v_state.pending_roll_player_id IS DISTINCT FROM p_player_id
     OR v_state.current_player_id IS DISTINCT FROM p_player_id
     OR v_state.pending_roll_event_type NOT IN (3,5,6) THEN
    RAISE EXCEPTION '目前沒有等待你選擇對象的事件';
  END IF;

  v_expected := CASE WHEN v_state.pending_roll_event_type IN (3,5) THEN 1 ELSE 2 END;
  SELECT count(DISTINCT x) INTO v_distinct
  FROM unnest(COALESCE(p_target_player_ids, '{}'::uuid[])) x;

  IF COALESCE(array_length(p_target_player_ids,1),0) <> v_expected
     OR v_distinct <> v_expected THEN
    RAISE EXCEPTION '選擇對象人數不正確或有重複';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM unnest(p_target_player_ids) x
    LEFT JOIN public.v3_players p
      ON p.id = x AND p.room_id = v_room_id AND p.is_active
    WHERE p.id IS NULL OR p.id = p_player_id
  ) THEN
    RAISE EXCEPTION '只能選擇同房間的其他有效玩家';
  END IF;

  v_description := CASE
    WHEN v_state.pending_roll_event_type = 3 THEN '指定交換'
    WHEN v_state.pending_roll_event_type = 5 THEN '聖誕盲盒：玩家 ID 跑馬燈'
    ELSE '聖誕惡魔王：指定兩人猜拳'
  END;

  INSERT INTO public.v3_game_events
    (room_id, actor_player_id, event_type, target_player_ids, status, description)
  VALUES
    (v_room_id, p_player_id, v_state.pending_roll_event_type, p_target_player_ids, 'pending', v_description)
  RETURNING id INTO v_event_id;

  UPDATE public.v3_game_state
  SET pending_roll_player_id = NULL,
      pending_roll_event_type = NULL,
      updated_at = now()
  WHERE room_id = v_room_id;

  RETURN jsonb_build_object('success', true, 'event_id', v_event_id, 'status', 'pending');
END;
$function$
;
COMMIT;
