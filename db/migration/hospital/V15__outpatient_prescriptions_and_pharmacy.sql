-- Managed prescriptions reuse the historical header, signature, item and history tables.
ALTER TABLE prescriptions
    ADD COLUMN signed_by_user_id uuid,
    ADD CHECK (signed_by_user_id IS NULL OR signed_at IS NOT NULL);
ALTER TABLE prescription_items ADD UNIQUE (id, prescription_id, quantity);

CREATE TABLE pharmacy_sales (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    prescription_id uuid NOT NULL UNIQUE,
    encounter_id uuid NOT NULL,
    visit_id uuid NOT NULL REFERENCES outpatient_settlements(visit_id),
    actor_user_id uuid NOT NULL,
    request_key text NOT NULL CHECK (length(request_key) BETWEEN 1 AND 128),
    created_at timestamptz NOT NULL DEFAULT clock_timestamp() CHECK (isfinite(created_at)),
    completed_at timestamptz CHECK (isfinite(completed_at) AND completed_at >= created_at),
    paid_vnd bigint CHECK (paid_vnd >= 0),
    payment_reference text CHECK (btrim(payment_reference) <> ''),
    UNIQUE (id, prescription_id),
    UNIQUE (actor_user_id, request_key),
    FOREIGN KEY (prescription_id, encounter_id) REFERENCES prescriptions(id, encounter_id),
    FOREIGN KEY (encounter_id, visit_id) REFERENCES medical_encounters(id, visit_id),
    CHECK (num_nonnulls(completed_at, paid_vnd, payment_reference) IN (0, 3))
);

CREATE TABLE pharmacy_sale_items (
    sale_id uuid NOT NULL,
    prescription_id uuid NOT NULL,
    prescription_item_id uuid NOT NULL,
    quantity numeric(12,3) NOT NULL,
    unit_price_vnd bigint NOT NULL CHECK (unit_price_vnd >= 0),
    PRIMARY KEY (sale_id, prescription_item_id),
    FOREIGN KEY (sale_id, prescription_id) REFERENCES pharmacy_sales(id, prescription_id),
    FOREIGN KEY (prescription_item_id, prescription_id, quantity)
        REFERENCES prescription_items(id, prescription_id, quantity),
    CHECK (quantity > 0 AND quantity <> 'NaN'),
    CHECK (quantity * unit_price_vnd = trunc(quantity * unit_price_vnd))
);

CREATE INDEX ix_pharmacy_sales_visit ON pharmacy_sales(visit_id);

CREATE FUNCTION guard_outpatient_prescription() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    room medical_encounters;
    prior prescriptions;
BEGIN
    SELECT * INTO room FROM medical_encounters WHERE id = NEW.encounter_id;
    IF TG_OP = 'UPDATE' AND ROW(OLD.encounter_id, OLD.prescribing_doctor_id)
        IS DISTINCT FROM ROW(NEW.encounter_id, NEW.prescribing_doctor_id) THEN
        RAISE EXCEPTION 'Prescription clinical provenance is immutable' USING ERRCODE = '23514';
    END IF;
    IF room.room_id IS NULL THEN
        RETURN NEW;
    END IF;

    PERFORM lock_managed_visit(room.visit_id);
    IF TG_OP = 'INSERT' AND NEW.supersedes_prescription_id IS NOT NULL THEN
        SELECT * INTO prior FROM prescriptions WHERE id = NEW.supersedes_prescription_id;
        IF prior.id IS NULL OR prior.signed_at IS NULL OR prior.status <> 'superseded'
           OR prior.encounter_id <> NEW.encounter_id
           OR prior.prescribing_doctor_id <> NEW.prescribing_doctor_id
           OR NULLIF(btrim(NEW.reason), '') IS NULL THEN
            RAISE EXCEPTION 'Replacement must reference the physician-superseded prescription'
                USING ERRCODE = '23514';
        END IF;
    END IF;

    IF NEW.status = 'signed' AND (
        NEW.signed_by_user_id IS NULL OR NOT EXISTS (
            SELECT 1 FROM doctors WHERE id = NEW.prescribing_doctor_id
              AND external_user_id = NEW.signed_by_user_id
        ) OR NOT EXISTS (
            SELECT 1 FROM prescription_items WHERE prescription_id = NEW.id
        )
    ) THEN
        RAISE EXCEPTION 'Prescription signature requires the prescribing physician and items'
            USING ERRCODE = '23514';
    END IF;

    IF EXISTS (SELECT 1 FROM pharmacy_sales WHERE prescription_id = NEW.id
               AND completed_at IS NOT NULL) THEN
        RAISE EXCEPTION 'A sold prescription must retain its signed lifecycle state'
            USING ERRCODE = '23514';
    END IF;

    RETURN NEW;
END;
$$;
CREATE TRIGGER guard_outpatient_prescription BEFORE INSERT OR UPDATE ON prescriptions
    FOR EACH ROW EXECUTE FUNCTION guard_outpatient_prescription();

CREATE FUNCTION guard_pharmacy_sale() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    prescription_status text;
    total numeric;
