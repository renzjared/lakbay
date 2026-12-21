-- Lakbay workspace expansion
-- Keep trip-scoped modules, including expenses and payments, in workspace_data.
-- This avoids requiring separate trips columns for app modules and uses the
-- existing trips table RLS rules.
ALTER TABLE public.trips
  ADD COLUMN IF NOT EXISTS workspace_data jsonb NOT NULL DEFAULT '{}'::jsonb;

COMMENT ON COLUMN public.trips.workspace_data IS
  'Lakbay workspace data: trip dates, food planning, forum, payments, groups, and trip preferences.';

-- Short invite codes let signed-in users join with either a code or a link.
ALTER TABLE public.trips ADD COLUMN IF NOT EXISTS invite_code text;
UPDATE public.trips
SET invite_code = upper(substr(md5(id::text || random()::text), 1, 8))
WHERE invite_code IS NULL;
ALTER TABLE public.trips ALTER COLUMN invite_code SET DEFAULT upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 8));
ALTER TABLE public.trips ALTER COLUMN invite_code SET NOT NULL;
CREATE UNIQUE INDEX IF NOT EXISTS trips_invite_code_unique ON public.trips (invite_code);

CREATE OR REPLACE FUNCTION public.join_trip_by_invite(p_code text)
RETURNS SETOF public.trips
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth
AS $$
DECLARE
  v_trip public.trips%ROWTYPE;
  v_user uuid := auth.uid();
  v_username text;
BEGIN
  IF v_user IS NULL THEN
    RAISE EXCEPTION 'Sign in is required to join a trip';
  END IF;

  SELECT * INTO v_trip
  FROM public.trips
  WHERE upper(invite_code) = upper(trim(p_code))
     OR id::text = trim(p_code)
  LIMIT 1;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Invite not found';
  END IF;

  IF v_trip.owner_id <> v_user THEN
    -- Use the provider's unique username only. Discord display names and
    -- global names are not unique and must never claim a provisional person.
    SELECT COALESCE(
      NULLIF(discord_identity.identity_data ->> 'username', ''),
      NULLIF(u.raw_user_meta_data ->> 'username', ''),
      NULLIF(u.raw_user_meta_data ->> 'user_name', '')
    ) INTO v_username
    FROM auth.users AS u
    LEFT JOIN LATERAL (
      SELECT identity_data
      FROM auth.identities
      WHERE user_id = u.id AND provider = 'discord'
      ORDER BY created_at DESC
      LIMIT 1
    ) AS discord_identity ON true
    WHERE u.id = v_user;

    -- Claim a pending member row created by Discord username before creating
    -- a second member row for the same person.
    IF NULLIF(trim(v_username), '') IS NOT NULL THEN
      UPDATE public.trip_members AS tm
      SET user_id = v_user, pending_username = NULL
      WHERE tm.ctid = (
        SELECT pending.ctid
        FROM public.trip_members AS pending
        WHERE pending.trip_id = v_trip.id
          AND pending.user_id IS NULL
          AND lower(pending.pending_username) = lower(v_username)
          AND NOT EXISTS (
            SELECT 1 FROM public.trip_members AS existing
            WHERE existing.trip_id = v_trip.id AND existing.user_id = v_user
          )
        LIMIT 1
      );
    END IF;

    IF NOT EXISTS (
      SELECT 1 FROM public.trip_members
      WHERE trip_id = v_trip.id AND user_id = v_user
    ) THEN
      BEGIN
        INSERT INTO public.trip_members (trip_id, user_id, role)
        VALUES (
          v_trip.id,
          v_user,
          CASE WHEN v_trip.visibility = 'public_edit' THEN 'editor' ELSE 'viewer' END
        );
      EXCEPTION WHEN unique_violation THEN
        NULL;
      END;
    END IF;

    -- Remove the rejoining member from the former-member list without
    -- rewriting any of their existing budget records.
    UPDATE public.trips AS t
    SET workspace_data = jsonb_set(
      COALESCE(t.workspace_data, '{}'::jsonb), '{departed_members}',
      COALESCE((
        SELECT jsonb_agg(member.value ORDER BY member.ordinality)
        FROM jsonb_array_elements(
          CASE WHEN jsonb_typeof(t.workspace_data->'departed_members')='array' THEN t.workspace_data->'departed_members' ELSE '[]'::jsonb END
        ) WITH ORDINALITY AS member(value, ordinality)
        WHERE member.value->>'user_id' <> v_user::text
      ), '[]'::jsonb), true
    )
    WHERE t.id = v_trip.id;
  END IF;

  RETURN NEXT v_trip;
