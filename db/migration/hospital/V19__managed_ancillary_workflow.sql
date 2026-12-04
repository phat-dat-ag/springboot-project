ALTER TABLE ancillary_services
    ADD COLUMN price_vnd bigint CHECK (price_vnd > 0),
    ADD COLUMN estimated_bhyt_patient_pay_vnd bigint
        CHECK (estimated_bhyt_patient_pay_vnd >= 0 AND estimated_bhyt_patient_pay_vnd <= price_vnd),
    ADD CHECK (estimated_bhyt_patient_pay_vnd IS NULL OR price_vnd IS NOT NULL);

ALTER TABLE ancillary_orders
    ADD COLUMN order_request_key text
        CHECK (order_request_key ~ '^[A-Za-z0-9._~-]{1,128}$'),
    ADD COLUMN clinical_request text CHECK (length(btrim(clinical_request)) BETWEEN 1 AND 2000),
    ADD COLUMN price_vnd bigint CHECK (price_vnd > 0),
    ADD COLUMN estimated_patient_pay_vnd bigint
        CHECK (estimated_patient_pay_vnd >= 0 AND estimated_patient_pay_vnd <= price_vnd),
    ADD CHECK (num_nonnulls(order_request_key, clinical_request, price_vnd) IN (0, 3)),
    ADD CHECK (estimated_patient_pay_vnd IS NULL OR price_vnd IS NOT NULL);
CREATE UNIQUE INDEX uq_ancillary_order_request ON ancillary_orders(ordered_by_user_id, order_request_key)
    WHERE order_request_key IS NOT NULL;
CREATE INDEX ix_ancillary_order_room ON ancillary_orders(ordering_encounter_id, ordered_at, id);
CREATE INDEX ix_ancillary_worklist ON ancillary_orders(service_id, id);

ALTER TABLE ancillary_authorizations
    ADD COLUMN request_digest text CHECK (request_digest ~ '^[0-9a-f]{64}$');
ALTER TABLE ancillary_authorization_orders
    ADD COLUMN patient_pay_vnd bigint CHECK (patient_pay_vnd >= 0),
    ADD COLUMN coverage_reference text CHECK (length(btrim(coverage_reference)) BETWEEN 1 AND 128);

CREATE TABLE ancillary_staff_assignments (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    service_id uuid NOT NULL REFERENCES ancillary_services(id),
    staff_user_id uuid NOT NULL,
    can_verify boolean NOT NULL DEFAULT false,
    assigned_by_user_id uuid NOT NULL,
    assigned_at timestamptz NOT NULL DEFAULT clock_timestamp() CHECK (isfinite(assigned_at)),
    ended_by_user_id uuid,
    ended_at timestamptz CHECK (isfinite(ended_at) AND ended_at >= assigned_at),
    CHECK (num_nonnulls(ended_by_user_id, ended_at) IN (0, 2))
);
CREATE UNIQUE INDEX uq_ancillary_active_staff ON ancillary_staff_assignments(service_id, staff_user_id)
    WHERE ended_at IS NULL;
CREATE TRIGGER guard_ancillary_staff_assignment BEFORE INSERT OR UPDATE ON ancillary_staff_assignments
    FOR EACH ROW EXECUTE FUNCTION guard_outpatient_cashier_assignment();
CREATE TRIGGER reject_ancillary_staff_delete BEFORE DELETE ON ancillary_staff_assignments
    FOR EACH ROW EXECUTE FUNCTION reject_record_mutation();

CREATE TABLE ancillary_performances (
    order_id uuid PRIMARY KEY,
    visit_id uuid NOT NULL,
    performer_user_id uuid NOT NULL,
    performed_at timestamptz NOT NULL DEFAULT clock_timestamp() CHECK (isfinite(performed_at)),
    FOREIGN KEY (order_id, visit_id) REFERENCES ancillary_orders(id, visit_id)
);

CREATE TABLE ancillary_result_drafts (
    order_id uuid PRIMARY KEY REFERENCES ancillary_orders(id),
    draft_id uuid NOT NULL UNIQUE,
    expected_revision integer NOT NULL CHECK (expected_revision >= 0),
    reported_by_user_id uuid NOT NULL,
    reported_at timestamptz NOT NULL DEFAULT clock_timestamp() CHECK (isfinite(reported_at)),
    numeric_value numeric(20, 6),
    text_value text CHECK (length(btrim(text_value)) BETWEEN 1 AND 4000),
    unit text CHECK (length(btrim(unit)) BETWEEN 1 AND 40),
    attachment_id uuid REFERENCES medical_attachments(id),
    correction_reason text CHECK (length(btrim(correction_reason)) BETWEEN 1 AND 500),
    CHECK (num_nonnulls(numeric_value, text_value) = 1),
    CHECK ((numeric_value IS NOT NULL) = (unit IS NOT NULL)),
    CHECK ((expected_revision > 0) = (correction_reason IS NOT NULL))
);
ALTER TABLE ancillary_result_revisions
    ADD COLUMN reported_at timestamptz CHECK (
        isfinite(reported_at) AND reported_at BETWEEN observed_at AND verified_at
    );

