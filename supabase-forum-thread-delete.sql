-- Run this migration in the Supabase SQL editor to restore the forum thread
-- delete RPC and refresh PostgREST's schema cache.
BEGIN;

-- Input argument names are part of PostgREST's RPC lookup. Recreate the function
-- so databases with an older or reversed signature expose the expected names.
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
    SELECT 1
    FROM public.trips t
    WHERE t.id = p_trip_id AND t.owner_id = v_user
  ) THEN
    RAISE EXCEPTION 'Only the trip creator can delete forum threads';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM public.trips t
    CROSS JOIN LATERAL jsonb_array_elements(
      CASE
        WHEN jsonb_typeof(t.workspace_data->'forum') = 'array'
          THEN t.workspace_data->'forum'
        ELSE '[]'::jsonb
      END
    ) AS forum_item(thread)
    WHERE t.id = p_trip_id
      AND forum_item.thread->>'id' = p_thread_id::text
  ) THEN
    RAISE EXCEPTION 'Forum thread not found';
  END IF;

  UPDATE public.trips t
  SET workspace_data = jsonb_set(
    COALESCE(t.workspace_data, '{}'::jsonb),
    '{forum}',
    COALESCE((
      SELECT jsonb_agg(forum_item.thread ORDER BY forum_item.ordinality)
      FROM jsonb_array_elements(
        CASE
          WHEN jsonb_typeof(t.workspace_data->'forum') = 'array'
            THEN t.workspace_data->'forum'
          ELSE '[]'::jsonb
        END
      ) WITH ORDINALITY AS forum_item(thread, ordinality)
      WHERE forum_item.thread->>'id' <> p_thread_id::text
    ), '[]'::jsonb),
    true
  )
  WHERE t.id = p_trip_id AND t.owner_id = v_user;

  DELETE FROM public.trip_forum_replies
  WHERE trip_id = p_trip_id AND thread_id = p_thread_id;

  DELETE FROM public.trip_forum_reactions
  WHERE trip_id = p_trip_id AND thread_id = p_thread_id;

  RETURN true;
END;
$$;

REVOKE ALL ON FUNCTION public.delete_trip_forum_thread(uuid, uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.delete_trip_forum_thread(uuid, uuid) TO authenticated;

NOTIFY pgrst, 'reload schema';
COMMIT;
