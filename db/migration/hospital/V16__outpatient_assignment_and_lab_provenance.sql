CREATE TABLE outpatient_room_staff_assignments (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    encounter_id uuid NOT NULL,
    visit_id uuid NOT NULL,
    room_id uuid NOT NULL,
    staff_user_id uuid NOT NULL,
    assigned_by_user_id uuid NOT NULL,
    assigned_at timestamptz NOT NULL DEFAULT clock_timestamp() CHECK (isfinite(assigned_at)),
    ended_by_user_id uuid,
    ended_at timestamptz CHECK (isfinite(ended_at) AND ended_at >= assigned_at),
    end_reason text CHECK (btrim(end_reason) <> ''),
    FOREIGN KEY (encounter_id, visit_id, room_id)
        REFERENCES medical_encounters(id, visit_id, room_id),
    CHECK (num_nonnulls(ended_by_user_id, ended_at, end_reason) IN (0, 3))
);

CREATE UNIQUE INDEX uq_outpatient_current_room_staff
    ON outpatient_room_staff_assignments(encounter_id, staff_user_id) WHERE ended_at IS NULL;
CREATE INDEX ix_outpatient_staff_work
    ON outpatient_room_staff_assignments(staff_user_id, encounter_id) WHERE ended_at IS NULL;

CREATE FUNCTION guard_outpatient_staff_assignment() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'INSERT' THEN
        PERFORM require_open_outpatient_visit(NEW.visit_id);
        IF NEW.ended_at IS NOT NULL OR NOT EXISTS (
            SELECT 1 FROM medical_encounters WHERE id = NEW.encounter_id AND visit_id = NEW.visit_id
              AND status NOT IN ('completed', 'skipped')
        ) THEN
            RAISE EXCEPTION 'Staff assignment requires an unresolved room'
                USING ERRCODE = '23514';
        END IF;
    ELSE
        PERFORM lock_managed_visit(NEW.visit_id);
        IF OLD.ended_at IS NOT NULL OR NEW.ended_at IS NULL
            OR (to_jsonb(NEW) - ARRAY['ended_by_user_id', 'ended_at', 'end_reason'])
                IS DISTINCT FROM
               (to_jsonb(OLD) - ARRAY['ended_by_user_id', 'ended_at', 'end_reason']) THEN
            RAISE EXCEPTION 'Only an active staff assignment can be ended'
                USING ERRCODE = '23514';
        END IF;
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER guard_outpatient_staff_assignment BEFORE INSERT OR UPDATE
    ON outpatient_room_staff_assignments FOR EACH ROW
    EXECUTE FUNCTION guard_outpatient_staff_assignment();
CREATE TRIGGER reject_assignment_delete BEFORE DELETE ON outpatient_room_staff_assignments
    FOR EACH ROW EXECUTE FUNCTION reject_record_mutation();
CREATE TRIGGER reject_truncate BEFORE TRUNCATE ON outpatient_room_staff_assignments
    FOR EACH STATEMENT EXECUTE FUNCTION reject_record_mutation();

CREATE FUNCTION guard_outpatient_lab_order() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    target_visit uuid;
BEGIN
    IF TG_OP = 'UPDATE' AND ROW(NEW.encounter_id, NEW.ancillary_order_id)
        IS DISTINCT FROM ROW(OLD.encounter_id, OLD.ancillary_order_id) THEN
        RAISE EXCEPTION 'Laboratory order provenance is immutable' USING ERRCODE = '23514';
    END IF;

    SELECT visit_id INTO target_visit FROM medical_encounters
    WHERE id = NEW.encounter_id AND room_id IS NOT NULL;
    IF target_visit IS NOT NULL THEN
        PERFORM lock_managed_visit(target_visit);
        IF NOT EXISTS (
            SELECT 1 FROM ancillary_orders work
            JOIN ancillary_services service ON service.id = work.service_id
            WHERE work.id = NEW.ancillary_order_id AND work.visit_id = target_visit
              AND work.ordering_doctor_id = NEW.ordering_doctor_id AND service.service_kind = 'lab'
        ) THEN
            RAISE EXCEPTION 'Managed laboratory orders require linked ancillary work'
                USING ERRCODE = '23514';
        END IF;
        IF NEW.status IN ('in_progress', 'completed') AND NOT EXISTS (
            SELECT 1 FROM ancillary_orders WHERE id = NEW.ancillary_order_id
              AND status IN ('in_progress', 'completed')
        ) THEN
            RAISE EXCEPTION 'Managed laboratory performance requires authorized ancillary work'
                USING ERRCODE = '23514';
        END IF;
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER guard_outpatient_lab_order BEFORE INSERT OR UPDATE ON lab_orders
    FOR EACH ROW EXECUTE FUNCTION guard_outpatient_lab_order();

CREATE FUNCTION require_outpatient_lab_performance(target_lab_order uuid) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
    work_id uuid;
    target_visit uuid;
BEGIN
    SELECT ancillary_order_id INTO work_id FROM lab_orders WHERE id = target_lab_order;
    IF work_id IS NOT NULL THEN
        SELECT visit_id INTO target_visit FROM ancillary_orders WHERE id = work_id;
        PERFORM lock_managed_visit(target_visit);
        IF NOT EXISTS (
            SELECT 1 FROM ancillary_orders WHERE id = work_id
              AND status IN ('in_progress', 'completed')
        ) THEN
            RAISE EXCEPTION 'Managed laboratory performance requires authorized ancillary work'
                USING ERRCODE = '23514';
        END IF;
    END IF;
END;
$$;

CREATE FUNCTION guard_outpatient_lab_detail() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    target_lab_order uuid;
BEGIN
    IF TG_TABLE_NAME = 'lab_order_items' THEN
        IF TG_OP = 'UPDATE' AND OLD.lab_order_id <> NEW.lab_order_id THEN
            RAISE EXCEPTION 'Laboratory item ownership is immutable' USING ERRCODE = '23514';
        END IF;
        IF NEW.status IN ('collected', 'in_progress', 'completed') THEN
            PERFORM require_outpatient_lab_performance(NEW.lab_order_id);
        END IF;
    ELSE
        IF TG_OP = 'UPDATE' AND OLD.lab_order_item_id <> NEW.lab_order_item_id THEN
            RAISE EXCEPTION 'Laboratory result ownership is immutable' USING ERRCODE = '23514';
        END IF;
        IF NEW.status IN ('preliminary', 'verified') THEN
            SELECT lab_order_id INTO target_lab_order
            FROM lab_order_items WHERE id = NEW.lab_order_item_id;
            PERFORM require_outpatient_lab_performance(target_lab_order);
        END IF;
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER guard_outpatient_lab_item BEFORE INSERT OR UPDATE ON lab_order_items
    FOR EACH ROW EXECUTE FUNCTION guard_outpatient_lab_detail();
CREATE TRIGGER guard_outpatient_lab_result BEFORE INSERT OR UPDATE ON lab_results
    FOR EACH ROW EXECUTE FUNCTION guard_outpatient_lab_detail();

