ALTER TABLE medical_encounters
    DROP CONSTRAINT medical_encounters_status_check,
    ADD CONSTRAINT medical_encounters_status_check CHECK (status IN (
        'scheduled', 'arrived', 'in_progress', 'paused', 'completed',
        'cancelled', 'entered_in_error', 'skipped'
    )),
    ADD CONSTRAINT managed_pause_requires_started_room CHECK (status <> 'paused' OR (
        room_id IS NOT NULL AND doctor_id IS NOT NULL AND started_at IS NOT NULL
        AND ended_at IS NULL
    ));

ALTER TABLE encounter_status_histories
    DROP CONSTRAINT encounter_status_histories_from_status_check,
    DROP CONSTRAINT encounter_status_histories_to_status_check,
    ADD CHECK (from_status IN ('scheduled', 'arrived', 'in_progress', 'paused', 'completed',
        'cancelled', 'entered_in_error', 'skipped')),
    ADD CHECK (to_status IN ('scheduled', 'arrived', 'in_progress', 'paused', 'completed',
        'cancelled', 'entered_in_error', 'skipped')),
    ADD UNIQUE (id, encounter_id);

CREATE UNIQUE INDEX uq_outpatient_active_room_patient ON medical_encounters(patient_id)
    WHERE room_id IS NOT NULL AND status IN ('arrived', 'in_progress');

ALTER TABLE outpatient_tickets
    DROP CONSTRAINT outpatient_tickets_status_check,
    ADD CHECK (status IN ('waiting', 'missed', 'serving', 'paused', 'served', 'cancelled')),
    ADD CHECK (status <> 'paused' OR room_id IS NOT NULL);

ALTER TABLE outpatient_ticket_events
    DROP CONSTRAINT outpatient_ticket_events_status_check,
    ADD CHECK (status IN ('waiting', 'missed', 'serving', 'paused', 'served', 'cancelled'));

CREATE INDEX ix_outpatient_paused_ticket ON outpatient_tickets(counter_id, ticket_number)
    WHERE status = 'paused';

CREATE TABLE outpatient_room_awaited_orders (
    pause_history_id uuid NOT NULL,
    encounter_id uuid NOT NULL,
    order_id uuid NOT NULL,
    PRIMARY KEY (pause_history_id, order_id),
    FOREIGN KEY (pause_history_id, encounter_id)
        REFERENCES encounter_status_histories(id, encounter_id),
    FOREIGN KEY (order_id, encounter_id)
        REFERENCES ancillary_orders(id, ordering_encounter_id)
);

CREATE TRIGGER protect_awaited_orders BEFORE UPDATE OR DELETE ON outpatient_room_awaited_orders
    FOR EACH ROW EXECUTE FUNCTION reject_record_mutation();
CREATE TRIGGER reject_awaited_orders_truncate BEFORE TRUNCATE ON outpatient_room_awaited_orders
    FOR EACH STATEMENT EXECUTE FUNCTION reject_record_mutation();

CREATE OR REPLACE FUNCTION guard_outpatient_ticket() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    queue_room uuid;
BEGIN
    SELECT room_id INTO queue_room FROM outpatient_queue_counters WHERE id = NEW.counter_id;
    IF NEW.room_id IS DISTINCT FROM queue_room THEN
        RAISE EXCEPTION 'Ticket must use the queue for its room' USING ERRCODE = '23514';
    END IF;
    IF TG_OP = 'INSERT' AND NEW.status <> 'waiting' THEN
        RAISE EXCEPTION 'Tickets are issued in waiting status' USING ERRCODE = '23514';
    END IF;
    IF TG_OP = 'UPDATE' THEN
        IF ROW(NEW.id, NEW.counter_id, NEW.ticket_number, NEW.encounter_id, NEW.room_id)
                IS DISTINCT FROM
           ROW(OLD.id, OLD.counter_id, OLD.ticket_number, OLD.encounter_id, OLD.room_id)
           OR (OLD.visit_id IS NOT NULL AND OLD.visit_id IS DISTINCT FROM NEW.visit_id)
           OR NOT (CASE OLD.status
               WHEN 'waiting' THEN NEW.status IN ('missed', 'serving', 'cancelled')
               WHEN 'missed' THEN NEW.status IN ('serving', 'cancelled')
               WHEN 'paused' THEN NEW.status IN ('serving', 'cancelled')
               WHEN 'serving' THEN NEW.status IN ('missed', 'served', 'cancelled', 'paused')
                   OR (NEW.status = 'serving' AND OLD.visit_id IS NULL
                       AND NEW.visit_id IS NOT NULL
                       AND NEW.reason IS NOT DISTINCT FROM 'intake_registered')
               ELSE false
           END) THEN
            RAISE EXCEPTION 'Invalid ticket transition or identity change' USING ERRCODE = '23514';
        END IF;
        IF (NEW.status = 'paused' AND NOT EXISTS (
            SELECT 1 FROM medical_encounters WHERE id = NEW.encounter_id AND status = 'paused'
        )) OR (OLD.status = 'paused' AND NEW.status = 'serving' AND NOT EXISTS (
            SELECT 1 FROM medical_encounters WHERE id = NEW.encounter_id AND status = 'in_progress'
        )) THEN
            RAISE EXCEPTION 'Ticket does not match room pause or resume' USING ERRCODE = '23514';
        END IF;
        NEW.changed_at := clock_timestamp();
    END IF;
    IF NEW.visit_id IS NOT NULL THEN
        PERFORM lock_managed_visit(NEW.visit_id);
    END IF;
    RETURN NEW;
END;
$$;
