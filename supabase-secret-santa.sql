-- Private, trip-scoped Secret Santa draws. Run after supabase-overhaul.sql.
CREATE TABLE IF NOT EXISTS public.trip_secret_santa_settings (
  trip_id uuid PRIMARY KEY REFERENCES public.trips(id) ON DELETE CASCADE,
  enabled boolean NOT NULL DEFAULT false,
  deadline timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.trip_secret_santa_assignments (
  trip_id uuid NOT NULL REFERENCES public.trips(id) ON DELETE CASCADE,
  giver_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  recipient_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  picked_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (trip_id, giver_id),
  UNIQUE (trip_id, recipient_id),
  CHECK (giver_id <> recipient_id)
);

ALTER TABLE public.trip_secret_santa_settings ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.trip_secret_santa_assignments ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.trip_secret_santa_settings FROM PUBLIC, anon, authenticated;
REVOKE ALL ON public.trip_secret_santa_assignments FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.set_trip_secret_santa_settings(
  p_trip_id uuid,
  p_enabled boolean,
  p_deadline timestamptz DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth
AS $$
DECLARE
  v_user uuid := auth.uid();
  v_role text;
  v_result public.trip_secret_santa_settings%ROWTYPE;
BEGIN
  IF v_user IS NULL THEN RAISE EXCEPTION 'Sign in is required'; END IF;
  SELECT CASE WHEN t.owner_id=v_user THEN 'owner' ELSE tm.role END
  INTO v_role
  FROM public.trips t
  LEFT JOIN public.trip_members tm ON tm.trip_id=t.id AND tm.user_id=v_user
  WHERE t.id=p_trip_id;
  IF v_role IS NULL OR v_role NOT IN ('owner','admin') THEN
    RAISE EXCEPTION 'Only trip owners and admins can configure Secret Santa';
  END IF;
  INSERT INTO public.trip_secret_santa_settings(trip_id,enabled,deadline,updated_at)
  VALUES(p_trip_id,COALESCE(p_enabled,false),p_deadline,now())
  ON CONFLICT(trip_id) DO UPDATE SET enabled=EXCLUDED.enabled,deadline=EXCLUDED.deadline,updated_at=now()
  RETURNING * INTO v_result;
  RETURN jsonb_build_object('enabled',v_result.enabled,'deadline',v_result.deadline);
END;
$$;

CREATE OR REPLACE FUNCTION public.get_trip_secret_santa_state(p_trip_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth
AS $$
DECLARE
  v_user uuid := auth.uid();
  v_owner uuid;
  v_enabled boolean := false;
  v_deadline timestamptz;
  v_count integer := 0;
  v_me public.trip_secret_santa_assignments%ROWTYPE;
  v_people jsonb := '[]'::jsonb;
BEGIN
  IF v_user IS NULL THEN RAISE EXCEPTION 'Sign in is required'; END IF;
  SELECT t.owner_id,COALESCE(s.enabled,false),s.deadline
  INTO v_owner,v_enabled,v_deadline
  FROM public.trips t
  LEFT JOIN public.trip_secret_santa_settings s ON s.trip_id=t.id
  WHERE t.id=p_trip_id AND (t.owner_id=v_user OR EXISTS(
    SELECT 1 FROM public.trip_members tm WHERE tm.trip_id=t.id AND tm.user_id=v_user AND tm.role<>'viewer'
  ));
  IF NOT FOUND THEN RAISE EXCEPTION 'Trip member access is required'; END IF;

  -- Serialize first draw/deadline access with settings updates and other draws.
  PERFORM 1 FROM public.trips WHERE id=p_trip_id FOR UPDATE;
  SELECT COALESCE(s.enabled,false),s.deadline INTO v_enabled,v_deadline
  FROM public.trips t LEFT JOIN public.trip_secret_santa_settings s ON s.trip_id=t.id WHERE t.id=p_trip_id;

  IF v_enabled AND v_deadline IS NOT NULL AND v_deadline<=now() THEN
    PERFORM public.ensure_trip_secret_santa_assignments(p_trip_id,v_owner);
    UPDATE public.trip_secret_santa_assignments SET picked_at=COALESCE(picked_at,now()) WHERE trip_id=p_trip_id;
  END IF;

  SELECT count(*) INTO v_count FROM public.trip_secret_santa_assignments WHERE trip_id=p_trip_id;
  IF v_count>0 THEN
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
      'id',a.giver_id,
      'name',public.trip_forum_display_name(a.giver_id),
      'avatar',COALESCE(p.avatar_url,u.raw_user_meta_data->>'avatar_url',u.raw_user_meta_data->>'picture',''),
      'picked',a.picked_at IS NOT NULL
    ) ORDER BY public.trip_forum_display_name(a.giver_id)), '[]'::jsonb)
    INTO v_people
    FROM public.trip_secret_santa_assignments a
    JOIN auth.users u ON u.id=a.giver_id
    LEFT JOIN public.profiles p ON p.id=a.giver_id
    WHERE a.trip_id=p_trip_id;
    SELECT * INTO v_me FROM public.trip_secret_santa_assignments WHERE trip_id=p_trip_id AND giver_id=v_user;
  ELSE
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
      'id',person.user_id,
      'name',public.trip_forum_display_name(person.user_id),
      'avatar',COALESCE(p.avatar_url,u.raw_user_meta_data->>'avatar_url',u.raw_user_meta_data->>'picture',''),
      'picked',false
    ) ORDER BY public.trip_forum_display_name(person.user_id)), '[]'::jsonb),count(*)
    INTO v_people,v_count
    FROM (
      SELECT v_owner AS user_id
      UNION
      SELECT tm.user_id FROM public.trip_members tm WHERE tm.trip_id=p_trip_id AND tm.user_id IS NOT NULL AND tm.role<>'viewer'
    ) person
    JOIN auth.users u ON u.id=person.user_id
    LEFT JOIN public.profiles p ON p.id=person.user_id;
  END IF;

  RETURN jsonb_build_object(
    'enabled',v_enabled,
    'deadline',v_deadline,
    'participants',v_people,
    'participant_count',v_count,
    'started',EXISTS(SELECT 1 FROM public.trip_secret_santa_assignments WHERE trip_id=p_trip_id),
    'picked_count',(SELECT count(*) FROM public.trip_secret_santa_assignments WHERE trip_id=p_trip_id AND picked_at IS NOT NULL),
    'my_picked',v_me.picked_at IS NOT NULL,
    'my_recipient',CASE WHEN v_me.picked_at IS NOT NULL THEN (
      SELECT jsonb_build_object(
        'id',u.id,'name',public.trip_forum_display_name(u.id),
        'avatar',COALESCE(p.avatar_url,u.raw_user_meta_data->>'avatar_url',u.raw_user_meta_data->>'picture','')
      ) FROM auth.users u LEFT JOIN public.profiles p ON p.id=u.id WHERE u.id=v_me.recipient_id
    ) ELSE NULL END
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.ensure_trip_secret_santa_assignments(p_trip_id uuid,p_owner uuid)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth
AS $$
DECLARE
  v_people uuid[];
  v_targets uuid[];
  v_n integer;
  v_attempt integer := 0;
  v_i integer;
BEGIN
  IF EXISTS(SELECT 1 FROM public.trip_secret_santa_assignments WHERE trip_id=p_trip_id) THEN
    RETURN (SELECT count(*) FROM public.trip_secret_santa_assignments WHERE trip_id=p_trip_id);
  END IF;
  SELECT array_agg(person.user_id ORDER BY person.user_id),count(*)
  INTO v_people,v_n
  FROM (
    SELECT p_owner AS user_id
    UNION
    SELECT tm.user_id FROM public.trip_members tm WHERE tm.trip_id=p_trip_id AND tm.user_id IS NOT NULL AND tm.role<>'viewer'
  ) person;
  IF v_n<2 THEN RETURN v_n; END IF;

  LOOP
    v_attempt:=v_attempt+1;
    SELECT array_agg(target.user_id ORDER BY random()) INTO v_targets FROM unnest(v_people) AS target(user_id);
    EXIT WHEN NOT EXISTS(
      SELECT 1 FROM generate_subscripts(v_people,1) i WHERE v_people[i]=v_targets[i]
    );
    IF v_attempt>1000 THEN RAISE EXCEPTION 'Could not create a valid Secret Santa draw'; END IF;
  END LOOP;

  FOR v_i IN 1..v_n LOOP
    INSERT INTO public.trip_secret_santa_assignments(trip_id,giver_id,recipient_id)
    VALUES(p_trip_id,v_people[v_i],v_targets[v_i]);
  END LOOP;
  RETURN v_n;
END;
$$;

CREATE OR REPLACE FUNCTION public.draw_trip_secret_santa(p_trip_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth
AS $$
DECLARE
  v_user uuid := auth.uid();
  v_owner uuid;
  v_enabled boolean;
  v_deadline timestamptz;
  v_count integer;
BEGIN
  IF v_user IS NULL THEN RAISE EXCEPTION 'Sign in is required'; END IF;
  SELECT t.owner_id,COALESCE(s.enabled,false),s.deadline INTO v_owner,v_enabled,v_deadline
  FROM public.trips t LEFT JOIN public.trip_secret_santa_settings s ON s.trip_id=t.id
  WHERE t.id=p_trip_id AND (t.owner_id=v_user OR EXISTS(
    SELECT 1 FROM public.trip_members tm WHERE tm.trip_id=t.id AND tm.user_id=v_user AND tm.role<>'viewer'
  ));
  IF NOT FOUND THEN RAISE EXCEPTION 'Trip member access is required'; END IF;
  IF NOT v_enabled THEN RAISE EXCEPTION 'Secret Santa is not enabled for this trip'; END IF;
  PERFORM 1 FROM public.trips WHERE id=p_trip_id FOR UPDATE;
  SELECT count(*) INTO v_count FROM public.trip_secret_santa_assignments WHERE trip_id=p_trip_id;
  IF v_count=0 THEN PERFORM public.ensure_trip_secret_santa_assignments(p_trip_id,v_owner); END IF;
  UPDATE public.trip_secret_santa_assignments SET picked_at=COALESCE(picked_at,now()) WHERE trip_id=p_trip_id AND giver_id=v_user;
  IF NOT FOUND THEN RAISE EXCEPTION 'The draw was already started with a fixed participant list'; END IF;
  RETURN public.get_trip_secret_santa_state(p_trip_id);
END;
$$;

REVOKE ALL ON FUNCTION public.ensure_trip_secret_santa_assignments(uuid,uuid) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.set_trip_secret_santa_settings(uuid,boolean,timestamptz) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.get_trip_secret_santa_state(uuid) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.draw_trip_secret_santa(uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.set_trip_secret_santa_settings(uuid,boolean,timestamptz) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_trip_secret_santa_state(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.draw_trip_secret_santa(uuid) TO authenticated;
NOTIFY pgrst,'reload schema';
