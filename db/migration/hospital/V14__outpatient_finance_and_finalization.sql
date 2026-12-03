CREATE TABLE outpatient_money_movements (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    visit_id uuid NOT NULL REFERENCES outpatient_visits(id),
    kind text NOT NULL CHECK (kind IN ('examination_payment', 'ancillary_deposit',
        'ancillary_top_up', 'settlement_collection', 'settlement_refund', 'reversal')),
    amount_vnd bigint NOT NULL CHECK (amount_vnd > 0 OR (amount_vnd = 0 AND kind IN ('examination_payment', 'reversal'))),
    reverses_id uuid UNIQUE,
    actor_user_id uuid NOT NULL,
    request_key text NOT NULL CHECK (length(request_key) BETWEEN 1 AND 128),
    reason text CHECK (btrim(reason) <> ''),
    posted_at timestamptz NOT NULL DEFAULT clock_timestamp() CHECK (isfinite(posted_at)),
    UNIQUE (id, visit_id),
    UNIQUE (actor_user_id, request_key),
    FOREIGN KEY (reverses_id, visit_id) REFERENCES outpatient_money_movements(id, visit_id),
    CHECK ((kind = 'reversal') = (reverses_id IS NOT NULL)),
    CHECK (reverses_id IS DISTINCT FROM id),
    CHECK (kind <> 'reversal' OR reason IS NOT NULL)
);
CREATE INDEX ix_outpatient_money_visit ON outpatient_money_movements(visit_id, kind, posted_at);

CREATE TABLE ancillary_authorizations (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    visit_id uuid NOT NULL REFERENCES outpatient_visits(id),
    cashier_user_id uuid NOT NULL,
    request_key text NOT NULL CHECK (length(request_key) BETWEEN 1 AND 128),
    decision text NOT NULL CHECK (decision IN ('funded', 'existing_balance', 'no_patient_due')),
    assessed_deposit_vnd bigint NOT NULL CHECK (assessed_deposit_vnd >= 0),
    funding_movement_id uuid UNIQUE,
    authorized_at timestamptz NOT NULL DEFAULT clock_timestamp() CHECK (isfinite(authorized_at)),
    UNIQUE (id, visit_id),
    UNIQUE (cashier_user_id, request_key),
    FOREIGN KEY (funding_movement_id, visit_id) REFERENCES outpatient_money_movements(id, visit_id),
    CHECK ((decision = 'funded') = (funding_movement_id IS NOT NULL)),
    CHECK ((decision = 'no_patient_due') = (assessed_deposit_vnd = 0))
);

CREATE TABLE ancillary_authorization_orders (
    order_id uuid PRIMARY KEY,
    authorization_id uuid NOT NULL,
    visit_id uuid NOT NULL,
    FOREIGN KEY (order_id, visit_id) REFERENCES ancillary_orders(id, visit_id),
    FOREIGN KEY (authorization_id, visit_id) REFERENCES ancillary_authorizations(id, visit_id)
);
CREATE INDEX ix_ancillary_authorization_coverage
    ON ancillary_authorization_orders(authorization_id);

CREATE TABLE outpatient_charges (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    visit_id uuid NOT NULL REFERENCES outpatient_visits(id),
    examination_encounter_id uuid,
    ancillary_order_id uuid,
    patient_pay_vnd bigint NOT NULL CHECK (patient_pay_vnd >= 0),
    bhyt_covered_vnd bigint NOT NULL CHECK (bhyt_covered_vnd >= 0),
    reverses_id uuid UNIQUE,
    actor_user_id uuid NOT NULL,
    request_key text NOT NULL CHECK (length(request_key) BETWEEN 1 AND 128),
    reason text CHECK (btrim(reason) <> ''),
    posted_at timestamptz NOT NULL DEFAULT clock_timestamp() CHECK (isfinite(posted_at)),
    UNIQUE (id, visit_id),
    UNIQUE (actor_user_id, request_key),
    FOREIGN KEY (examination_encounter_id, visit_id) REFERENCES medical_encounters(id, visit_id),
    FOREIGN KEY (ancillary_order_id, visit_id) REFERENCES ancillary_orders(id, visit_id),
    FOREIGN KEY (reverses_id, visit_id) REFERENCES outpatient_charges(id, visit_id),
    CHECK (num_nonnulls(examination_encounter_id, ancillary_order_id) = 1),
    CHECK (reverses_id IS DISTINCT FROM id),
    CHECK (reverses_id IS NULL OR reason IS NOT NULL)
);
CREATE INDEX ix_outpatient_charges_visit ON outpatient_charges(visit_id, posted_at);
CREATE INDEX ix_outpatient_charge_exam ON outpatient_charges(examination_encounter_id);
CREATE INDEX ix_outpatient_charge_ancillary ON outpatient_charges(ancillary_order_id);