END;
$$;

REVOKE ALL ON FUNCTION public.join_trip_by_invite(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.join_trip_by_invite(text) TO authenticated;

-- Return only the information needed to confirm a link invitation. This can
-- be called before sign-in because possession of the invite link is required.
CREATE OR REPLACE FUNCTION public.get_trip_link_preview(p_code text)
RETURNS jsonb
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT jsonb_build_object(
    'id', t.id,
    'invite_code', t.invite_code,
    'destination', t.destination,
    'emoji', t.emoji,
    'owner_id', t.owner_id,
    'owner_avatar', COALESCE(p.avatar_url, u.raw_user_meta_data ->> 'avatar_url', u.raw_user_meta_data ->> 'picture'),
    'visibility', t.visibility,
    'owner_name', COALESCE(
      NULLIF(p.username, ''),
      NULLIF(u.raw_user_meta_data ->> 'display_name', ''),
      NULLIF(u.raw_user_meta_data #>> '{custom_claims,global_name}', ''),
      NULLIF(u.raw_user_meta_data ->> 'global_name', ''),
      NULLIF(u.raw_user_meta_data ->> 'username', ''),
      NULLIF(u.raw_user_meta_data ->> 'user_name', ''),
      NULLIF(u.raw_user_meta_data ->> 'preferred_username', ''),
      NULLIF(u.raw_user_meta_data ->> 'full_name', ''),
      NULLIF(u.raw_user_meta_data ->> 'name', ''),
      NULLIF(u.raw_user_meta_data ->> 'nickname', ''),
      'Trip organizer'
    ),
    'start_date', t.workspace_data ->> 'start_date',
    'end_date', t.workspace_data ->> 'end_date',
    'day_count', jsonb_array_length(COALESCE(t.days, '[]'::jsonb)),
    'pending_people', CASE WHEN auth.uid() IS NULL THEN '[]'::jsonb ELSE COALESCE((
      SELECT jsonb_agg(jsonb_build_object('id', person.value->>'id', 'name', person.value->>'name'))
      FROM jsonb_array_elements(
        CASE WHEN jsonb_typeof(t.workspace_data->'people') = 'array' THEN t.workspace_data->'people' ELSE '[]'::jsonb END
      ) AS person(value)
      WHERE person.value->>'guest' IS DISTINCT FROM 'false'
        AND COALESCE(person.value->>'linked_user_id', '') = ''
    ), '[]'::jsonb) END
  )
  FROM public.trips AS t
  LEFT JOIN public.profiles AS p ON p.id = t.owner_id
  LEFT JOIN auth.users AS u ON u.id = t.owner_id
  WHERE t.id::text = trim(p_code)
     OR upper(t.invite_code) = upper(trim(p_code))
  LIMIT 1;
$$;

REVOKE ALL ON FUNCTION public.get_trip_link_preview(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_trip_link_preview(text) TO anon, authenticated;

-- Public trip previews expose the selected read-only workspace fields below.
CREATE OR REPLACE FUNCTION public.get_public_trip_view(p_code text)
RETURNS jsonb
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT jsonb_build_object(
    'id', t.id,
    'destination', t.destination,
    'emoji', t.emoji,
    'owner_id', t.owner_id,
    'visibility', t.visibility,
    'owner_name', COALESCE(
      NULLIF(p.username, ''),
      NULLIF(u.raw_user_meta_data ->> 'display_name', ''),
      NULLIF(u.raw_user_meta_data #>> '{custom_claims,global_name}', ''),
      NULLIF(u.raw_user_meta_data ->> 'global_name', ''),
      NULLIF(u.raw_user_meta_data ->> 'username', ''),
      NULLIF(u.raw_user_meta_data ->> 'user_name', ''),
      NULLIF(u.raw_user_meta_data ->> 'preferred_username', ''),
      NULLIF(u.raw_user_meta_data ->> 'full_name', ''),
      NULLIF(u.raw_user_meta_data ->> 'name', ''),
      NULLIF(u.raw_user_meta_data ->> 'nickname', ''),
      'Trip organizer'
    ),
    'owner_avatar', COALESCE(p.avatar_url, u.raw_user_meta_data ->> 'avatar_url', u.raw_user_meta_data ->> 'picture'),
    'public_view_version', 2,
    'members', COALESCE((
      SELECT jsonb_agg(jsonb_build_object('id', member.user_id, 'name', member.display_name, 'avatar', member.avatar_url))
      FROM (
        SELECT t.owner_id AS user_id,
          COALESCE((SELECT NULLIF(identity_data->>'username','') FROM auth.identities WHERE user_id=owner_user.id AND provider='discord' ORDER BY created_at DESC LIMIT 1), NULLIF(owner_user.raw_user_meta_data ->> 'username',''), NULLIF(owner_user.raw_user_meta_data ->> 'user_name',''), NULLIF(owner_profile.username, ''), NULLIF(owner_user.raw_user_meta_data ->> 'display_name', ''), NULLIF(owner_user.raw_user_meta_data ->> 'global_name', ''), NULLIF(owner_user.raw_user_meta_data ->> 'full_name', ''), NULLIF(owner_user.raw_user_meta_data ->> 'name', ''), 'Trip organizer') AS display_name,
          COALESCE(owner_profile.avatar_url, owner_user.raw_user_meta_data ->> 'avatar_url', owner_user.raw_user_meta_data ->> 'picture') AS avatar_url
        FROM public.profiles AS owner_profile
        FULL JOIN auth.users AS owner_user ON owner_user.id = owner_profile.id
        WHERE COALESCE(owner_profile.id, owner_user.id) = t.owner_id
        UNION
        SELECT tm.user_id,
          COALESCE((SELECT NULLIF(identity_data->>'username','') FROM auth.identities WHERE user_id=member_user.id AND provider='discord' ORDER BY created_at DESC LIMIT 1), NULLIF(member_user.raw_user_meta_data ->> 'username',''), NULLIF(member_user.raw_user_meta_data ->> 'user_name',''), NULLIF(member_profile.username, ''), NULLIF(member_user.raw_user_meta_data ->> 'display_name', ''), NULLIF(member_user.raw_user_meta_data ->> 'global_name', ''), NULLIF(member_user.raw_user_meta_data ->> 'full_name', ''), NULLIF(member_user.raw_user_meta_data ->> 'name', ''), 'Trip member'),
          COALESCE(member_profile.avatar_url, member_user.raw_user_meta_data ->> 'avatar_url', member_user.raw_user_meta_data ->> 'picture')
        FROM public.trip_members AS tm
        LEFT JOIN public.profiles AS member_profile ON member_profile.id = tm.user_id
        LEFT JOIN auth.users AS member_user ON member_user.id = tm.user_id
        WHERE tm.trip_id = t.id AND tm.user_id IS NOT NULL AND tm.user_id <> t.owner_id
      ) AS member
    ), '[]'::jsonb),
    'visibility', t.visibility,
    'days', COALESCE(t.days, '[]'::jsonb),
    'expenses', COALESCE(t.workspace_data -> 'expenses', '[]'::jsonb),
    'workspace_data', jsonb_build_object(
      'start_date', t.workspace_data -> 'start_date',
      'end_date', t.workspace_data -> 'end_date',
      'icon_url', t.workspace_data -> 'icon_url',
      'people', COALESCE(t.workspace_data -> 'people', '[]'::jsonb),
      'groups', COALESCE(t.workspace_data -> 'groups', '[]'::jsonb),
      'food', COALESCE(t.workspace_data -> 'food', '{"ingredients":[],"recipes":[]}'::jsonb),
      'expenses', COALESCE(t.workspace_data -> 'expenses', '[]'::jsonb),
      'payments', COALESCE(t.workspace_data -> 'payments', '[]'::jsonb),
      'forum', COALESCE(t.workspace_data -> 'forum', '[]'::jsonb),
      'admin_permissions', jsonb_build_object(
        'showcase_forum', COALESCE((t.workspace_data -> 'admin_permissions' ->> 'showcase_forum')::boolean, true)
      )
    )
  )
  FROM public.trips AS t
  LEFT JOIN public.profiles AS p ON p.id = t.owner_id
  LEFT JOIN auth.users AS u ON u.id = t.owner_id
  WHERE (t.id::text = trim(p_code) OR upper(t.invite_code) = upper(trim(p_code)))
    AND t.visibility IN ('public_view', 'public_edit')
  LIMIT 1;
$$;

REVOKE ALL ON FUNCTION public.get_public_trip_view(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_public_trip_view(text) TO anon, authenticated;

-- All signed-in trip members may post, reply, and react in the forum, even if
-- their trip role is read-only for itinerary and budget edits.
CREATE OR REPLACE FUNCTION public.save_trip_forum(p_trip_id uuid, p_forum jsonb)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth
AS $$
DECLARE
  v_user uuid := auth.uid();
  v_current_forum jsonb := '[]'::jsonb;
  v_saved_forum jsonb := COALESCE(p_forum, '[]'::jsonb);
  v_can_showcase boolean := false;
BEGIN
  IF v_user IS NULL THEN
    RAISE EXCEPTION 'Sign in to participate in the trip forum';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.trips AS t
    WHERE t.id = p_trip_id AND t.owner_id = v_user
    UNION ALL
    SELECT 1 FROM public.trip_members AS tm
    WHERE tm.trip_id = p_trip_id AND tm.user_id = v_user
  ) THEN
    RAISE EXCEPTION 'Trip membership is required to participate in the forum';
  END IF;

  SELECT COALESCE(t.workspace_data->'forum', '[]'::jsonb)
  INTO v_current_forum
  FROM public.trips AS t
  WHERE t.id = p_trip_id
  FOR UPDATE;

  SELECT t.owner_id = v_user OR (
    COALESCE(t.workspace_data #>> '{admin_permissions,showcase_forum}', 'true') <> 'false'
    AND EXISTS (
      SELECT 1 FROM public.trip_members AS tm
      WHERE tm.trip_id = p_trip_id AND tm.user_id = v_user AND tm.role = 'admin'
    )
  )
  INTO v_can_showcase
  FROM public.trips AS t
  WHERE t.id = p_trip_id;

  -- Forum members can post and reply, but only the trip owner or permitted
  -- admins may change the showcased flag.
  IF NOT v_can_showcase AND jsonb_typeof(v_saved_forum) = 'array' THEN
    SELECT COALESCE(jsonb_agg(
      CASE WHEN EXISTS (
        SELECT 1 FROM jsonb_array_elements(v_current_forum) AS old_item(item)
        WHERE item->>'id' = new_item->>'id'
          AND item->'showcased' = 'true'::jsonb
      ) THEN jsonb_set(new_item - 'showcased', '{showcased}', 'true'::jsonb, true)
      ELSE new_item - 'showcased' END
      ORDER BY item_order
    ), '[]'::jsonb)
    INTO v_saved_forum
    FROM jsonb_array_elements(v_saved_forum) WITH ORDINALITY AS incoming(new_item, item_order);
  END IF;

  UPDATE public.trips
  SET workspace_data = jsonb_set(
    COALESCE(workspace_data, '{}'::jsonb),
    '{forum}',
    v_saved_forum,
    true
  )
  WHERE id = p_trip_id;

  RETURN FOUND;
END;
$$;

REVOKE ALL ON FUNCTION public.save_trip_forum(uuid, jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.save_trip_forum(uuid, jsonb) TO authenticated;

-- Use a versioned RPC name so PostgREST can resolve it without conflicting with
-- stale save_trip_forum overloads already present in a project's schema cache.
CREATE OR REPLACE FUNCTION public.save_trip_forum_member(p_trip_id uuid, p_forum jsonb)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth
AS $$
DECLARE
  v_user uuid := auth.uid();
BEGIN
  IF v_user IS NULL THEN
    RAISE EXCEPTION 'Sign in to participate in the trip forum';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.trips AS t
    WHERE t.id = p_trip_id AND t.owner_id = v_user
    UNION ALL
    SELECT 1 FROM public.trip_members AS tm
    WHERE tm.trip_id = p_trip_id AND tm.user_id = v_user
  ) THEN
    RAISE EXCEPTION 'Trip membership is required to participate in the forum';
  END IF;

  UPDATE public.trips
  SET workspace_data = jsonb_set(
    COALESCE(workspace_data, '{}'::jsonb),
    '{forum}',
    COALESCE(p_forum, '[]'::jsonb),
    true
  )
  WHERE id = p_trip_id;

  RETURN FOUND;
END;
$$;

REVOKE ALL ON FUNCTION public.save_trip_forum_member(uuid, jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.save_trip_forum_member(uuid, jsonb) TO authenticated;

-- Refresh the API schema cache after the RPC is installed.
NOTIFY pgrst, 'reload schema';


-- Forum replies and reactions are normalized so each reply can have a parent
-- and each member can hold at most one reaction on a thread.
CREATE TABLE IF NOT EXISTS public.trip_forum_replies (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  trip_id uuid NOT NULL REFERENCES public.trips(id) ON DELETE CASCADE,
  thread_id uuid NOT NULL,
  parent_reply_id uuid REFERENCES public.trip_forum_replies(id) ON DELETE CASCADE,
  author_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  body text NOT NULL CHECK (char_length(trim(body)) BETWEEN 1 AND 8000),
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS trip_forum_replies_thread_idx
  ON public.trip_forum_replies (trip_id, thread_id, created_at);
ALTER TABLE public.trip_forum_replies ENABLE ROW LEVEL SECURITY;

CREATE TABLE IF NOT EXISTS public.trip_forum_reactions (
  trip_id uuid NOT NULL REFERENCES public.trips(id) ON DELETE CASCADE,
  thread_id uuid NOT NULL,
  user_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  reaction text NOT NULL CHECK (reaction IN ('👍', '❤️', '😂', '🎉', '👏')),
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (trip_id, thread_id, user_id)
);
CREATE INDEX IF NOT EXISTS trip_forum_reactions_thread_idx
  ON public.trip_forum_reactions (trip_id, thread_id, reaction);
ALTER TABLE public.trip_forum_reactions ENABLE ROW LEVEL SECURITY;

-- Resolve the same public display name the app uses for the author. Some
-- Discord users have auth metadata before their profiles row is populated.
CREATE OR REPLACE FUNCTION public.trip_forum_display_name(p_user_id uuid)
RETURNS text
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, auth
AS $$
  SELECT COALESCE(
    NULLIF(trim(u.raw_user_meta_data->>'display_name'), ''),
    NULLIF(trim(u.raw_user_meta_data->'custom_claims'->>'global_name'), ''),
    NULLIF(trim(u.raw_user_meta_data->>'global_name'), ''),
    NULLIF(trim(u.raw_user_meta_data->>'full_name'), ''),
    NULLIF(trim(u.raw_user_meta_data->>'name'), ''),
    NULLIF(trim(u.raw_user_meta_data->>'preferred_username'), ''),
    NULLIF(trim(u.raw_user_meta_data->>'username'), ''),
    NULLIF(trim(u.raw_user_meta_data->>'user_name'), ''),
    NULLIF(trim(u.raw_user_meta_data->>'nickname'), ''),
    NULLIF(p.username, ''),
    'Trip member'
  )
  FROM auth.users u
  LEFT JOIN public.profiles p ON p.id=u.id
  WHERE u.id=p_user_id
$$;
REVOKE ALL ON FUNCTION public.trip_forum_display_name(uuid) FROM PUBLIC;


CREATE OR REPLACE FUNCTION public.get_trip_forum_replies(p_trip_id uuid, p_thread_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, auth
AS $$
DECLARE
  v_result jsonb;
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM public.trips t
    WHERE t.id = p_trip_id
      AND (t.visibility IN ('public_view', 'public_edit')
        OR t.owner_id = auth.uid()
        OR EXISTS (SELECT 1 FROM public.trip_members tm WHERE tm.trip_id=t.id AND tm.user_id=auth.uid()))
  ) THEN
    RAISE EXCEPTION 'Trip access is required to read forum messages';
  END IF;

  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'id', r.id, 'parent_reply_id', r.parent_reply_id, 'author_id', r.author_id,
    'author', public.trip_forum_display_name(r.author_id), 'body', r.body,
    'created_at', r.created_at
  ) ORDER BY r.created_at, r.id), '[]'::jsonb)
  INTO v_result
  FROM public.trip_forum_replies r
  LEFT JOIN public.profiles p ON p.id = r.author_id
  WHERE r.trip_id = p_trip_id AND r.thread_id = p_thread_id;

  RETURN v_result;
END;
$$;

CREATE OR REPLACE FUNCTION public.post_trip_forum_reply(
  p_trip_id uuid, p_thread_id uuid, p_parent_reply_id uuid, p_body text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth
AS $$
DECLARE
  v_user uuid := auth.uid();
  v_reply_id uuid;
  v_result jsonb;
BEGIN
  IF v_user IS NULL THEN RAISE EXCEPTION 'Sign in to reply'; END IF;
  IF char_length(trim(COALESCE(p_body, ''))) NOT BETWEEN 1 AND 8000 THEN
    RAISE EXCEPTION 'Reply must contain between 1 and 8000 characters';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.trips t
    WHERE t.id = p_trip_id AND (t.owner_id = v_user OR EXISTS (
      SELECT 1 FROM public.trip_members tm WHERE tm.trip_id=t.id AND tm.user_id=v_user
    ))
  ) THEN RAISE EXCEPTION 'Trip membership is required to reply'; END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.trips t
    CROSS JOIN LATERAL jsonb_array_elements(
      CASE WHEN jsonb_typeof(t.workspace_data->'forum')='array' THEN t.workspace_data->'forum' ELSE '[]'::jsonb END
    ) AS forum_item(thread)
    WHERE t.id=p_trip_id AND forum_item.thread->>'id'=p_thread_id::text
  ) THEN RAISE EXCEPTION 'Forum thread not found'; END IF;
  IF p_parent_reply_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.trip_forum_replies r
    WHERE r.id=p_parent_reply_id AND r.trip_id=p_trip_id AND r.thread_id=p_thread_id
  ) THEN RAISE EXCEPTION 'Reply target not found in this thread'; END IF;

  INSERT INTO public.trip_forum_replies (trip_id, thread_id, parent_reply_id, author_id, body)
  VALUES (p_trip_id, p_thread_id, p_parent_reply_id, v_user, trim(p_body))
  RETURNING id INTO v_reply_id;

  SELECT jsonb_build_object(
    'id', r.id, 'parent_reply_id', r.parent_reply_id, 'author_id', r.author_id,
    'author', public.trip_forum_display_name(r.author_id), 'body', r.body,
    'created_at', r.created_at
  ) INTO v_result
  FROM public.trip_forum_replies r
  LEFT JOIN public.profiles p ON p.id=r.author_id
  WHERE r.id=v_reply_id;
  RETURN v_result;
END;
$$;

CREATE OR REPLACE FUNCTION public.get_trip_forum_reactions(p_trip_id uuid, p_thread_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, auth
AS $$
DECLARE
  v_result jsonb;
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM public.trips t
    WHERE t.id = p_trip_id
      AND (t.visibility IN ('public_view', 'public_edit')
        OR t.owner_id = auth.uid()
        OR EXISTS (SELECT 1 FROM public.trip_members tm WHERE tm.trip_id=t.id AND tm.user_id=auth.uid()))
  ) THEN RAISE EXCEPTION 'Trip access is required to read reactions'; END IF;

  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'reaction', grouped.reaction, 'count', grouped.reaction_count, 'reactors', grouped.reactors
  ) ORDER BY grouped.reaction), '[]'::jsonb)
  INTO v_result
  FROM (
    SELECT r.reaction, count(*)::integer AS reaction_count,
      jsonb_agg(jsonb_build_object(
        'user_id', r.user_id, 'name', public.trip_forum_display_name(r.user_id)
      ) ORDER BY p.username NULLS LAST, r.user_id) AS reactors
    FROM public.trip_forum_reactions r
    LEFT JOIN public.profiles p ON p.id=r.user_id
    WHERE r.trip_id=p_trip_id AND r.thread_id=p_thread_id
    GROUP BY r.reaction
  ) grouped;
  RETURN v_result;
