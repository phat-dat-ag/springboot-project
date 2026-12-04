-- Phase 1 keeps pending registrations and settlement charges distinct from paid allocations.
ALTER TABLE medical_encounters ADD COLUMN examination_priced_on date
    CHECK (examination_priced_on IS NULL OR (room_id IS NOT NULL AND isfinite(examination_priced_on)));

ALTER TABLE outpatient_money_movements
    ADD COLUMN examination_quote_token text,
    ADD COLUMN examination_payment_method text,
    ADD CHECK (
        (examination_quote_token IS NULL AND examination_payment_method IS NULL)
        OR (kind = 'examination_payment' AND examination_quote_token IS NOT NULL
            AND examination_quote_token ~ '^[0-9a-f]{64}$'
            AND examination_payment_method IS NOT NULL
            AND ((amount_vnd = 0 AND examination_payment_method = 'no_amount_due')
                OR (amount_vnd > 0 AND examination_payment_method = 'cash')))
    );

CREATE TABLE outpatient_examination_payment_items (
    encounter_id uuid PRIMARY KEY,
    visit_id uuid NOT NULL,
    movement_id uuid NOT NULL,
    FOREIGN KEY (encounter_id, visit_id) REFERENCES medical_encounters(id, visit_id),
    FOREIGN KEY (movement_id, visit_id) REFERENCES outpatient_money_movements(id, visit_id)
);
CREATE INDEX ix_examination_payment_items_movement
    ON outpatient_examination_payment_items(movement_id);

CREATE FUNCTION guard_examination_payment_item() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM outpatient_money_movements movement
        JOIN medical_encounters room ON room.id = NEW.encounter_id
            AND room.visit_id = movement.visit_id
        WHERE movement.id = NEW.movement_id AND movement.visit_id = NEW.visit_id
            AND movement.kind = 'examination_payment' AND room.room_id IS NOT NULL
    ) THEN
        RAISE EXCEPTION 'An examination payment allocation requires a managed room and payment'
            USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER guard_examination_payment_item BEFORE INSERT ON outpatient_examination_payment_items
    FOR EACH ROW EXECUTE FUNCTION guard_examination_payment_item();

CREATE TABLE outpatient_cashier_assignments (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    staff_user_id uuid NOT NULL,
    assigned_by_user_id uuid NOT NULL,
    assigned_at timestamptz NOT NULL DEFAULT clock_timestamp() CHECK (isfinite(assigned_at)),
    ended_by_user_id uuid,
    ended_at timestamptz CHECK (isfinite(ended_at) AND ended_at >= assigned_at),
    CHECK (num_nonnulls(ended_by_user_id, ended_at) IN (0, 2))
);
CREATE UNIQUE INDEX uq_outpatient_active_cashier ON outpatient_cashier_assignments(staff_user_id)
    WHERE ended_at IS NULL;

CREATE FUNCTION guard_outpatient_cashier_assignment() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF (TG_OP = 'INSERT' AND NEW.ended_at IS NOT NULL)
        OR (TG_OP = 'UPDATE' AND (
            OLD.ended_at IS NOT NULL OR NEW.ended_at IS NULL
            OR (to_jsonb(NEW) - ARRAY['ended_at', 'ended_by_user_id'])
                IS DISTINCT FROM
               (to_jsonb(OLD) - ARRAY['ended_at', 'ended_by_user_id'])
        )) THEN
        RAISE EXCEPTION 'Only an active cashier assignment can be ended' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER guard_outpatient_cashier_assignment BEFORE INSERT OR UPDATE
    ON outpatient_cashier_assignments FOR EACH ROW
    EXECUTE FUNCTION guard_outpatient_cashier_assignment();
CREATE TRIGGER reject_cashier_assignment_delete BEFORE DELETE ON outpatient_cashier_assignments
    FOR EACH ROW EXECUTE FUNCTION reject_record_mutation();

CREATE TABLE outpatient_reception_calls (
    request_id uuid PRIMARY KEY,
    ticket_id uuid NOT NULL REFERENCES outpatient_tickets(id),
    actor_user_id uuid NOT NULL,
    called_at timestamptz NOT NULL DEFAULT clock_timestamp() CHECK (isfinite(called_at))
);

CREATE TRIGGER reject_payment_item_mutation BEFORE UPDATE OR DELETE
    ON outpatient_examination_payment_items FOR EACH ROW EXECUTE FUNCTION reject_record_mutation();
