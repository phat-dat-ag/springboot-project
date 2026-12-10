CREATE TABLE outpatient_administrative_closures (
    visit_id uuid PRIMARY KEY REFERENCES outpatient_visits(id),
    cashier_user_id uuid NOT NULL,
    reason text NOT NULL CHECK (length(btrim(reason)) BETWEEN 1 AND 500),
    closed_at timestamptz NOT NULL DEFAULT clock_timestamp() CHECK (isfinite(closed_at))
);

CREATE TRIGGER protect_administrative_closure BEFORE UPDATE OR DELETE
    ON outpatient_administrative_closures FOR EACH ROW EXECUTE FUNCTION reject_record_mutation();
CREATE TRIGGER reject_truncate BEFORE TRUNCATE ON outpatient_administrative_closures
    FOR EACH STATEMENT EXECUTE FUNCTION reject_record_mutation();

CREATE OR REPLACE FUNCTION require_open_outpatient_visit(target_visit uuid) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
    PERFORM lock_managed_visit(target_visit);
    IF EXISTS (SELECT 1 FROM outpatient_finalizations WHERE visit_id = target_visit) THEN
        RAISE EXCEPTION 'The outpatient visit is clinically finalized' USING ERRCODE = '23514';
    END IF;
    IF EXISTS (SELECT 1 FROM outpatient_administrative_closures WHERE visit_id = target_visit) THEN
        RAISE EXCEPTION 'The outpatient visit is administratively closed' USING ERRCODE = '23514';
    END IF;
END;
$$;

CREATE FUNCTION guard_outpatient_administrative_closure() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    PERFORM require_open_outpatient_visit(NEW.visit_id);
    IF NOT EXISTS (SELECT 1 FROM medical_encounters WHERE visit_id = NEW.visit_id AND room_id IS NOT NULL)
        OR EXISTS (
            SELECT 1 FROM medical_encounters WHERE visit_id = NEW.visit_id
                AND (room_id IS NULL OR status <> 'skipped' OR started_at IS NOT NULL)
        ) OR EXISTS (SELECT 1 FROM ancillary_orders WHERE visit_id = NEW.visit_id)
    THEN
        RAISE EXCEPTION 'Administrative closure requires every room skipped before care'
            USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER guard_outpatient_administrative_closure BEFORE INSERT
    ON outpatient_administrative_closures
    FOR EACH ROW EXECUTE FUNCTION guard_outpatient_administrative_closure();

CREATE VIEW outpatient_settlement_allocations AS
SELECT item.visit_id, item.encounter_id, room.room_id, item.movement_id,
       room.status, room.started_at, room.examination_price_vnd AS collected_vnd,
       CASE WHEN room.status = 'skipped' AND room.started_at IS NULL
            THEN room.examination_price_vnd ELSE 0 END AS refundable_vnd
FROM outpatient_examination_payment_items item
JOIN medical_encounters room ON room.id = item.encounter_id
JOIN active_outpatient_money_movements movement ON movement.id = item.movement_id
    AND movement.kind = 'examination_payment';

CREATE VIEW outpatient_settlement_balances AS
SELECT visit.id AS visit_id, money.exam_vnd, money.deposits_vnd, rooms.allocated_vnd,
       rooms.refund_vnd, rooms.allocation_count, money.exam_count,
       charges.patient_vnd AS ancillary_vnd, charges.covered_vnd AS bhyt_covered_vnd,
       charges.patient_vnd - money.deposits_vnd - rooms.refund_vnd AS balance_vnd,
       money.exam_vnd - rooms.refund_vnd + charges.patient_vnd AS patient_due_vnd,
       money.exam_vnd + money.deposits_vnd AS previously_paid_vnd
FROM outpatient_visits visit
CROSS JOIN LATERAL (
    SELECT coalesce(sum(amount_vnd) FILTER (WHERE kind = 'examination_payment'), 0) AS exam_vnd,
           count(*) FILTER (WHERE kind = 'examination_payment') AS exam_count,
           coalesce(sum(amount_vnd) FILTER (
               WHERE kind IN ('ancillary_deposit', 'ancillary_top_up')), 0) AS deposits_vnd
    FROM active_outpatient_money_movements WHERE visit_id = visit.id
) money
CROSS JOIN LATERAL (
    SELECT coalesce(sum(collected_vnd), 0) AS allocated_vnd,
           coalesce(sum(refundable_vnd), 0) AS refund_vnd,
           count(*) AS allocation_count
    FROM outpatient_settlement_allocations WHERE visit_id = visit.id
) rooms
CROSS JOIN LATERAL (
    SELECT coalesce(sum(patient_pay_vnd), 0) AS patient_vnd,
           coalesce(sum(bhyt_covered_vnd), 0) AS covered_vnd
    FROM active_outpatient_charges WHERE visit_id = visit.id AND ancillary_order_id IS NOT NULL
) charges
WHERE visit.payment_category IS NOT NULL;

