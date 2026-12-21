-- Apply once in the Supabase SQL editor. Trip writes use these functions to
-- merge independent records and reject edits to the same concurrently changed record.

CREATE OR REPLACE FUNCTION public.lakbay_json_item_key(p_item jsonb)
RETURNS text
LANGUAGE sql
IMMUTABLE
AS $$
  SELECT CASE WHEN jsonb_typeof(p_item)='object' THEN COALESCE(
    NULLIF(p_item->>'id',''),
    'legacy-' || trim(both '-' from regexp_replace(lower(COALESCE(p_item->>'name','item')), '[^a-z0-9]+', '-', 'g'))
  ) ELSE 'scalar-' || md5(p_item::text) END;
$$;

CREATE OR REPLACE FUNCTION public.lakbay_merge_json_array(
  p_base jsonb, p_current jsonb, p_next jsonb, p_label text
)
RETURNS jsonb
LANGUAGE plpgsql
IMMUTABLE
AS $$
DECLARE
  v_base jsonb := CASE WHEN jsonb_typeof(p_base)='array' THEN p_base ELSE '[]'::jsonb END;
  v_current jsonb := CASE WHEN jsonb_typeof(p_current)='array' THEN p_current ELSE '[]'::jsonb END;
  v_next jsonb := CASE WHEN jsonb_typeof(p_next)='array' THEN p_next ELSE '[]'::jsonb END;
  v_result jsonb := '[]'::jsonb;
  v_item jsonb;
  v_base_item jsonb;
  v_next_item jsonb;
  v_current_item jsonb;
  v_key text;
BEGIN
  -- Preserve server order and server additions. Apply only local changes whose
  -- corresponding record has not also changed remotely.
  FOR v_item IN SELECT value FROM jsonb_array_elements(v_current) LOOP
    v_key := public.lakbay_json_item_key(v_item);
    SELECT value INTO v_base_item FROM jsonb_array_elements(v_base) WHERE public.lakbay_json_item_key(value)=v_key LIMIT 1;
    SELECT value INTO v_next_item FROM jsonb_array_elements(v_next) WHERE public.lakbay_json_item_key(value)=v_key LIMIT 1;
    IF v_base_item IS NULL THEN
      IF v_next_item IS NOT NULL AND v_next_item IS DISTINCT FROM v_item THEN
        RAISE EXCEPTION 'CONFLICT: % record % was added differently in another session', p_label, v_key USING ERRCODE='40001';
      END IF;
      v_result := v_result || jsonb_build_array(v_item);
    ELSIF v_next_item IS NULL THEN
      IF v_item IS DISTINCT FROM v_base_item THEN
        RAISE EXCEPTION 'CONFLICT: % record % was edited while it was being removed', p_label, v_key USING ERRCODE='40001';
      END IF;
    ELSIF v_item IS NOT DISTINCT FROM v_base_item THEN
      v_result := v_result || jsonb_build_array(v_next_item);
    ELSIF v_next_item IS NOT DISTINCT FROM v_base_item OR v_item IS NOT DISTINCT FROM v_next_item THEN
      v_result := v_result || jsonb_build_array(v_item);
    ELSE
      RAISE EXCEPTION 'CONFLICT: % record % was changed in another session', p_label, v_key USING ERRCODE='40001';
    END IF;
  END LOOP;

  -- A remote deletion wins unless the local copy also changed that record.
  FOR v_item IN SELECT value FROM jsonb_array_elements(v_base) LOOP
    v_key := public.lakbay_json_item_key(v_item);
    SELECT value INTO v_current_item FROM jsonb_array_elements(v_current) WHERE public.lakbay_json_item_key(value)=v_key LIMIT 1;
    SELECT value INTO v_next_item FROM jsonb_array_elements(v_next) WHERE public.lakbay_json_item_key(value)=v_key LIMIT 1;
    IF v_current_item IS NULL AND v_next_item IS NOT NULL AND v_next_item IS DISTINCT FROM v_item THEN
      RAISE EXCEPTION 'CONFLICT: % record % was removed while it was being edited', p_label, v_key USING ERRCODE='40001';
    END IF;
  END LOOP;

  -- Add records created locally after the base snapshot.
  FOR v_item IN SELECT value FROM jsonb_array_elements(v_next) LOOP
    v_key := public.lakbay_json_item_key(v_item);
    IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_base) WHERE public.lakbay_json_item_key(value)=v_key) THEN
      SELECT value INTO v_current_item FROM jsonb_array_elements(v_current) WHERE public.lakbay_json_item_key(value)=v_key LIMIT 1;
      IF v_current_item IS NULL THEN
        v_result := v_result || jsonb_build_array(v_item);
      ELSIF v_current_item IS DISTINCT FROM v_item THEN
        RAISE EXCEPTION 'CONFLICT: % record % was added differently in another session', p_label, v_key USING ERRCODE='40001';
      END IF;
    END IF;
  END LOOP;
  RETURN v_result;
