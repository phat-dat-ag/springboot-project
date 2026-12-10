ALTER TABLE medical_encounters
    ADD COLUMN departure_note varchar(4000),
    DROP CONSTRAINT medical_encounters_status_check,
    DROP CONSTRAINT medical_encounters_check6,
    DROP CONSTRAINT medical_encounters_check8,
    ADD CONSTRAINT medical_encounters_status_check CHECK (status IN (
        'scheduled', 'arrived', 'in_progress', 'paused', 'completed',
        'cancelled', 'entered_in_error', 'skipped', 'left_during_care'
    )),
    ADD CONSTRAINT managed_room_resolution_check CHECK (
        (room_id IS NOT NULL AND status IN ('completed', 'skipped', 'left_during_care'))
        = (resolved_by_user_id IS NOT NULL AND resolved_at IS NOT NULL
            AND resolution_revision IS NOT NULL)
    ),
    ADD CONSTRAINT room_resolution_reason_check CHECK (
        (status IN ('skipped', 'left_during_care')) = (resolution_reason IS NOT NULL)
    ),
    ADD CONSTRAINT room_departure_documentation_check CHECK (
        (status = 'left_during_care') = (departure_note IS NOT NULL)
        AND (status <> 'left_during_care' OR (
            room_id IS NOT NULL AND doctor_id IS NOT NULL AND started_at IS NOT NULL
            AND ended_at IS NOT NULL AND btrim(departure_note) <> ''
        ))
    );

ALTER TABLE encounter_status_histories
    DROP CONSTRAINT encounter_status_histories_from_status_check,
    DROP CONSTRAINT encounter_status_histories_to_status_check,
    ADD CHECK (from_status IN ('scheduled', 'arrived', 'in_progress', 'paused', 'completed',
        'cancelled', 'entered_in_error', 'skipped', 'left_during_care')),
    ADD CHECK (to_status IN ('scheduled', 'arrived', 'in_progress', 'paused', 'completed',
        'cancelled', 'entered_in_error', 'skipped', 'left_during_care'));

DROP INDEX ix_outpatient_unresolved_room;
CREATE INDEX ix_outpatient_unresolved_room ON medical_encounters(visit_id)
    WHERE room_id IS NOT NULL AND status NOT IN ('completed', 'skipped', 'left_during_care');

CREATE TABLE ancillary_work_starts (
    order_id uuid PRIMARY KEY,
    visit_id uuid NOT NULL,
    performer_user_id uuid NOT NULL,
    started_at timestamptz NOT NULL DEFAULT clock_timestamp() CHECK (isfinite(started_at)),
    FOREIGN KEY (order_id, visit_id) REFERENCES ancillary_orders(id, visit_id)
);

CREATE FUNCTION guard_ancillary_work_start() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    PERFORM guard_outpatient_finance(NEW.visit_id);
    IF NOT EXISTS (
        SELECT 1 FROM ancillary_orders work
        JOIN ancillary_authorization_orders coverage ON coverage.order_id = work.id
        JOIN medical_encounters room ON room.id = work.ordering_encounter_id
        WHERE work.id = NEW.order_id AND work.visit_id = NEW.visit_id
          AND work.status = 'in_progress' AND work.performer_user_id = NEW.performer_user_id
          AND work.order_request_key IS NOT NULL AND coverage.patient_pay_vnd IS NOT NULL
          AND room.status <> 'left_during_care'
          AND NOT EXISTS (SELECT 1 FROM ancillary_performances WHERE order_id = work.id)
    ) THEN
        RAISE EXCEPTION 'A work start requires a claimed, authorized order before room departure'
            USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER guard_ancillary_work_start BEFORE INSERT ON ancillary_work_starts
    FOR EACH ROW EXECUTE FUNCTION guard_ancillary_work_start();
CREATE TRIGGER protect_ancillary_work_start BEFORE UPDATE OR DELETE ON ancillary_work_starts
    FOR EACH ROW EXECUTE FUNCTION reject_record_mutation();
CREATE TRIGGER reject_truncate BEFORE TRUNCATE ON ancillary_work_starts
    FOR EACH STATEMENT EXECUTE FUNCTION reject_record_mutation();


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
        IF OLD.room_id IS NOT NULL AND OLD.status IN ('completed', 'skipped', 'left_during_care') THEN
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
        ELSIF NEW.status IN ('completed', 'skipped', 'left_during_care') THEN
            IF NEW.status = 'skipped' AND (OLD.started_at IS NOT NULL OR NEW.started_at IS NOT NULL) THEN
                RAISE EXCEPTION 'A room can be skipped only before care begins' USING ERRCODE = '23514';
            END IF;
            IF NEW.status = 'left_during_care' AND (
                OLD.status NOT IN ('in_progress', 'paused')
                OR OLD.started_at IS DISTINCT FROM NEW.started_at
                OR OLD.doctor_id IS DISTINCT FROM NEW.doctor_id
                OR NOT EXISTS (
                    SELECT 1 FROM doctors WHERE id = OLD.doctor_id
                      AND external_user_id = NEW.resolved_by_user_id AND deleted_at IS NULL
                )
            ) THEN
                RAISE EXCEPTION 'Departure requires started care and its assigned physician'
                    USING ERRCODE = '23514';
            END IF;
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