CREATE VIEW active_outpatient_charges AS
SELECT charge.* FROM outpatient_charges charge
WHERE charge.reverses_id IS NULL AND NOT EXISTS (
    SELECT 1 FROM outpatient_charges reversal WHERE reversal.reverses_id = charge.id
);

CREATE VIEW active_outpatient_money_movements AS
SELECT movement.* FROM outpatient_money_movements movement
WHERE movement.kind <> 'reversal' AND NOT EXISTS (
    SELECT 1 FROM outpatient_money_movements reversal WHERE reversal.reverses_id = movement.id
);

CREATE TABLE outpatient_settlements (
    visit_id uuid PRIMARY KEY REFERENCES outpatient_finalizations(visit_id),
    patient_due_vnd bigint NOT NULL CHECK (patient_due_vnd >= 0),
    bhyt_covered_vnd bigint NOT NULL CHECK (bhyt_covered_vnd >= 0),
    previously_paid_vnd bigint NOT NULL CHECK (previously_paid_vnd >= 0),
    balancing_movement_id uuid UNIQUE,
    cashier_user_id uuid NOT NULL,
    settled_at timestamptz NOT NULL DEFAULT clock_timestamp() CHECK (isfinite(settled_at)),
    FOREIGN KEY (balancing_movement_id, visit_id) REFERENCES outpatient_money_movements(id, visit_id),
    CHECK ((patient_due_vnd = previously_paid_vnd) = (balancing_movement_id IS NULL))
);

CREATE FUNCTION guard_outpatient_finance(target_visit uuid) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
    PERFORM lock_managed_visit(target_visit);
    IF EXISTS (SELECT 1 FROM outpatient_settlements WHERE visit_id = target_visit) THEN
        RAISE EXCEPTION 'Outpatient settlement is already posted' USING ERRCODE = '23514';
    END IF;
END;
$$;

CREATE FUNCTION guard_outpatient_money_movement() RETURNS trigger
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
        IF NOT EXISTS (SELECT 1 FROM outpatient_finalizations WHERE visit_id = NEW.visit_id)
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
CREATE TRIGGER guard_outpatient_money_movement BEFORE INSERT ON outpatient_money_movements
    FOR EACH ROW EXECUTE FUNCTION guard_outpatient_money_movement();

CREATE FUNCTION guard_room_payment() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    target_visit uuid;
    quoted_total numeric;
BEGIN
    IF TG_TABLE_NAME = 'medical_encounters' THEN
        IF NEW.room_id IS NOT NULL THEN
            PERFORM require_open_outpatient_visit(NEW.visit_id);
            IF EXISTS (
                SELECT 1 FROM outpatient_money_movements
                WHERE visit_id = NEW.visit_id AND kind = 'examination_payment'
            ) THEN
                RAISE EXCEPTION 'Room registration closes when examination payment is posted'
                    USING ERRCODE = '23514';
            END IF;
        END IF;
    ELSIF NEW.encounter_id IS NOT NULL THEN
        target_visit := NEW.visit_id;
        PERFORM require_open_outpatient_visit(target_visit);
        SELECT sum(examination_price_vnd) INTO quoted_total FROM medical_encounters
        WHERE visit_id = target_visit AND room_id IS NOT NULL;
        IF quoted_total IS NULL OR NOT EXISTS (
            SELECT 1 FROM active_outpatient_money_movements
            WHERE visit_id = target_visit AND kind = 'examination_payment'
        ) THEN
            RAISE EXCEPTION 'Room tickets require a recorded examination payment'
                USING ERRCODE = '23514';
        END IF;
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER require_room_registration_before_payment BEFORE INSERT ON medical_encounters
    FOR EACH ROW EXECUTE FUNCTION guard_room_payment();
CREATE TRIGGER require_room_payment BEFORE INSERT ON outpatient_tickets
    FOR EACH ROW EXECUTE FUNCTION guard_room_payment();

CREATE FUNCTION guard_ancillary_authorization() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    category text;
    available_deposit numeric;