CREATE TRIGGER reject_reception_call_mutation BEFORE UPDATE OR DELETE
    ON outpatient_reception_calls FOR EACH ROW EXECUTE FUNCTION reject_record_mutation();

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
               WHEN 'serving' THEN NEW.status IN ('missed', 'served', 'cancelled')
                   OR (NEW.status = 'serving' AND OLD.visit_id IS NULL
                       AND NEW.visit_id IS NOT NULL
                       AND NEW.reason IS NOT DISTINCT FROM 'intake_registered')
               ELSE false
           END) THEN
            RAISE EXCEPTION 'Invalid ticket transition or identity change' USING ERRCODE = '23514';
        END IF;
        NEW.changed_at := clock_timestamp();
    END IF;
    IF NEW.visit_id IS NOT NULL THEN
        PERFORM lock_managed_visit(NEW.visit_id);
    END IF;
    RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION maintain_outpatient_encounter_link() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'INSERT' AND NEW.visit_id IS NULL AND NEW.room_id IS NULL THEN
        NEW.visit_id := NEW.id;
        INSERT INTO outpatient_visits(id, patient_id, created_at)
        VALUES (NEW.id, NEW.patient_id, NEW.created_at);
        RETURN NEW;
    END IF;
    IF TG_OP = 'UPDATE' THEN
        IF ROW(NEW.visit_id, NEW.patient_id, NEW.room_id, NEW.payment_category)
            IS DISTINCT FROM
           ROW(OLD.visit_id, OLD.patient_id, OLD.room_id, OLD.payment_category) THEN
            RAISE EXCEPTION 'Encounter registration identity is immutable' USING ERRCODE = '23514';
        END IF;
        IF OLD.room_id IS NOT NULL AND OLD.status IN ('completed', 'skipped') THEN
            RAISE EXCEPTION 'Resolved room records are immutable' USING ERRCODE = '23514';
        END IF;
    END IF;
    IF NEW.room_id IS NOT NULL THEN
        PERFORM require_open_outpatient_visit(NEW.visit_id);
        IF TG_OP = 'INSERT' THEN
            PERFORM 1 FROM examination_rates WHERE id = NEW.examination_rate_id FOR SHARE;
        ELSIF ROW(NEW.examination_rate_id, NEW.examination_price_vnd, NEW.examination_priced_on)
            IS DISTINCT FROM
              ROW(OLD.examination_rate_id, OLD.examination_price_vnd, OLD.examination_priced_on)
        THEN
            PERFORM 1 FROM examination_rates WHERE id = NEW.examination_rate_id FOR SHARE;
            IF OLD.status <> 'scheduled' OR NEW.status <> 'scheduled'
                OR NEW.examination_priced_on IS NULL
                OR EXISTS (SELECT 1 FROM outpatient_money_movements
                    WHERE visit_id = NEW.visit_id AND kind = 'examination_payment')
                OR NOT EXISTS (
                    SELECT 1 FROM examination_rates rate
                    JOIN outpatient_visits visit ON visit.id = NEW.visit_id
                    WHERE rate.id = NEW.examination_rate_id
                        AND NEW.examination_priced_on >= visit.registration_date
                        AND rate.effective_dates @> NEW.examination_priced_on
                )
            THEN
                RAISE EXCEPTION 'Only an unpaid scheduled room may be repriced at an effective rate'
                    USING ERRCODE = '23514';
            END IF;
        ELSIF NEW.status IN ('completed', 'skipped') THEN
            SELECT revision INTO NEW.resolution_revision FROM outpatient_visits
            WHERE id = NEW.visit_id;
        END IF;
        IF TG_OP = 'INSERT' AND (NEW.status <> 'scheduled' OR NOT EXISTS (
            SELECT 1 FROM examination_rates rate JOIN outpatient_visits visit
                ON visit.id = NEW.visit_id
            WHERE rate.id = NEW.examination_rate_id
              AND rate.effective_dates @> visit.registration_date
              AND NEW.examination_priced_on IS NULL
        )) THEN
            RAISE EXCEPTION 'A new room requires a scheduled status and an effective rate'
                USING ERRCODE = '23514';
        END IF;
    ELSIF EXISTS (
        SELECT 1 FROM outpatient_visits
        WHERE id = NEW.visit_id AND payment_category IS NOT NULL
    ) THEN
        RAISE EXCEPTION 'A managed encounter requires a room' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION protect_examination_rate() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF to_jsonb(NEW) - 'effective_dates' IS DISTINCT FROM to_jsonb(OLD) - 'effective_dates'
       OR lower(NEW.effective_dates) <> lower(OLD.effective_dates)
       OR NOT upper_inf(OLD.effective_dates) OR upper_inf(NEW.effective_dates)
       OR EXISTS (
           SELECT 1 FROM medical_encounters room JOIN outpatient_visits visit
               ON visit.id = room.visit_id
           WHERE room.examination_rate_id = OLD.id
             AND NOT NEW.effective_dates @> coalesce(room.examination_priced_on, visit.registration_date)
       ) THEN
        RAISE EXCEPTION 'Only an open rate period may be closed, preserving all applications'
            USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;