END;
$$;

CREATE OR REPLACE FUNCTION public.lakbay_merge_json_document(
  p_base jsonb, p_current jsonb, p_next jsonb, p_label text
)
RETURNS jsonb
LANGUAGE plpgsql
IMMUTABLE
AS $$
DECLARE
  v_base jsonb := CASE WHEN jsonb_typeof(p_base)='object' THEN p_base ELSE '{}'::jsonb END;
  v_current jsonb := CASE WHEN jsonb_typeof(p_current)='object' THEN p_current ELSE '{}'::jsonb END;
  v_next jsonb := CASE WHEN jsonb_typeof(p_next)='object' THEN p_next ELSE '{}'::jsonb END;
  v_result jsonb := '{}'::jsonb;
  v_key text;
  v_base_value jsonb;
  v_current_value jsonb;
  v_next_value jsonb;
  v_value jsonb;
BEGIN
  FOR v_key IN
    SELECT key FROM (
      SELECT jsonb_object_keys(v_base) AS key UNION SELECT jsonb_object_keys(v_current)
      UNION SELECT jsonb_object_keys(v_next)
    ) keys
  LOOP
    v_base_value := CASE WHEN v_base ? v_key THEN v_base->v_key ELSE NULL END;
    v_current_value := CASE WHEN v_current ? v_key THEN v_current->v_key ELSE NULL END;
    v_next_value := CASE WHEN v_next ? v_key THEN v_next->v_key ELSE NULL END;
    IF v_current_value IS NOT DISTINCT FROM v_base_value THEN
      v_value := v_next_value;
    ELSIF v_next_value IS NOT DISTINCT FROM v_base_value OR v_current_value IS NOT DISTINCT FROM v_next_value THEN
      v_value := v_current_value;
    ELSIF jsonb_typeof(v_base_value)='array' AND jsonb_typeof(v_current_value)='array' AND jsonb_typeof(v_next_value)='array' THEN
      v_value := public.lakbay_merge_json_array(v_base_value,v_current_value,v_next_value,p_label || '.' || v_key);
    ELSE
      RAISE EXCEPTION 'CONFLICT: % field % was changed in another session', p_label, v_key USING ERRCODE='40001';
    END IF;
    IF v_value IS NOT NULL THEN v_result := v_result || jsonb_build_object(v_key,v_value); END IF;
  END LOOP;
  RETURN v_result;
END;
$$;

CREATE OR REPLACE FUNCTION public.lakbay_assert_trip_editor(p_trip_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=public
AS $$
DECLARE v_user uuid := auth.uid();
BEGIN
  IF v_user IS NULL THEN RAISE EXCEPTION 'Sign in to save trip changes'; END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.trips t WHERE t.id=p_trip_id AND (
      t.owner_id=v_user OR EXISTS (
        SELECT 1 FROM public.trip_members tm
        WHERE tm.trip_id=p_trip_id AND tm.user_id=v_user AND COALESCE(tm.role,'member')<>'viewer'
      )
    )
  ) THEN RAISE EXCEPTION 'You do not have permission to edit this trip'; END IF;
END;
$$;

