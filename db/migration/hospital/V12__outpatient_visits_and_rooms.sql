CREATE TABLE outpatient_rooms (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    code text NOT NULL UNIQUE CHECK (btrim(code) <> ''),
    name text NOT NULL CHECK (btrim(name) <> ''),
    is_active boolean NOT NULL DEFAULT true
);

CREATE TABLE outpatient_visits (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    patient_id uuid NOT NULL REFERENCES patients(id),
    payment_category text CHECK (payment_category IN ('bhyt', 'service')),
    registration_date date CHECK (isfinite(registration_date)),
    registered_by_user_id uuid,
    created_at timestamptz NOT NULL DEFAULT now() CHECK (isfinite(created_at)),
    revision bigint NOT NULL DEFAULT 0 CHECK (revision >= 0),
    UNIQUE (id, patient_id),
    UNIQUE (id, payment_category),
    CHECK (num_nonnulls(payment_category, registration_date, registered_by_user_id) IN (0, 3))
);

CREATE INDEX ix_outpatient_visit_patient ON outpatient_visits(patient_id, created_at DESC, id);

CREATE TABLE examination_rates (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    payment_category text NOT NULL CHECK (payment_category IN ('bhyt', 'service')),
    effective_dates daterange NOT NULL CHECK (
        NOT isempty(effective_dates) AND NOT lower_inf(effective_dates)
        AND isfinite(lower(effective_dates))
        AND (upper_inf(effective_dates) OR isfinite(upper(effective_dates)))
    ),
    unit_price_vnd bigint NOT NULL CHECK (unit_price_vnd >= 0),
    recorded_by_user_id uuid NOT NULL,
    recorded_at timestamptz NOT NULL DEFAULT now() CHECK (isfinite(recorded_at)),
    UNIQUE (id, payment_category, unit_price_vnd),
    EXCLUDE USING gist (effective_dates WITH &&) WHERE (payment_category = 'bhyt'),
    EXCLUDE USING gist (effective_dates WITH &&) WHERE (payment_category = 'service')
);

-- Preserve timestamps and protected status on the compatibility backfill.
ALTER TABLE medical_encounters ADD COLUMN visit_id uuid;
INSERT INTO outpatient_visits(id, patient_id, created_at)
SELECT id, patient_id, created_at FROM medical_encounters;

ALTER TABLE medical_encounters DISABLE TRIGGER protect_completed_encounter;
ALTER TABLE medical_encounters DISABLE TRIGGER z_maintain_updated_at;
UPDATE medical_encounters SET visit_id = id;
ALTER TABLE medical_encounters ENABLE TRIGGER z_maintain_updated_at;
ALTER TABLE medical_encounters ENABLE TRIGGER protect_completed_encounter;

ALTER TABLE medical_encounters
    ALTER COLUMN visit_id SET NOT NULL,
    ADD COLUMN room_id uuid REFERENCES outpatient_rooms(id),
    ADD COLUMN payment_category text,
    ADD COLUMN examination_rate_id uuid,
    ADD COLUMN examination_price_vnd bigint,
    ADD COLUMN resolved_by_user_id uuid,
    ADD COLUMN resolution_revision bigint CHECK (resolution_revision > 0),
    ADD COLUMN resolved_at timestamptz CHECK (isfinite(resolved_at)),
    ADD COLUMN resolution_reason text CHECK (btrim(resolution_reason) <> ''),
    ADD UNIQUE (id, visit_id),
    ADD UNIQUE (id, visit_id, room_id),
    ADD UNIQUE (visit_id, room_id),
    ADD FOREIGN KEY (visit_id, patient_id) REFERENCES outpatient_visits(id, patient_id),
    ADD FOREIGN KEY (visit_id, payment_category) REFERENCES outpatient_visits(id, payment_category),
    ADD FOREIGN KEY (examination_rate_id, payment_category, examination_price_vnd)
        REFERENCES examination_rates(id, payment_category, unit_price_vnd),
    ADD CHECK (num_nonnulls(room_id, payment_category, examination_rate_id, examination_price_vnd)
        IN (0, 4)),
    ADD CHECK (room_id IS NOT NULL OR id = visit_id),
    ADD CHECK ((room_id IS NOT NULL AND status IN ('completed', 'skipped'))
        = (resolved_by_user_id IS NOT NULL AND resolved_at IS NOT NULL
            AND resolution_revision IS NOT NULL)),
    ADD CHECK (num_nonnulls(resolved_by_user_id, resolved_at, resolution_revision) IN (0, 3)),
    ADD CHECK ((status = 'skipped') = (resolution_reason IS NOT NULL)),
    ADD CHECK (status <> 'skipped' OR room_id IS NOT NULL),
    DROP CONSTRAINT medical_encounters_status_check,
    ADD CHECK (status IN ('scheduled', 'arrived', 'in_progress', 'completed',
        'cancelled', 'entered_in_error', 'skipped'));

ALTER TABLE encounter_status_histories
    DROP CONSTRAINT encounter_status_histories_from_status_check,
    DROP CONSTRAINT encounter_status_histories_to_status_check,
    ADD CHECK (from_status IN ('scheduled', 'arrived', 'in_progress', 'completed',
        'cancelled', 'entered_in_error', 'skipped')),
    ADD CHECK (to_status IN ('scheduled', 'arrived', 'in_progress', 'completed',
        'cancelled', 'entered_in_error', 'skipped'));