CREATE OR REPLACE FUNCTION guard_outpatient_staff_assignment() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'INSERT' THEN
        PERFORM require_open_outpatient_visit(NEW.visit_id);
        IF NEW.ended_at IS NOT NULL OR NOT EXISTS (
            SELECT 1 FROM medical_encounters WHERE id = NEW.encounter_id AND visit_id = NEW.visit_id
              AND status NOT IN ('completed', 'skipped', 'left_during_care')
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

CREATE OR REPLACE FUNCTION guard_ancillary_performance() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    PERFORM guard_outpatient_finance(NEW.visit_id);
    IF NOT EXISTS (
        SELECT 1 FROM ancillary_orders work
        JOIN ancillary_authorization_orders coverage ON coverage.order_id = work.id
        JOIN medical_encounters room ON room.id = work.ordering_encounter_id
        WHERE work.id = NEW.order_id AND work.visit_id = NEW.visit_id
          AND work.status = 'in_progress' AND work.performer_user_id = NEW.performer_user_id
          AND coverage.patient_pay_vnd IS NOT NULL
          AND (room.status <> 'left_during_care' OR EXISTS (
              SELECT 1 FROM ancillary_work_starts WHERE order_id = work.id
          ))
    ) THEN
        RAISE EXCEPTION 'Performance requires active authorized work and its performer'
            USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION guard_ancillary_performed_work() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.order_request_key IS NOT NULL AND (
        (NEW.status = 'cancelled' AND (
            EXISTS (SELECT 1 FROM ancillary_performances WHERE order_id = NEW.id)
            OR EXISTS (SELECT 1 FROM ancillary_work_starts WHERE order_id = NEW.id)
        ))
        OR (NEW.status = 'in_progress' AND EXISTS (
            SELECT 1 FROM medical_encounters
            WHERE id = NEW.ordering_encounter_id AND status = 'left_during_care'
        )) OR (NEW.status = 'completed' AND NOT EXISTS (
            SELECT 1 FROM ancillary_performances WHERE order_id = NEW.id
        ))
    ) THEN
        RAISE EXCEPTION 'Preserve started work and its posted charge, and claim work before departure'
            USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION guard_phase4_managed_prescription() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    encounter medical_encounters;
BEGIN
    SELECT * INTO encounter FROM medical_encounters WHERE id = NEW.encounter_id;
    IF encounter.room_id IS NULL THEN
        RETURN NEW;
    END IF;
    PERFORM require_open_outpatient_visit(encounter.visit_id);
    IF NEW.creation_digest IS NULL
        OR (encounter.status <> 'in_progress' AND NOT (
            TG_OP = 'UPDATE' AND OLD.status = 'draft' AND NEW.status = 'cancelled'
            AND encounter.status IN ('paused', 'left_during_care')
        ))
        OR (NEW.status = 'signed' AND EXISTS (
            SELECT 1 FROM prescription_items WHERE prescription_id = NEW.id
            AND medication_snapshot IS NULL
        )) THEN
        RAISE EXCEPTION 'Managed prescribing requires active care and snapshotted items'
            USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION guard_outpatient_finalization() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    closing_room medical_encounters;
BEGIN
    PERFORM require_open_outpatient_visit(NEW.visit_id);
    SELECT * INTO closing_room FROM medical_encounters
        WHERE id = NEW.closing_encounter_id AND visit_id = NEW.visit_id;
    IF closing_room.room_id IS NULL OR closing_room.status NOT IN ('completed', 'left_during_care')
        OR NEW.request_id IS NULL OR NEW.conclusion_encounter_id <> closing_room.id
        OR NEW.finalized_by_doctor_id IS DISTINCT FROM closing_room.doctor_id
        OR NOT EXISTS (
            SELECT 1 FROM doctors WHERE id = NEW.finalized_by_doctor_id
              AND external_user_id = NEW.finalized_by_user_id AND deleted_at IS NULL
        )
        OR closing_room.resolution_revision IS NULL
        OR NEW.finalized_at < closing_room.resolved_at
        OR closing_room.id IS DISTINCT FROM (
            SELECT id FROM medical_encounters
            WHERE visit_id = NEW.visit_id AND room_id IS NOT NULL
                AND status IN ('completed', 'left_during_care')
                AND resolution_revision IS NOT NULL
            ORDER BY (status = 'completed') DESC, resolution_revision DESC
            LIMIT 1
        )
        OR EXISTS (
            SELECT 1 FROM medical_encounters WHERE visit_id = NEW.visit_id
              AND (room_id IS NULL OR status NOT IN ('completed', 'skipped', 'left_during_care'))
        )
        OR EXISTS (
            SELECT 1 FROM prescriptions p JOIN medical_encounters e ON e.id = p.encounter_id
            WHERE e.visit_id = NEW.visit_id AND p.status = 'draft'
        )
        OR EXISTS (
            SELECT 1 FROM ancillary_orders o JOIN ancillary_result_drafts d ON d.order_id = o.id
            WHERE o.visit_id = NEW.visit_id AND d.expected_revision > 0
        )
        OR EXISTS (
            SELECT 1 FROM ancillary_orders o WHERE o.visit_id = NEW.visit_id
              AND (o.status IN ('ordered', 'in_progress') OR (
                  o.status = 'completed' AND NOT EXISTS (
                      SELECT 1 FROM ancillary_result_revisions r WHERE r.order_id = o.id
                  ) AND NOT EXISTS (
                      SELECT 1 FROM lab_orders lab
                      JOIN lab_order_items item ON item.lab_order_id = lab.id
                      JOIN lab_results result ON result.lab_order_item_id = item.id
                      WHERE lab.ancillary_order_id = o.id AND result.status = 'verified'
                  )
              ))
        ) THEN
        RAISE EXCEPTION 'Visit finalization requires the responsible physician and resolved evidence'
            USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;