CREATE FUNCTION guard_ancillary_approved_amount() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    work ancillary_orders;
    category text;
BEGIN
    SELECT * INTO work FROM ancillary_orders WHERE id = NEW.order_id;
    IF work.order_request_key IS NOT NULL THEN
        SELECT payment_category INTO category FROM outpatient_visits WHERE id = NEW.visit_id;
        IF NEW.patient_pay_vnd IS NULL OR NEW.patient_pay_vnd > work.price_vnd
           OR (category = 'service' AND (
               NEW.patient_pay_vnd <> work.price_vnd OR NEW.coverage_reference IS NOT NULL))
           OR (category = 'bhyt' AND NEW.coverage_reference IS NULL)
        THEN
            RAISE EXCEPTION 'An approved order requires a confirmed patient amount and basis'
                USING ERRCODE = '23514';
        END IF;
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER guard_ancillary_approved_amount BEFORE INSERT ON ancillary_authorization_orders
    FOR EACH ROW EXECUTE FUNCTION guard_ancillary_approved_amount();

CREATE FUNCTION guard_ancillary_performance() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    PERFORM guard_outpatient_finance(NEW.visit_id);
    IF NOT EXISTS (
        SELECT 1 FROM ancillary_orders work
        JOIN ancillary_authorization_orders coverage ON coverage.order_id = work.id
        WHERE work.id = NEW.order_id AND work.visit_id = NEW.visit_id
          AND work.status = 'in_progress' AND work.performer_user_id = NEW.performer_user_id
          AND coverage.patient_pay_vnd IS NOT NULL
    ) THEN
        RAISE EXCEPTION 'Performance requires active authorized work and its performer'
            USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER guard_ancillary_performance BEFORE INSERT ON ancillary_performances
    FOR EACH ROW EXECUTE FUNCTION guard_ancillary_performance();

CREATE FUNCTION guard_ancillary_performed_work() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.order_request_key IS NOT NULL AND (
        (NEW.status = 'cancelled' AND EXISTS (
            SELECT 1 FROM ancillary_performances WHERE order_id = NEW.id
        )) OR (NEW.status = 'completed' AND NOT EXISTS (
            SELECT 1 FROM ancillary_performances WHERE order_id = NEW.id
        ))
    ) THEN
        RAISE EXCEPTION 'Preserve performed work and its posted charge'
            USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER guard_ancillary_performed_work BEFORE UPDATE OF status ON ancillary_orders
    FOR EACH ROW EXECUTE FUNCTION guard_ancillary_performed_work();

CREATE TRIGGER reject_ancillary_performance_mutation BEFORE UPDATE OR DELETE ON ancillary_performances
    FOR EACH ROW EXECUTE FUNCTION reject_record_mutation();

DO $$
DECLARE
    table_name text;
BEGIN
    FOREACH table_name IN ARRAY ARRAY['ancillary_staff_assignments', 'ancillary_performances',
        'ancillary_result_drafts']
    LOOP
        EXECUTE format('CREATE TRIGGER reject_truncate BEFORE TRUNCATE ON %I
            FOR EACH STATEMENT EXECUTE FUNCTION reject_record_mutation()', table_name);
    END LOOP;
END;
$$;

CREATE OR REPLACE FUNCTION guard_outpatient_charge() RETURNS trigger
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
    ELSIF EXISTS (
        SELECT 1 FROM ancillary_orders
        WHERE id = NEW.ancillary_order_id AND order_request_key IS NOT NULL
    ) THEN
        IF NOT EXISTS (
            SELECT 1 FROM ancillary_performances p
            JOIN ancillary_authorization_orders coverage ON coverage.order_id = p.order_id
            JOIN ancillary_orders work ON work.id = p.order_id
            WHERE p.order_id = NEW.ancillary_order_id AND p.visit_id = NEW.visit_id
              AND NEW.patient_pay_vnd = coverage.patient_pay_vnd
              AND NEW.patient_pay_vnd::numeric + NEW.bhyt_covered_vnd = work.price_vnd
        ) THEN
            RAISE EXCEPTION 'The charge must match performed work and its approved patient amount'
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