CREATE INDEX ix_outpatient_unresolved_room ON medical_encounters(visit_id)
    WHERE room_id IS NOT NULL AND status NOT IN ('completed', 'skipped');

CREATE TABLE outpatient_finalizations (
    visit_id uuid PRIMARY KEY REFERENCES outpatient_visits(id),
    closing_encounter_id uuid NOT NULL,
    conclusion_encounter_id uuid NOT NULL,
    finalized_by_user_id uuid NOT NULL,
    finalized_at timestamptz NOT NULL DEFAULT clock_timestamp() CHECK (isfinite(finalized_at)),
    conclusion text NOT NULL CHECK (btrim(conclusion) <> ''),
    FOREIGN KEY (closing_encounter_id, visit_id) REFERENCES medical_encounters(id, visit_id),
    FOREIGN KEY (conclusion_encounter_id, visit_id) REFERENCES medical_encounters(id, visit_id)
);

-- Updating the root also prevents stale-snapshot writes at higher isolation levels.
CREATE FUNCTION lock_managed_visit(target_visit uuid) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
    UPDATE outpatient_visits SET revision = revision + 1
    WHERE id = target_visit AND payment_category IS NOT NULL;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'A managed outpatient visit is required' USING ERRCODE = '23514';
    END IF;
END;
$$;

CREATE FUNCTION require_open_outpatient_visit(target_visit uuid) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
    PERFORM lock_managed_visit(target_visit);
    IF EXISTS (SELECT 1 FROM outpatient_finalizations WHERE visit_id = target_visit) THEN
        RAISE EXCEPTION 'The outpatient visit is clinically finalized' USING ERRCODE = '23514';
    END IF;
END;
$$;

CREATE FUNCTION maintain_outpatient_encounter_link() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'INSERT' AND NEW.visit_id IS NULL AND NEW.room_id IS NULL THEN
        NEW.visit_id := NEW.id;
        INSERT INTO outpatient_visits(id, patient_id, created_at)
        VALUES (NEW.id, NEW.patient_id, NEW.created_at);
        RETURN NEW;
    END IF;
    IF TG_OP = 'UPDATE' THEN
        IF ROW(NEW.visit_id, NEW.patient_id, NEW.room_id, NEW.payment_category,
               NEW.examination_rate_id, NEW.examination_price_vnd)
            IS DISTINCT FROM
           ROW(OLD.visit_id, OLD.patient_id, OLD.room_id, OLD.payment_category,
               OLD.examination_rate_id, OLD.examination_price_vnd) THEN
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
        ELSIF NEW.status IN ('completed', 'skipped') THEN
            SELECT revision INTO NEW.resolution_revision FROM outpatient_visits
            WHERE id = NEW.visit_id;
        END IF;
        IF TG_OP = 'INSERT' AND (NEW.status <> 'scheduled' OR NOT EXISTS (
            SELECT 1 FROM examination_rates rate JOIN outpatient_visits visit
                ON visit.id = NEW.visit_id
            WHERE rate.id = NEW.examination_rate_id
              AND rate.effective_dates @> visit.registration_date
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

CREATE TRIGGER maintain_outpatient_encounter_link
    BEFORE INSERT OR UPDATE ON medical_encounters
    FOR EACH ROW EXECUTE FUNCTION maintain_outpatient_encounter_link();

CREATE FUNCTION protect_outpatient_visit_identity() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF to_jsonb(NEW) - 'revision' IS DISTINCT FROM to_jsonb(OLD) - 'revision' THEN
        RAISE EXCEPTION 'Outpatient registration is immutable' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER protect_outpatient_visit_identity BEFORE UPDATE ON outpatient_visits
    FOR EACH ROW EXECUTE FUNCTION protect_outpatient_visit_identity();

CREATE FUNCTION protect_examination_rate() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF to_jsonb(NEW) - 'effective_dates' IS DISTINCT FROM to_jsonb(OLD) - 'effective_dates'
       OR lower(NEW.effective_dates) <> lower(OLD.effective_dates)
       OR NOT upper_inf(OLD.effective_dates) OR upper_inf(NEW.effective_dates)
       OR EXISTS (
           SELECT 1 FROM medical_encounters room JOIN outpatient_visits visit
               ON visit.id = room.visit_id
           WHERE room.examination_rate_id = OLD.id
             AND NOT NEW.effective_dates @> visit.registration_date
       ) THEN
        RAISE EXCEPTION 'Only an open rate period may be closed, preserving all applications'
            USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER protect_examination_rate BEFORE UPDATE ON examination_rates
    FOR EACH ROW EXECUTE FUNCTION protect_examination_rate();

CREATE INDEX ix_room_applied_examination_rate ON medical_encounters(examination_rate_id)
    WHERE examination_rate_id IS NOT NULL;

CREATE TRIGGER protect_outpatient_finalization BEFORE UPDATE OR DELETE ON outpatient_finalizations
    FOR EACH ROW EXECUTE FUNCTION reject_record_mutation();
CREATE TRIGGER protect_outpatient_visit BEFORE DELETE ON outpatient_visits
    FOR EACH ROW EXECUTE FUNCTION reject_record_mutation();
CREATE TRIGGER protect_examination_rate_delete BEFORE DELETE ON examination_rates
    FOR EACH ROW EXECUTE FUNCTION reject_record_mutation();

