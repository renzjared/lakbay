-- Expose the trip organizer's Discord avatar in invite previews.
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
NOTIFY pgrst, 'reload schema';