ALTER TABLE outpatient_settlements
    DROP CONSTRAINT outpatient_settlements_visit_id_fkey,
    ADD FOREIGN KEY (visit_id) REFERENCES outpatient_visits(id),
    ADD COLUMN request_id uuid,
    ADD COLUMN review_token text CHECK (review_token ~ '^[0-9a-f]{64}$'),
    ADD COLUMN breakdown jsonb CHECK (jsonb_typeof(breakdown) = 'object'),
    ADD CHECK (num_nonnulls(request_id, review_token, breakdown) IN (0, 3));

CREATE FUNCTION outpatient_settlement_work_pending(target_visit uuid) RETURNS boolean
LANGUAGE sql STABLE AS $$
    SELECT EXISTS (
        SELECT 1 FROM ancillary_orders work WHERE work.visit_id = target_visit
          AND (work.status IN ('ordered', 'in_progress') OR (work.status = 'completed'
            AND NOT EXISTS (
                SELECT 1 FROM active_outpatient_charges WHERE ancillary_order_id = work.id
            )))
    );
$$;

CREATE FUNCTION guard_outpatient_cashier_settlement() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    totals outpatient_settlement_balances;
    movement outpatient_money_movements;
BEGIN
    PERFORM guard_outpatient_finance(NEW.visit_id);
    IF NOT EXISTS (
        SELECT 1 FROM outpatient_finalizations WHERE visit_id = NEW.visit_id
        UNION ALL
        SELECT 1 FROM outpatient_administrative_closures
        WHERE visit_id = NEW.visit_id AND cashier_user_id = NEW.cashier_user_id
    ) OR outpatient_settlement_work_pending(NEW.visit_id) THEN
        RAISE EXCEPTION 'Settlement requires closure and resolved ancillary work'
            USING ERRCODE = '23514';
    END IF;

    SELECT * INTO totals FROM outpatient_settlement_balances WHERE visit_id = NEW.visit_id;
    SELECT * INTO movement FROM active_outpatient_money_movements
    WHERE visit_id = NEW.visit_id AND kind IN ('settlement_collection', 'settlement_refund');

    IF totals.exam_count <> 1 OR totals.exam_vnd <> totals.allocated_vnd
        OR totals.allocation_count <> (
            SELECT count(*) FROM medical_encounters WHERE visit_id = NEW.visit_id AND room_id IS NOT NULL
        )
        OR ROW(NEW.patient_due_vnd, NEW.bhyt_covered_vnd, NEW.previously_paid_vnd)
            IS DISTINCT FROM ROW(totals.patient_due_vnd, totals.bhyt_covered_vnd, totals.previously_paid_vnd)
        OR NEW.balancing_movement_id IS DISTINCT FROM movement.id
        OR (totals.balance_vnd <> 0 AND (
            movement.id IS NULL OR movement.amount_vnd <> abs(totals.balance_vnd)
            OR movement.actor_user_id <> NEW.cashier_user_id
            OR movement.kind <> CASE WHEN totals.balance_vnd > 0 THEN 'settlement_collection'
                                     ELSE 'settlement_refund' END
        ))
    THEN
        RAISE EXCEPTION 'Settlement does not reconcile with allocations, charges and money'
            USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER guard_outpatient_cashier_settlement BEFORE INSERT ON outpatient_settlements
    FOR EACH ROW WHEN (NEW.request_id IS NOT NULL)
    EXECUTE FUNCTION guard_outpatient_cashier_settlement();

DROP TRIGGER guard_outpatient_settlement ON outpatient_settlements;
CREATE TRIGGER guard_outpatient_settlement BEFORE INSERT ON outpatient_settlements
    FOR EACH ROW WHEN (NEW.request_id IS NULL) EXECUTE FUNCTION guard_outpatient_settlement();

ALTER TABLE outpatient_settlements ADD CONSTRAINT uq_outpatient_settlement_request
    UNIQUE (cashier_user_id, request_id);

ALTER TABLE outpatient_administrative_closures
    ADD FOREIGN KEY (visit_id) REFERENCES outpatient_settlements(visit_id)
        DEFERRABLE INITIALLY DEFERRED;

CREATE OR REPLACE FUNCTION guard_outpatient_money_movement() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    original outpatient_money_movements;
    quoted_total numeric;