BEGIN
    PERFORM lock_managed_visit(NEW.visit_id);
    SELECT status INTO prescription_status FROM prescriptions
    WHERE id = NEW.prescription_id FOR UPDATE;
    IF prescription_status IS DISTINCT FROM 'signed' THEN
        RAISE EXCEPTION 'Pharmacy requires a current signed prescription' USING ERRCODE = '23514';
    END IF;

    IF TG_OP = 'INSERT' THEN
        IF NEW.completed_at IS NOT NULL THEN
            RAISE EXCEPTION 'Enter the full sale before posting it' USING ERRCODE = '23514';
        END IF;
    ELSE
        IF OLD.completed_at IS NOT NULL OR NEW.completed_at IS NULL
            OR (to_jsonb(NEW) - ARRAY['completed_at', 'paid_vnd', 'payment_reference'])
                IS DISTINCT FROM
               (to_jsonb(OLD) - ARRAY['completed_at', 'paid_vnd', 'payment_reference']) THEN
            RAISE EXCEPTION 'Only an open sale may be posted' USING ERRCODE = '23514';
        END IF;

        SELECT sum(quantity * unit_price_vnd) INTO total
        FROM pharmacy_sale_items WHERE sale_id = NEW.id;
        IF total IS NULL OR NEW.paid_vnd IS DISTINCT FROM total OR EXISTS (
            SELECT 1 FROM prescription_items item
            WHERE item.prescription_id = NEW.prescription_id AND NOT EXISTS (
                SELECT 1 FROM pharmacy_sale_items sold
                WHERE sold.sale_id = NEW.id AND sold.prescription_item_id = item.id
            )
        ) THEN
            RAISE EXCEPTION 'Pharmacy payment requires the full prescription at recorded prices'
                USING ERRCODE = '23514';
        END IF;
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER guard_pharmacy_sale BEFORE INSERT OR UPDATE ON pharmacy_sales
    FOR EACH ROW EXECUTE FUNCTION guard_pharmacy_sale();

CREATE FUNCTION guard_pharmacy_sale_item() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    target_sale uuid := CASE WHEN TG_OP = 'DELETE' THEN OLD.sale_id ELSE NEW.sale_id END;
    sale pharmacy_sales;
BEGIN
    IF TG_OP = 'UPDATE' AND ROW(OLD.sale_id, OLD.prescription_item_id)
        IS DISTINCT FROM ROW(NEW.sale_id, NEW.prescription_item_id) THEN
        RAISE EXCEPTION 'Sale line identity is immutable' USING ERRCODE = '23514';
    END IF;
    SELECT * INTO sale FROM pharmacy_sales WHERE id = target_sale FOR UPDATE;
    -- Revise the sale row on line writes through the visit serialization token.
    PERFORM lock_managed_visit(sale.visit_id);
    IF sale.completed_at IS NOT NULL THEN
        RAISE EXCEPTION 'Posted pharmacy sale items are immutable' USING ERRCODE = '23514';
    END IF;
    IF TG_OP = 'DELETE' THEN
        RETURN OLD;
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER guard_pharmacy_sale_item BEFORE INSERT OR UPDATE OR DELETE ON pharmacy_sale_items
    FOR EACH ROW EXECUTE FUNCTION guard_pharmacy_sale_item();
CREATE TRIGGER protect_pharmacy_sale BEFORE DELETE ON pharmacy_sales
    FOR EACH ROW EXECUTE FUNCTION reject_record_mutation();

CREATE TABLE ancillary_order_events (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    order_id uuid NOT NULL REFERENCES ancillary_orders(id),
    status text NOT NULL CHECK (status IN ('ordered', 'in_progress', 'completed', 'cancelled')),
    actor_user_id uuid NOT NULL,
    occurred_at timestamptz NOT NULL DEFAULT clock_timestamp() CHECK (isfinite(occurred_at)),
    reason text CHECK (btrim(reason) <> ''),
    audit_id uuid UNIQUE REFERENCES clinical_audit_logs(id)
);
CREATE INDEX ix_ancillary_order_event_timeline ON ancillary_order_events(order_id, occurred_at, id);
CREATE TRIGGER protect_ancillary_order_events BEFORE UPDATE OR DELETE ON ancillary_order_events
    FOR EACH ROW EXECUTE FUNCTION reject_record_mutation();

DO $$
DECLARE
    table_name text;
BEGIN
    FOREACH table_name IN ARRAY ARRAY['outpatient_rooms', 'outpatient_visits', 'examination_rates',
        'outpatient_finalizations', 'outpatient_queue_counters', 'outpatient_tickets',
        'outpatient_ticket_events', 'ancillary_services', 'ancillary_orders',
        'ancillary_result_revisions', 'outpatient_money_movements', 'ancillary_authorizations',
        'ancillary_authorization_orders', 'outpatient_charges', 'outpatient_settlements',
        'pharmacy_sales', 'pharmacy_sale_items', 'ancillary_order_events']
    LOOP
        EXECUTE format('CREATE TRIGGER reject_truncate BEFORE TRUNCATE ON %I
            FOR EACH STATEMENT EXECUTE FUNCTION reject_record_mutation()', table_name);
    END LOOP;
END;
$$;

