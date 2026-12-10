CREATE TABLE pharmacy_staff_assignments (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    staff_user_id uuid NOT NULL,
    assigned_by_user_id uuid NOT NULL,
    assigned_at timestamptz NOT NULL DEFAULT clock_timestamp() CHECK (isfinite(assigned_at)),
    ended_by_user_id uuid,
    ended_at timestamptz CHECK (isfinite(ended_at) AND ended_at >= assigned_at),
    CHECK (num_nonnulls(ended_by_user_id, ended_at) IN (0, 2))
);
CREATE UNIQUE INDEX uq_active_pharmacy_staff ON pharmacy_staff_assignments(staff_user_id)
    WHERE ended_at IS NULL;
CREATE TRIGGER guard_pharmacy_staff_assignment BEFORE INSERT OR UPDATE
    ON pharmacy_staff_assignments FOR EACH ROW EXECUTE FUNCTION guard_outpatient_cashier_assignment();

CREATE TABLE pharmacy_products (
    medication_id uuid PRIMARY KEY REFERENCES medications(id),
    stock_unit varchar(40) NOT NULL CHECK (stock_unit = btrim(stock_unit) AND stock_unit <> ''),
    unit_price_vnd bigint NOT NULL CHECK (unit_price_vnd >= 0),
    price_revision bigint NOT NULL DEFAULT 0 CHECK (price_revision >= 0),
    updated_by_user_id uuid NOT NULL,
    updated_at timestamptz NOT NULL DEFAULT clock_timestamp() CHECK (isfinite(updated_at))
);

CREATE TABLE pharmacy_stock_lots (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    medication_id uuid NOT NULL REFERENCES pharmacy_products(medication_id),
    lot_number varchar(80) NOT NULL CHECK (btrim(lot_number) <> ''),
    expires_on date NOT NULL CHECK (isfinite(expires_on)),
    on_hand numeric(18,3) NOT NULL DEFAULT 0 CHECK (on_hand >= 0 AND on_hand <> 'NaN'),
    UNIQUE (medication_id, lot_number),
    UNIQUE (id, medication_id)
);
CREATE INDEX ix_pharmacy_stock_expiry ON pharmacy_stock_lots(medication_id, expires_on, id)
    WHERE on_hand > 0;

-- A NULL review token identifies pre-Phase 6 sales and preserves the V15 workflow.
ALTER TABLE pharmacy_sales
    ADD COLUMN review_token text CHECK (review_token ~ '^[0-9a-f]{64}$'),
    ADD COLUMN dispensed_on date CHECK (isfinite(dispensed_on)),
    ADD CHECK (num_nonnulls(review_token, dispensed_on) IN (0, 2));

CREATE TABLE pharmacy_stock_movements (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    lot_id uuid NOT NULL,
    medication_id uuid NOT NULL,
    sale_id uuid,
    prescription_item_id uuid,
    receipt_request_id uuid,
    quantity_delta numeric(15,3) NOT NULL CHECK (quantity_delta <> 0 AND quantity_delta <> 'NaN'),
    actor_user_id uuid NOT NULL,
    posted_at timestamptz NOT NULL DEFAULT clock_timestamp() CHECK (isfinite(posted_at)),
    FOREIGN KEY (lot_id, medication_id) REFERENCES pharmacy_stock_lots(id, medication_id),
    FOREIGN KEY (sale_id, prescription_item_id)
        REFERENCES pharmacy_sale_items(sale_id, prescription_item_id),
    UNIQUE (actor_user_id, receipt_request_id),
    UNIQUE (sale_id, prescription_item_id, lot_id),
    CHECK (
        (quantity_delta > 0 AND receipt_request_id IS NOT NULL
            AND sale_id IS NULL AND prescription_item_id IS NULL)
        OR (quantity_delta < 0 AND receipt_request_id IS NULL
            AND sale_id IS NOT NULL AND prescription_item_id IS NOT NULL)
    )
);

CREATE FUNCTION maintain_pharmacy_price_revision() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF ROW(NEW.medication_id, NEW.stock_unit) IS DISTINCT FROM ROW(OLD.medication_id, OLD.stock_unit) THEN
        RAISE EXCEPTION 'Pharmacy product identity and stock unit are immutable' USING ERRCODE = '23514';
    END IF;
    NEW.price_revision := OLD.price_revision
        + CASE WHEN OLD.unit_price_vnd <> NEW.unit_price_vnd THEN 1 ELSE 0 END;
    NEW.updated_at := clock_timestamp();
    RETURN NEW;
END;
$$;
CREATE TRIGGER maintain_pharmacy_price_revision BEFORE UPDATE ON pharmacy_products
    FOR EACH ROW EXECUTE FUNCTION maintain_pharmacy_price_revision();