BEGIN
    PERFORM guard_outpatient_finance(NEW.visit_id);
    IF NEW.kind = 'reversal' THEN
        SELECT * INTO original FROM outpatient_money_movements WHERE id = NEW.reverses_id;
        IF original.id IS NULL OR original.kind = 'reversal'
            OR original.amount_vnd <> NEW.amount_vnd
            OR EXISTS (
                SELECT 1 FROM ancillary_authorizations WHERE funding_movement_id = original.id
            ) OR (original.kind = 'examination_payment' AND EXISTS (
                SELECT 1 FROM outpatient_tickets WHERE visit_id = NEW.visit_id
                    AND encounter_id IS NOT NULL
            )) THEN
            RAISE EXCEPTION 'Money reversal must match an eligible original movement'
                USING ERRCODE = '23514';
        END IF;
    ELSIF NEW.kind = 'examination_payment' THEN
        SELECT sum(examination_price_vnd) INTO quoted_total FROM medical_encounters
        WHERE visit_id = NEW.visit_id AND room_id IS NOT NULL;
        IF NEW.amount_vnd IS DISTINCT FROM quoted_total OR EXISTS (
            SELECT 1 FROM active_outpatient_money_movements
            WHERE visit_id = NEW.visit_id AND kind = 'examination_payment'
        ) THEN
            RAISE EXCEPTION 'Examination payment must match the complete registration quote'
                USING ERRCODE = '23514';
        END IF;
    ELSIF NEW.kind IN ('settlement_collection', 'settlement_refund') THEN
        IF NOT EXISTS (
            SELECT 1 FROM outpatient_finalizations WHERE visit_id = NEW.visit_id
            UNION ALL
            SELECT 1 FROM outpatient_administrative_closures WHERE visit_id = NEW.visit_id
        )
            OR EXISTS (SELECT 1 FROM active_outpatient_money_movements
                       WHERE visit_id = NEW.visit_id
                         AND kind IN ('settlement_collection', 'settlement_refund')) THEN
            RAISE EXCEPTION 'A finalized visit can have one active settlement movement'
                USING ERRCODE = '23514';
        END IF;
    END IF;
    RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION guard_outpatient_settlement() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    patient_due numeric;
    covered numeric;
    paid numeric;
    difference numeric;
    movement outpatient_money_movements;
BEGIN
    PERFORM guard_outpatient_finance(NEW.visit_id);

    IF NOT EXISTS (SELECT 1 FROM outpatient_finalizations WHERE visit_id = NEW.visit_id) THEN
        RAISE EXCEPTION 'Legacy settlement requires clinical finalization' USING ERRCODE = '23514';
    END IF;

    IF EXISTS (
        SELECT 1 FROM medical_encounters room WHERE room.visit_id = NEW.visit_id
          AND room.status = 'completed' AND NOT EXISTS (
              SELECT 1 FROM active_outpatient_charges
              WHERE examination_encounter_id = room.id
          )
    ) OR EXISTS (
        SELECT 1 FROM ancillary_orders work WHERE work.visit_id = NEW.visit_id
          AND (work.status IN ('ordered', 'in_progress') OR (work.status = 'completed'
            AND NOT EXISTS (
                SELECT 1 FROM active_outpatient_charges WHERE ancillary_order_id = work.id
            )))
    ) THEN
        RAISE EXCEPTION 'Settlement requires all work and charges to be resolved'
            USING ERRCODE = '23514';
    END IF;

    SELECT coalesce(sum(patient_pay_vnd), 0), coalesce(sum(bhyt_covered_vnd), 0)
        INTO patient_due, covered FROM active_outpatient_charges WHERE visit_id = NEW.visit_id;
    SELECT coalesce(sum(amount_vnd), 0) INTO paid FROM active_outpatient_money_movements
    WHERE visit_id = NEW.visit_id AND kind IN ('examination_payment',
        'ancillary_deposit', 'ancillary_top_up');
    difference := patient_due - paid;

    SELECT * INTO movement FROM active_outpatient_money_movements
    WHERE visit_id = NEW.visit_id AND kind IN ('settlement_collection', 'settlement_refund');
    IF ROW(NEW.patient_due_vnd, NEW.bhyt_covered_vnd, NEW.previously_paid_vnd)
                IS DISTINCT FROM ROW(patient_due, covered, paid)
        OR NEW.balancing_movement_id IS DISTINCT FROM movement.id
        OR (difference <> 0 AND (movement.id IS NULL OR movement.amount_vnd <> abs(difference)
            OR movement.kind <> CASE WHEN difference > 0 THEN 'settlement_collection'
                                    ELSE 'settlement_refund' END)) THEN
        RAISE EXCEPTION 'Settlement does not reconcile with posted charges and money'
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
    IF closing_room.room_id IS NULL OR closing_room.status <> 'completed'
        OR NEW.request_id IS NULL OR NEW.conclusion_encounter_id <> closing_room.id
        OR NEW.finalized_by_doctor_id IS DISTINCT FROM closing_room.doctor_id
        OR NOT EXISTS (
            SELECT 1 FROM doctors WHERE id = NEW.finalized_by_doctor_id
              AND external_user_id = NEW.finalized_by_user_id AND deleted_at IS NULL
        )
        OR closing_room.resolution_revision IS NULL
        OR NEW.finalized_at < closing_room.resolved_at
        OR NOT EXISTS (
            SELECT 1 FROM medical_encounters WHERE visit_id = NEW.visit_id AND status = 'completed'
        )
        OR EXISTS (
            SELECT 1 FROM medical_encounters WHERE visit_id = NEW.visit_id
              AND (room_id IS NULL OR status NOT IN ('completed', 'skipped')
                OR (status = 'completed' AND resolution_revision > closing_room.resolution_revision))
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