BEGIN
    PERFORM guard_outpatient_finance(NEW.visit_id);
    SELECT payment_category INTO category FROM outpatient_visits WHERE id = NEW.visit_id;
    IF NEW.decision = 'no_patient_due' AND category <> 'bhyt' THEN
        RAISE EXCEPTION 'Zero-patient-due authorization requires BHYT' USING ERRCODE = '23514';
    END IF;

    SELECT coalesce(sum(amount_vnd), 0) INTO available_deposit
    FROM active_outpatient_money_movements
    WHERE visit_id = NEW.visit_id AND kind IN ('ancillary_deposit', 'ancillary_top_up');

    IF NEW.assessed_deposit_vnd > available_deposit OR (
        NEW.funding_movement_id IS NOT NULL AND NOT EXISTS (
            SELECT 1 FROM active_outpatient_money_movements
            WHERE id = NEW.funding_movement_id AND visit_id = NEW.visit_id
              AND kind IN ('ancillary_deposit', 'ancillary_top_up')
        )
    ) THEN
        RAISE EXCEPTION 'Authorization requires the assessed deposit balance'
            USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER guard_ancillary_authorization BEFORE INSERT ON ancillary_authorizations
    FOR EACH ROW EXECUTE FUNCTION guard_ancillary_authorization();

CREATE FUNCTION guard_ancillary_coverage() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    PERFORM guard_outpatient_finance(NEW.visit_id);
    IF NOT EXISTS (
        SELECT 1 FROM ancillary_orders WHERE id = NEW.order_id
            AND visit_id = NEW.visit_id AND status = 'ordered'
    ) THEN
        RAISE EXCEPTION 'Cashier coverage requires an ordered ancillary service'
            USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER guard_ancillary_coverage BEFORE INSERT ON ancillary_authorization_orders
    FOR EACH ROW EXECUTE FUNCTION guard_ancillary_coverage();

CREATE FUNCTION guard_ancillary_work() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'INSERT' THEN
        PERFORM require_open_outpatient_visit(NEW.visit_id);
        IF NEW.status <> 'ordered' OR NOT EXISTS (
            SELECT 1 FROM medical_encounters room
            WHERE room.id = NEW.ordering_encounter_id AND room.visit_id = NEW.visit_id
              AND room.room_id IS NOT NULL AND room.doctor_id = NEW.ordering_doctor_id
              AND room.status = 'in_progress'
        ) THEN
            RAISE EXCEPTION 'Ancillary orders require an active assigned ordering room'
                USING ERRCODE = '23514';
        END IF;
    ELSE
        PERFORM guard_outpatient_finance(NEW.visit_id);
        IF (to_jsonb(NEW) - ARRAY['status', 'performer_user_id', 'resolved_at', 'cancellation_reason'])
                IS DISTINCT FROM
           (to_jsonb(OLD) - ARRAY['status', 'performer_user_id', 'resolved_at', 'cancellation_reason'])
           OR (OLD.performer_user_id IS NOT NULL
               AND NEW.performer_user_id IS DISTINCT FROM OLD.performer_user_id)
           OR NOT (CASE OLD.status
               WHEN 'ordered' THEN NEW.status IN ('in_progress', 'cancelled')
               WHEN 'in_progress' THEN NEW.status IN ('completed', 'cancelled')
               ELSE false
           END) THEN
            RAISE EXCEPTION 'Invalid ancillary transition or identity change'
                USING ERRCODE = '23514';
        END IF;
    END IF;

    IF NEW.status IN ('in_progress', 'completed') AND NOT EXISTS (
        SELECT 1 FROM ancillary_authorization_orders covered WHERE covered.order_id = NEW.id
    ) THEN
        RAISE EXCEPTION 'Ancillary work requires cashier authorization' USING ERRCODE = '23514';
    END IF;
    IF NEW.status = 'completed' AND NOT EXISTS (
        SELECT 1 FROM ancillary_result_revisions WHERE order_id = NEW.id
    ) AND NOT EXISTS (
        SELECT 1 FROM lab_orders laboratory
        JOIN lab_order_items item ON item.lab_order_id = laboratory.id
        JOIN lab_results result ON result.lab_order_item_id = item.id
        WHERE laboratory.ancillary_order_id = NEW.id AND result.status = 'verified'
    ) THEN
        RAISE EXCEPTION 'Completing ancillary work requires a verified result'
            USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER guard_ancillary_work BEFORE INSERT OR UPDATE ON ancillary_orders
    FOR EACH ROW EXECUTE FUNCTION guard_ancillary_work();

CREATE FUNCTION guard_outpatient_charge() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    category text;
    price bigint;
    original outpatient_charges;