END;
$$;

CREATE OR REPLACE FUNCTION public.toggle_trip_forum_reaction(
  p_trip_id uuid, p_thread_id uuid, p_reaction text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth
AS $$
DECLARE
  v_user uuid := auth.uid();
  v_existing text;
BEGIN
  IF v_user IS NULL THEN RAISE EXCEPTION 'Sign in to react'; END IF;
  IF p_reaction NOT IN ('👍', '❤️', '😂', '🎉', '👏') THEN RAISE EXCEPTION 'Unsupported reaction'; END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.trips t
    WHERE t.id=p_trip_id AND (t.owner_id=v_user OR EXISTS (
      SELECT 1 FROM public.trip_members tm WHERE tm.trip_id=t.id AND tm.user_id=v_user
    ))
  ) THEN RAISE EXCEPTION 'Trip membership is required to react'; END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.trips t
    CROSS JOIN LATERAL jsonb_array_elements(
      CASE WHEN jsonb_typeof(t.workspace_data->'forum')='array' THEN t.workspace_data->'forum' ELSE '[]'::jsonb END
    ) AS forum_item(thread)
    WHERE t.id=p_trip_id AND forum_item.thread->>'id'=p_thread_id::text
  ) THEN RAISE EXCEPTION 'Forum thread not found'; END IF;

  SELECT reaction INTO v_existing FROM public.trip_forum_reactions
  WHERE trip_id=p_trip_id AND thread_id=p_thread_id AND user_id=v_user;
  IF v_existing=p_reaction THEN
    DELETE FROM public.trip_forum_reactions
    WHERE trip_id=p_trip_id AND thread_id=p_thread_id AND user_id=v_user;
  ELSE
    INSERT INTO public.trip_forum_reactions (trip_id, thread_id, user_id, reaction)
    VALUES (p_trip_id, p_thread_id, v_user, p_reaction)
    ON CONFLICT (trip_id, thread_id, user_id)
    DO UPDATE SET reaction=EXCLUDED.reaction, created_at=now();
  END IF;
  RETURN public.get_trip_forum_reactions(p_trip_id, p_thread_id);
