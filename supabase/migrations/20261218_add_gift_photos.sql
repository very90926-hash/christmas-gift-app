-- Add optional original-gift photo storage and expose the private object path in room snapshots.
ALTER TABLE public.v3_players ADD COLUMN IF NOT EXISTS gift_photo_path text;

INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
VALUES ('gift-photos', 'gift-photos', false, 1048576, ARRAY['image/jpeg','image/webp','image/png'])
ON CONFLICT (id) DO UPDATE SET public = false, file_size_limit = 1048576, allowed_mime_types = ARRAY['image/jpeg','image/webp','image/png'];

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
        'gift_photo_path',p.gift_photo_path,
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
            'display_id',target_p.display_id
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
            'display_id',target_p.display_id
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
          'stage',COALESCE(gs.pending_rps -> 'stage','"playing"'::jsonb),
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
$function$;