BEGIN
    PERFORM guard_outpatient_finance(NEW.visit_id);
    SELECT payment_category INTO category FROM outpatient_visits WHERE id = NEW.visit_id;
    IF category = 'service' AND NEW.bhyt_covered_vnd <> 0 THEN
        RAISE EXCEPTION 'Service visits cannot post a BHYT-covered charge' USING ERRCODE = '23514';
    END IF;

    IF NEW.reverses_id IS NOT NULL THEN
        SELECT * INTO original FROM outpatient_charges WHERE id = NEW.reverses_id;
        IF original.id IS NULL OR original.reverses_id IS NOT NULL
           OR ROW(NEW.examination_encounter_id, NEW.ancillary_order_id,
                  NEW.patient_pay_vnd, NEW.bhyt_covered_vnd) IS DISTINCT FROM
              ROW(original.examination_encounter_id, original.ancillary_order_id,
                  original.patient_pay_vnd, original.bhyt_covered_vnd) THEN
            RAISE EXCEPTION 'Charge reversal must match its original charge' USING ERRCODE = '23514';
        END IF;
        RETURN NEW;
    END IF;

    IF NEW.examination_encounter_id IS NOT NULL THEN
        SELECT examination_price_vnd INTO price FROM medical_encounters
        WHERE id = NEW.examination_encounter_id AND visit_id = NEW.visit_id
          AND status = 'completed';
        IF price IS NULL OR NEW.patient_pay_vnd::numeric + NEW.bhyt_covered_vnd <> price THEN
            RAISE EXCEPTION 'Examination charge requires completed room care and the applied price'
                USING ERRCODE = '23514';
        END IF;
    ELSIF NOT EXISTS (
        SELECT 1 FROM ancillary_orders WHERE id = NEW.ancillary_order_id
            AND visit_id = NEW.visit_id AND status = 'completed'
    ) THEN
        RAISE EXCEPTION 'Ancillary charges require completed work' USING ERRCODE = '23514';
    END IF;
    IF EXISTS (
        SELECT 1 FROM active_outpatient_charges
        WHERE examination_encounter_id = NEW.examination_encounter_id
           OR ancillary_order_id = NEW.ancillary_order_id
    ) THEN
        RAISE EXCEPTION 'Each charge source may have only one active charge' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER guard_outpatient_charge BEFORE INSERT ON outpatient_charges
    FOR EACH ROW EXECUTE FUNCTION guard_outpatient_charge();

CREATE FUNCTION guard_outpatient_finalization() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    closing_room medical_encounters;
BEGIN
    PERFORM require_open_outpatient_visit(NEW.visit_id);
    SELECT * INTO closing_room FROM medical_encounters
    WHERE id = NEW.closing_encounter_id AND visit_id = NEW.visit_id;
    IF closing_room.room_id IS NULL OR closing_room.status NOT IN ('completed', 'skipped')
        OR closing_room.resolved_by_user_id <> NEW.finalized_by_user_id
        OR NEW.finalized_at < closing_room.resolved_at
        OR EXISTS (
            SELECT 1 FROM medical_encounters WHERE visit_id = NEW.visit_id
              AND (status NOT IN ('completed', 'skipped')
                OR resolution_revision > closing_room.resolution_revision)
        )
        OR EXISTS (
            SELECT 1 FROM ancillary_orders WHERE visit_id = NEW.visit_id
              AND is_required AND status IN ('ordered', 'in_progress')
        )
        OR NOT EXISTS (
            SELECT 1 FROM medical_encounters WHERE id = NEW.conclusion_encounter_id
              AND visit_id = NEW.visit_id AND status IN ('completed', 'skipped')
              AND clinical_conclusion = NEW.conclusion
        ) THEN
        RAISE EXCEPTION 'Visit finalization requires the last resolved room and completed evidence'
            USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER guard_outpatient_finalization BEFORE INSERT ON outpatient_finalizations
    FOR EACH ROW EXECUTE FUNCTION guard_outpatient_finalization();

CREATE FUNCTION guard_outpatient_settlement() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    patient_due numeric;
    covered numeric;
    paid numeric;
    difference numeric;
    movement outpatient_money_movements;
BEGIN
    PERFORM guard_outpatient_finance(NEW.visit_id);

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
CREATE TRIGGER guard_outpatient_settlement BEFORE INSERT ON outpatient_settlements
    FOR EACH ROW EXECUTE FUNCTION guard_outpatient_settlement();

DO $$
DECLARE
    table_name text;
BEGIN
    FOREACH table_name IN ARRAY ARRAY['outpatient_money_movements', 'outpatient_charges',
        'outpatient_settlements', 'ancillary_authorizations', 'ancillary_authorization_orders']
    LOOP
        EXECUTE format('CREATE TRIGGER reject_posted_mutation BEFORE UPDATE OR DELETE ON %I
            FOR EACH ROW EXECUTE FUNCTION reject_record_mutation()', table_name);
    END LOOP;
END;
$$;

