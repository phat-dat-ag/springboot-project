CREATE EXTENSION IF NOT EXISTS btree_gist;

CREATE TABLE ancillary_tariffs (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    service_id uuid NOT NULL REFERENCES ancillary_services(id),
    effective_dates daterange NOT NULL CHECK (
        NOT isempty(effective_dates) AND isfinite(lower(effective_dates))
        AND NOT lower_inf(effective_dates)
        AND (upper_inf(effective_dates) OR isfinite(upper(effective_dates)))
    ),
    price_vnd bigint NOT NULL CHECK (price_vnd > 0),
    bhyt_coverage_basis_points integer CHECK (bhyt_coverage_basis_points BETWEEN 0 AND 10000),
    coverage_reference text CHECK (length(btrim(coverage_reference)) BETWEEN 1 AND 128),
    recorded_by_user_id uuid NOT NULL,
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp() CHECK (isfinite(recorded_at)),
    CHECK (num_nonnulls(bhyt_coverage_basis_points, coverage_reference) IN (0, 2)),
    UNIQUE (id, service_id, price_vnd),
    EXCLUDE USING gist (service_id WITH =, effective_dates WITH &&)
);

ALTER TABLE ancillary_orders
    ADD COLUMN tariff_id uuid,
    ADD COLUMN priced_on date CHECK (isfinite(priced_on)),
    ADD CHECK (num_nonnulls(tariff_id, priced_on) IN (0, 2)),
    ADD FOREIGN KEY (tariff_id, service_id, price_vnd)
        REFERENCES ancillary_tariffs(id, service_id, price_vnd);

CREATE FUNCTION protect_ancillary_tariff() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF to_jsonb(NEW) - 'effective_dates' IS DISTINCT FROM to_jsonb(OLD) - 'effective_dates'
        OR lower(NEW.effective_dates) <> lower(OLD.effective_dates)
        OR NOT upper_inf(OLD.effective_dates) OR upper_inf(NEW.effective_dates)
        OR EXISTS (
            SELECT 1 FROM ancillary_orders WHERE tariff_id = OLD.id
                AND NOT NEW.effective_dates @> priced_on
        )
    THEN
        RAISE EXCEPTION 'Only an open tariff period may be closed, preserving applied prices'
            USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER protect_ancillary_tariff BEFORE UPDATE ON ancillary_tariffs
    FOR EACH ROW EXECUTE FUNCTION protect_ancillary_tariff();
CREATE TRIGGER reject_tariff_delete BEFORE DELETE ON ancillary_tariffs
    FOR EACH ROW EXECUTE FUNCTION reject_record_mutation();
CREATE TRIGGER reject_truncate BEFORE TRUNCATE ON ancillary_tariffs
    FOR EACH STATEMENT EXECUTE FUNCTION reject_record_mutation();

CREATE FUNCTION ancillary_bhyt_patient_share(price bigint, basis_points integer) RETURNS bigint
LANGUAGE sql IMMUTABLE STRICT AS $$
    SELECT price - floor(price::numeric * basis_points / 10000)::bigint;
$$;

CREATE FUNCTION guard_ancillary_tariff_snapshot() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    tariff ancillary_tariffs;
    category text;
BEGIN
    SELECT * INTO tariff FROM ancillary_tariffs WHERE id = NEW.tariff_id FOR SHARE;
    SELECT payment_category INTO category FROM outpatient_visits WHERE id = NEW.visit_id;
    IF tariff.id IS NULL OR NOT (tariff.effective_dates @> NEW.priced_on)
        OR NEW.estimated_patient_pay_vnd IS DISTINCT FROM (CASE WHEN category = 'service'
            THEN tariff.price_vnd
            ELSE ancillary_bhyt_patient_share(tariff.price_vnd, tariff.bhyt_coverage_basis_points)
        END)
    THEN
        RAISE EXCEPTION 'Order must snapshot the applicable ancillary tariff and patient share'
            USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER guard_ancillary_tariff_snapshot BEFORE INSERT ON ancillary_orders
    FOR EACH ROW WHEN (NEW.tariff_id IS NOT NULL) EXECUTE FUNCTION guard_ancillary_tariff_snapshot();

ALTER TABLE outpatient_money_movements
    ADD COLUMN ancillary_deposit_digest text CHECK (
        ancillary_deposit_digest IS NULL OR (ancillary_deposit_digest ~ '^[0-9a-f]{64}$'
        AND kind IN ('ancillary_deposit', 'ancillary_top_up')
        AND reason IS NOT NULL)
    );

ALTER TABLE ancillary_authorizations
    ADD COLUMN defer_to_settlement boolean NOT NULL DEFAULT false,
    ADD COLUMN cashier_explanation text CHECK (length(btrim(cashier_explanation)) BETWEEN 1 AND 500),
    ADD CHECK (NOT defer_to_settlement OR (cashier_explanation IS NOT NULL AND assessed_deposit_vnd > 0));

CREATE OR REPLACE FUNCTION guard_ancillary_authorization() RETURNS trigger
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

    IF (NOT NEW.defer_to_settlement AND NEW.assessed_deposit_vnd > available_deposit) OR (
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

CREATE OR REPLACE FUNCTION guard_ancillary_approved_amount() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    work ancillary_orders;
    category text;
    tariff ancillary_tariffs;
BEGIN
    SELECT * INTO work FROM ancillary_orders WHERE id = NEW.order_id;
    SELECT * INTO tariff FROM ancillary_tariffs WHERE id = work.tariff_id;
    IF work.order_request_key IS NOT NULL THEN
        SELECT payment_category INTO category FROM outpatient_visits WHERE id = NEW.visit_id;
        IF NEW.patient_pay_vnd IS NULL OR NEW.patient_pay_vnd > work.price_vnd
           OR (category = 'service' AND (
               NEW.patient_pay_vnd <> work.price_vnd OR NEW.coverage_reference IS NOT NULL))
           OR (category = 'bhyt' AND NEW.coverage_reference IS NULL)
           OR (category = 'bhyt' AND tariff.bhyt_coverage_basis_points IS NOT NULL AND (
               NEW.patient_pay_vnd IS DISTINCT FROM work.estimated_patient_pay_vnd
               OR NEW.coverage_reference IS DISTINCT FROM tariff.coverage_reference))
        THEN
            RAISE EXCEPTION 'An approved order requires a confirmed patient amount and basis'
                USING ERRCODE = '23514';
        END IF;
    END IF;
    RETURN NEW;
END;
$$;