END;
$$;

REVOKE ALL ON FUNCTION public.get_trip_forum_replies(uuid, uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.post_trip_forum_reply(uuid, uuid, uuid, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.get_trip_forum_reactions(uuid, uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.toggle_trip_forum_reaction(uuid, uuid, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_trip_forum_replies(uuid, uuid) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.post_trip_forum_reply(uuid, uuid, uuid, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_trip_forum_reactions(uuid, uuid) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.toggle_trip_forum_reaction(uuid, uuid, text) TO authenticated;
NOTIFY pgrst, 'reload schema';


-- Parameter names are part of PostgREST's RPC lookup. Drop older versions first
-- so projects with reversed input names update cleanly.
DROP FUNCTION IF EXISTS public.delete_trip_forum_thread(uuid, uuid);
CREATE FUNCTION public.delete_trip_forum_thread(p_trip_id uuid, p_thread_id uuid)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth
AS $$
DECLARE
  v_user uuid := auth.uid();
BEGIN
  IF v_user IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.trips t WHERE t.id=p_trip_id AND t.owner_id=v_user
  ) THEN RAISE EXCEPTION 'Only the trip creator can delete forum threads'; END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.trips t
    CROSS JOIN LATERAL jsonb_array_elements(
      CASE WHEN jsonb_typeof(t.workspace_data->'forum')='array' THEN t.workspace_data->'forum' ELSE '[]'::jsonb END
    ) AS forum_item(thread)
    WHERE t.id=p_trip_id AND forum_item.thread->>'id'=p_thread_id::text
  ) THEN RAISE EXCEPTION 'Forum thread not found'; END IF;

  UPDATE public.trips t
  SET workspace_data=jsonb_set(
    COALESCE(t.workspace_data,'{}'::jsonb), '{forum}',
    COALESCE((
      SELECT jsonb_agg(forum_item.thread ORDER BY forum_item.ordinality)
      FROM jsonb_array_elements(
        CASE WHEN jsonb_typeof(t.workspace_data->'forum')='array' THEN t.workspace_data->'forum' ELSE '[]'::jsonb END
      ) WITH ORDINALITY AS forum_item(thread,ordinality)
      WHERE forum_item.thread->>'id'<>p_thread_id::text
    ),'[]'::jsonb), true
  )
  WHERE t.id=p_trip_id AND t.owner_id=v_user;

  DELETE FROM public.trip_forum_replies WHERE trip_id=p_trip_id AND thread_id=p_thread_id;
  DELETE FROM public.trip_forum_reactions WHERE trip_id=p_trip_id AND thread_id=p_thread_id;
  RETURN true;
END;
$$;

-- Parameter names are part of PostgREST's RPC lookup. Drop an older function
-- with the same UUID signature first so projects with reversed names update cleanly.
DROP FUNCTION IF EXISTS public.delete_trip_forum_reply(uuid, uuid);
CREATE FUNCTION public.delete_trip_forum_reply(p_reply_id uuid, p_trip_id uuid)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth
AS $$
DECLARE
  v_user uuid := auth.uid();
BEGIN
  IF v_user IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.trips t WHERE t.id=p_trip_id AND t.owner_id=v_user
  ) THEN RAISE EXCEPTION 'Only the trip creator can delete forum messages'; END IF;
  DELETE FROM public.trip_forum_replies WHERE trip_id=p_trip_id AND id=p_reply_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Forum message not found'; END IF;
  RETURN true;
END;
$$;

REVOKE ALL ON FUNCTION public.delete_trip_forum_thread(uuid, uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.delete_trip_forum_reply(uuid, uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.delete_trip_forum_thread(uuid, uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.delete_trip_forum_reply(uuid, uuid) TO authenticated;
NOTIFY pgrst, 'reload schema';

-- Keep former members in trip expenses and payments for auditability while
-- recalculating their split shares across current members only.
CREATE OR REPLACE FUNCTION public.leave_trip(p_trip_id uuid)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth
AS $$
DECLARE
  v_user uuid := auth.uid();
  v_trip public.trips%ROWTYPE;
  v_name text;
  v_username text;
  v_next_owner uuid;
BEGIN
  IF v_user IS NULL THEN RAISE EXCEPTION 'Sign in to leave this trip'; END IF;
  SELECT * INTO v_trip FROM public.trips WHERE id=p_trip_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Trip not found'; END IF;
  IF v_trip.owner_id<>v_user AND NOT EXISTS (SELECT 1 FROM public.trip_members WHERE trip_id=p_trip_id AND user_id=v_user) THEN
    RAISE EXCEPTION 'You are not a member of this trip';
  END IF;

  IF v_trip.owner_id=v_user THEN
    SELECT user_id INTO v_next_owner
    FROM public.trip_members
    WHERE trip_id=p_trip_id AND user_id IS NOT NULL AND user_id<>v_user
    ORDER BY user_id
    LIMIT 1;
    IF v_next_owner IS NULL THEN RAISE EXCEPTION 'Add another trip member before leaving as the creator'; END IF;
    UPDATE public.trips SET owner_id=v_next_owner WHERE id=p_trip_id;
    UPDATE public.trip_members SET role='owner' WHERE trip_id=p_trip_id AND user_id=v_next_owner;
  END IF;

  SELECT
    COALESCE(
      (SELECT NULLIF(identity_data->>'username','') FROM auth.identities WHERE user_id=u.id AND provider='discord' ORDER BY created_at DESC LIMIT 1),
      NULLIF(u.raw_user_meta_data->>'username',''),
      NULLIF(u.raw_user_meta_data->>'user_name',''),
      NULLIF(p.username,'')
    ),
    COALESCE(
      NULLIF(u.raw_user_meta_data->>'display_name',''),
      NULLIF(u.raw_user_meta_data->>'global_name',''),
      NULLIF(p.username,''),
      'Former member'
    )
  INTO v_username,v_name
  FROM auth.users u LEFT JOIN public.profiles p ON p.id=u.id WHERE u.id=v_user;

  UPDATE public.trips AS t
  SET workspace_data=jsonb_set(
    COALESCE(t.workspace_data,'{}'::jsonb), '{departed_members}',
    COALESCE((
      SELECT jsonb_agg(member.value ORDER BY member.ordinality)
      FROM jsonb_array_elements(
        CASE WHEN jsonb_typeof(t.workspace_data->'departed_members')='array' THEN t.workspace_data->'departed_members' ELSE '[]'::jsonb END
      ) WITH ORDINALITY AS member(value,ordinality)
      WHERE member.value->>'user_id'<>v_user::text
    ),'[]'::jsonb) || jsonb_build_array(jsonb_build_object(
      'user_id',v_user,'name',COALESCE(v_name,'Former member'),'left_at',now()
    )),true
  )
  WHERE t.id=p_trip_id;

  DELETE FROM public.trip_members WHERE trip_id=p_trip_id AND user_id=v_user;
  IF NULLIF(v_username,'') IS NOT NULL THEN
    DELETE FROM public.trip_members
    WHERE trip_id=p_trip_id AND user_id IS NULL AND lower(pending_username)=lower(v_username);
  END IF;
  RETURN true;
END;
$$;
REVOKE ALL ON FUNCTION public.leave_trip(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.leave_trip(uuid) TO authenticated;
NOTIFY pgrst, 'reload schema';
