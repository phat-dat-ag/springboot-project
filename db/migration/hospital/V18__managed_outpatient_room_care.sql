-- Physical room permissions apply before staff select an encounter.
CREATE TABLE outpatient_room_operator_assignments (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    room_id uuid NOT NULL REFERENCES outpatient_rooms(id),
    staff_user_id uuid NOT NULL,
    assigned_by_user_id uuid NOT NULL,
    assigned_at timestamptz NOT NULL DEFAULT clock_timestamp() CHECK (isfinite(assigned_at)),
    ended_by_user_id uuid,
    ended_at timestamptz CHECK (isfinite(ended_at) AND ended_at >= assigned_at),
    CHECK (num_nonnulls(ended_by_user_id, ended_at) IN (0, 2))
);
CREATE UNIQUE INDEX uq_outpatient_active_room_operator
    ON outpatient_room_operator_assignments(room_id, staff_user_id) WHERE ended_at IS NULL;

CREATE TRIGGER guard_outpatient_room_operator_assignment BEFORE INSERT OR UPDATE
    ON outpatient_room_operator_assignments FOR EACH ROW
    EXECUTE FUNCTION guard_outpatient_cashier_assignment();

CREATE TABLE outpatient_room_doctor_events (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    encounter_id uuid NOT NULL,
    visit_id uuid NOT NULL,
    room_id uuid NOT NULL,
    previous_doctor_id uuid REFERENCES doctors(id),
    doctor_id uuid NOT NULL REFERENCES doctors(id),
    actor_user_id uuid NOT NULL,
    occurred_at timestamptz NOT NULL DEFAULT clock_timestamp() CHECK (isfinite(occurred_at)),
    CHECK (previous_doctor_id IS DISTINCT FROM doctor_id),
    FOREIGN KEY (encounter_id, visit_id, room_id)
        REFERENCES medical_encounters(id, visit_id, room_id)
);
CREATE INDEX ix_outpatient_room_doctor_timeline
    ON outpatient_room_doctor_events(encounter_id, occurred_at, id);

CREATE TABLE outpatient_room_calls (
    request_id uuid PRIMARY KEY,
    ticket_id uuid NOT NULL REFERENCES outpatient_tickets(id),
    actor_user_id uuid NOT NULL,
    called_at timestamptz NOT NULL DEFAULT clock_timestamp() CHECK (isfinite(called_at))
);

CREATE TRIGGER reject_room_operator_delete BEFORE DELETE ON outpatient_room_operator_assignments
    FOR EACH ROW EXECUTE FUNCTION reject_record_mutation();
CREATE TRIGGER reject_room_doctor_event_mutation BEFORE UPDATE OR DELETE
    ON outpatient_room_doctor_events FOR EACH ROW EXECUTE FUNCTION reject_record_mutation();
CREATE TRIGGER reject_room_call_mutation BEFORE UPDATE OR DELETE
    ON outpatient_room_calls FOR EACH ROW EXECUTE FUNCTION reject_record_mutation();

DO $$
DECLARE
    table_name text;
BEGIN
    FOREACH table_name IN ARRAY ARRAY['outpatient_room_operator_assignments',
        'outpatient_room_doctor_events', 'outpatient_room_calls']
    LOOP
        EXECUTE format('CREATE TRIGGER reject_truncate BEFORE TRUNCATE ON %I
            FOR EACH STATEMENT EXECUTE FUNCTION reject_record_mutation()', table_name);
    END LOOP;
END;
$$;

-- The physical room stays occupied at the date boundary.
CREATE UNIQUE INDEX uq_outpatient_serving_room ON outpatient_tickets(room_id)
    WHERE room_id IS NOT NULL AND status = 'serving';