CREATE OR REPLACE FUNCTION public.save_trip_state_merged(p_trip_id uuid,p_base_state jsonb,p_next_state jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=public
AS $$
DECLARE
  v_trip public.trips%ROWTYPE;
  v_user uuid := auth.uid();
  v_base_workspace jsonb := COALESCE(p_base_state->'workspace_data','{}'::jsonb);
  v_next_workspace jsonb := COALESCE(p_next_state->'workspace_data','{}'::jsonb);
  v_current_workspace jsonb;
  v_merged_workspace jsonb;
  v_base_fields jsonb;
  v_current_fields jsonb;
  v_next_fields jsonb;
  v_merged_fields jsonb;
  v_base_expenses jsonb;
  v_next_expenses jsonb;
BEGIN
  PERFORM public.lakbay_assert_trip_editor(p_trip_id);
  SELECT * INTO v_trip FROM public.trips WHERE id=p_trip_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Trip not found'; END IF;
  v_current_workspace := COALESCE(v_trip.workspace_data,'{}'::jsonb);
  IF v_trip.owner_id IS DISTINCT FROM v_user THEN
    v_base_expenses := CASE WHEN jsonb_typeof(v_base_workspace->'expenses')='array' THEN v_base_workspace->'expenses' ELSE '[]'::jsonb END;
    v_next_expenses := CASE WHEN jsonb_typeof(v_next_workspace->'expenses')='array' THEN v_next_workspace->'expenses' ELSE '[]'::jsonb END;
    IF EXISTS (
      SELECT 1 FROM jsonb_array_elements(v_base_expenses) base_expense
      WHERE NOT EXISTS (
        SELECT 1 FROM jsonb_array_elements(v_next_expenses) next_expense
        WHERE public.lakbay_json_item_key(next_expense.value)=public.lakbay_json_item_key(base_expense.value)
          AND next_expense.value=base_expense.value
      )
    ) THEN RAISE EXCEPTION 'Only the trip owner can edit or delete a logged expense'; END IF;
  END IF;
  v_merged_workspace := public.lakbay_merge_json_document(v_base_workspace,v_current_workspace,v_next_workspace,'Trip data');
  v_base_fields := jsonb_build_object('emoji',p_base_state->'emoji','destination',p_base_state->'destination','days',p_base_state->'days','notes',p_base_state->'notes','visibility',p_base_state->'visibility');
  v_current_fields := jsonb_build_object('emoji',to_jsonb(v_trip.emoji),'destination',to_jsonb(v_trip.destination),'days',to_jsonb(v_trip.days),'notes',to_jsonb(v_trip.notes),'visibility',to_jsonb(v_trip.visibility));
  v_next_fields := jsonb_build_object('emoji',p_next_state->'emoji','destination',p_next_state->'destination','days',p_next_state->'days','notes',p_next_state->'notes','visibility',p_next_state->'visibility');
  v_merged_fields := public.lakbay_merge_json_document(v_base_fields,v_current_fields,v_next_fields,'Trip settings');
  UPDATE public.trips SET
    emoji=v_merged_fields->>'emoji', destination=v_merged_fields->>'destination',
    days=COALESCE(v_merged_fields->'days','[]'::jsonb), notes=COALESCE(v_merged_fields->'notes','[]'::jsonb),
    visibility=v_merged_fields->>'visibility', workspace_data=v_merged_workspace
  WHERE id=p_trip_id;
  RETURN jsonb_build_object('state',jsonb_build_object(
    'emoji',v_merged_fields->'emoji','destination',v_merged_fields->'destination','days',v_merged_fields->'days',
    'notes',v_merged_fields->'notes','visibility',v_merged_fields->'visibility','workspace_data',v_merged_workspace
  ));
END;
$$;

CREATE OR REPLACE FUNCTION public.save_trip_food_changes(
  p_trip_id uuid,p_base_food jsonb,p_next_food jsonb,p_append_expenses jsonb DEFAULT '[]'::jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=public
AS $$
DECLARE
  v_trip public.trips%ROWTYPE;
  v_workspace jsonb;
  v_base_food jsonb := COALESCE(p_base_food,'{}'::jsonb);
  v_current_food jsonb;
  v_merged_food jsonb;
  v_expenses jsonb;
  v_append jsonb := CASE WHEN jsonb_typeof(p_append_expenses)='array' THEN p_append_expenses ELSE '[]'::jsonb END;
  v_expense jsonb;
BEGIN
  PERFORM public.lakbay_assert_trip_editor(p_trip_id);
  SELECT * INTO v_trip FROM public.trips WHERE id=p_trip_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Trip not found'; END IF;
  v_workspace := COALESCE(v_trip.workspace_data,'{}'::jsonb);
  v_current_food := COALESCE(v_workspace->'food','{}'::jsonb);
  v_merged_food := public.lakbay_merge_json_document(v_base_food,v_current_food,COALESCE(p_next_food,'{}'::jsonb),'Food');
  v_expenses := CASE WHEN jsonb_typeof(v_workspace->'expenses')='array' THEN v_workspace->'expenses' ELSE '[]'::jsonb END;
  FOR v_expense IN SELECT value FROM jsonb_array_elements(v_append) LOOP
    IF NOT EXISTS (
      SELECT 1 FROM jsonb_array_elements(v_expenses) existing
      WHERE existing.value->>'id'=v_expense->>'id' AND NULLIF(v_expense->>'id','') IS NOT NULL
    ) THEN v_expenses := v_expenses || jsonb_build_array(v_expense); END IF;
  END LOOP;
  v_workspace := jsonb_set(jsonb_set(v_workspace,'{food}',v_merged_food,true),'{expenses}',v_expenses,true);
  UPDATE public.trips SET workspace_data=v_workspace WHERE id=p_trip_id;
  RETURN jsonb_build_object('food',v_merged_food,'expenses',v_expenses,'workspace_data',v_workspace);
END;
$$;

REVOKE ALL ON FUNCTION public.lakbay_json_item_key(jsonb) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.lakbay_merge_json_array(jsonb,jsonb,jsonb,text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.lakbay_merge_json_document(jsonb,jsonb,jsonb,text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.lakbay_assert_trip_editor(uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.save_trip_state_merged(uuid,jsonb,jsonb) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.save_trip_food_changes(uuid,jsonb,jsonb,jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.save_trip_state_merged(uuid,jsonb,jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.save_trip_food_changes(uuid,jsonb,jsonb,jsonb) TO authenticated;
NOTIFY pgrst, 'reload schema';