CREATE FUNCTION guard_pharmacy_stock_lot() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF (TG_OP = 'INSERT' AND NEW.on_hand <> 0) OR (TG_OP = 'UPDATE' AND (
        pg_trigger_depth() < 2 OR (to_jsonb(NEW) - 'on_hand') IS DISTINCT FROM (to_jsonb(OLD) - 'on_hand')
    )) THEN
        RAISE EXCEPTION 'Stock balances may change only through inventory movements' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER guard_pharmacy_stock_lot BEFORE INSERT OR UPDATE ON pharmacy_stock_lots
    FOR EACH ROW EXECUTE FUNCTION guard_pharmacy_stock_lot();

CREATE FUNCTION post_pharmacy_stock_movement() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    sale pharmacy_sales;
BEGIN
    IF NEW.sale_id IS NOT NULL THEN
        SELECT * INTO sale FROM pharmacy_sales WHERE id = NEW.sale_id FOR UPDATE;
        IF sale.review_token IS NULL OR sale.completed_at IS NOT NULL
            OR sale.actor_user_id <> NEW.actor_user_id OR NOT EXISTS (
                SELECT 1 FROM prescription_items item
                JOIN pharmacy_products product ON product.medication_id = item.medication_id
                WHERE item.id = NEW.prescription_item_id AND item.prescription_id = sale.prescription_id
                  AND item.medication_id = NEW.medication_id
                  AND btrim(item.quantity_unit) = product.stock_unit
            )
        THEN
            RAISE EXCEPTION 'Dispensing must match the open sale and prescribed stock unit'
                USING ERRCODE = '23514';
        END IF;
    END IF;

    UPDATE pharmacy_stock_lots SET on_hand = on_hand + NEW.quantity_delta
    WHERE id = NEW.lot_id AND medication_id = NEW.medication_id
        AND on_hand + NEW.quantity_delta >= 0
        AND (NEW.sale_id IS NULL OR expires_on >= sale.dispensed_on);

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Dispensing requires sufficient unexpired stock' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER post_pharmacy_stock_movement BEFORE INSERT ON pharmacy_stock_movements
    FOR EACH ROW EXECUTE FUNCTION post_pharmacy_stock_movement();

CREATE FUNCTION guard_pharmacy_full_dispensing() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF EXISTS (
        SELECT 1 FROM pharmacy_sale_items item WHERE item.sale_id = NEW.id
        AND item.quantity IS DISTINCT FROM (
            SELECT -sum(quantity_delta) FROM pharmacy_stock_movements
            WHERE sale_id = NEW.id AND prescription_item_id = item.prescription_item_id
        )
    ) THEN
        RAISE EXCEPTION 'A paid pharmacy sale requires full inventory dispensing' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER guard_pharmacy_full_dispensing BEFORE UPDATE ON pharmacy_sales
    FOR EACH ROW WHEN (NEW.review_token IS NOT NULL AND NEW.completed_at IS NOT NULL)
    EXECUTE FUNCTION guard_pharmacy_full_dispensing();

CREATE FUNCTION require_posted_pharmacy_sale() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pharmacy_sales WHERE id = NEW.id AND completed_at IS NOT NULL) THEN
        RAISE EXCEPTION 'Reviewed pharmacy sales must complete in their creating transaction'
            USING ERRCODE = '23514';
    END IF;
    RETURN NULL;
END;
$$;
CREATE CONSTRAINT TRIGGER require_posted_pharmacy_sale AFTER INSERT ON pharmacy_sales
    DEFERRABLE INITIALLY DEFERRED FOR EACH ROW WHEN (NEW.review_token IS NOT NULL)
    EXECUTE FUNCTION require_posted_pharmacy_sale();

CREATE TRIGGER protect_pharmacy_stock_movements BEFORE UPDATE ON pharmacy_stock_movements
    FOR EACH ROW EXECUTE FUNCTION reject_record_mutation();

DO $$
DECLARE
    table_name text;
BEGIN
    FOREACH table_name IN ARRAY ARRAY['pharmacy_staff_assignments', 'pharmacy_products',
        'pharmacy_stock_lots', 'pharmacy_stock_movements']
    LOOP
        EXECUTE format('CREATE TRIGGER reject_delete BEFORE DELETE ON %I
            FOR EACH ROW EXECUTE FUNCTION reject_record_mutation()', table_name);
        EXECUTE format('CREATE TRIGGER reject_truncate BEFORE TRUNCATE ON %I
            FOR EACH STATEMENT EXECUTE FUNCTION reject_record_mutation()', table_name);
    END LOOP;
END;
$$;
