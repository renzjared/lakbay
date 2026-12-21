-- Install the leave-trip RPC used by js/workspace.js.
-- Run this in the Supabase SQL Editor, then PostgREST will reload its schema cache.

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
  IF v_user IS NULL THEN
    RAISE EXCEPTION 'Sign in to leave this trip';
  END IF;

  SELECT * INTO v_trip
  FROM public.trips
  WHERE id = p_trip_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Trip not found';
  END IF;

  IF v_trip.owner_id <> v_user
     AND NOT EXISTS (
       SELECT 1 FROM public.trip_members
       WHERE trip_id = p_trip_id AND user_id = v_user
     ) THEN
    RAISE EXCEPTION 'You are not a member of this trip';
  END IF;

  -- A creator must transfer ownership before leaving.
  IF v_trip.owner_id = v_user THEN
    SELECT user_id INTO v_next_owner
    FROM public.trip_members
    WHERE trip_id = p_trip_id
      AND user_id IS NOT NULL
      AND user_id <> v_user
    ORDER BY user_id
    LIMIT 1;

    IF v_next_owner IS NULL THEN
      RAISE EXCEPTION 'Add another trip member before leaving as the creator';
    END IF;

    UPDATE public.trips SET owner_id = v_next_owner WHERE id = p_trip_id;
    UPDATE public.trip_members SET role = 'owner'
    WHERE trip_id = p_trip_id AND user_id = v_next_owner;
  END IF;

  SELECT
    COALESCE(
      (
        SELECT NULLIF(identity_data->>'username', '')
        FROM auth.identities
        WHERE user_id = u.id AND provider = 'discord'
        ORDER BY created_at DESC
        LIMIT 1
      ),
      NULLIF(u.raw_user_meta_data->>'username', ''),
      NULLIF(u.raw_user_meta_data->>'user_name', ''),
      NULLIF(p.username, '')
    ),
    COALESCE(
      NULLIF(u.raw_user_meta_data->>'display_name', ''),
      NULLIF(u.raw_user_meta_data->>'global_name', ''),
      NULLIF(p.username, ''),
      'Former member'
    )
  INTO v_username, v_name
  FROM auth.users u
  LEFT JOIN public.profiles p ON p.id = u.id
  WHERE u.id = v_user;

  -- Keep the former member for historical budget attribution while current
  -- expense shares are recalculated from the remaining members.
  UPDATE public.trips AS t
  SET workspace_data = jsonb_set(
    COALESCE(t.workspace_data, '{}'::jsonb),
    '{departed_members}',
    COALESCE((
      SELECT jsonb_agg(member.value ORDER BY member.ordinality)
      FROM jsonb_array_elements(
        CASE
          WHEN jsonb_typeof(t.workspace_data->'departed_members') = 'array'
            THEN t.workspace_data->'departed_members'
          ELSE '[]'::jsonb
        END
      ) WITH ORDINALITY AS member(value, ordinality)
      WHERE member.value->>'user_id' <> v_user::text
    ), '[]'::jsonb) || jsonb_build_array(jsonb_build_object(
      'user_id', v_user,
      'name', COALESCE(v_name, 'Former member'),
      'left_at', now()
    )),
    true
  )
  WHERE t.id = p_trip_id;

  DELETE FROM public.trip_members
  WHERE trip_id = p_trip_id AND user_id = v_user;

  -- A matching provisional row can otherwise keep this trip in the user's
  -- selector as a guest preview after the linked member row is removed.
  IF NULLIF(v_username, '') IS NOT NULL THEN
    DELETE FROM public.trip_members
    WHERE trip_id = p_trip_id
      AND user_id IS NULL
      AND lower(pending_username) = lower(v_username);
  END IF;

  RETURN true;
END;
$$;

REVOKE ALL ON FUNCTION public.leave_trip(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.leave_trip(uuid) TO authenticated;
NOTIFY pgrst, 'reload schema';

-- Clean up provisional rows for users who already left before this migration.
DELETE FROM public.trip_members AS tm
USING public.trips AS t
WHERE tm.trip_id = t.id
  AND tm.user_id IS NULL
  AND EXISTS (
    SELECT 1
    FROM jsonb_array_elements(
      CASE
        WHEN jsonb_typeof(t.workspace_data->'departed_members') = 'array'
          THEN t.workspace_data->'departed_members'
        ELSE '[]'::jsonb
      END
    ) AS departed(value)
    JOIN auth.users AS u ON departed.value->>'user_id' = u.id::text
    LEFT JOIN public.profiles AS p ON p.id = u.id
    WHERE lower(tm.pending_username) = lower(COALESCE(
      (
        SELECT NULLIF(identity_data->>'username', '')
        FROM auth.identities
        WHERE user_id = u.id AND provider = 'discord'
        ORDER BY created_at DESC
        LIMIT 1
      ),
      NULLIF(u.raw_user_meta_data->>'username', ''),
      NULLIF(u.raw_user_meta_data->>'user_name', ''),
      NULLIF(p.username, '')
    ))
  );
