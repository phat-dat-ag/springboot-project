-- Keep historical prescriptions and finalization rows readable. Phase 4 commands
-- populate the new fields for managed records.
ALTER TABLE prescriptions
    ADD COLUMN creation_digest text CHECK (creation_digest ~ '^[0-9a-f]{64}$'),
    ADD COLUMN draft_revision integer NOT NULL DEFAULT 0 CHECK (draft_revision >= 0);

ALTER TABLE prescription_items
    ADD COLUMN medication_snapshot jsonb CHECK (jsonb_typeof(medication_snapshot) = 'object');

ALTER TABLE outpatient_finalizations
    ADD COLUMN request_id uuid,
    ADD COLUMN review_token text CHECK (review_token ~ '^[0-9a-f]{64}$'),
    ADD COLUMN finalized_by_doctor_id uuid REFERENCES doctors(id),
    ADD COLUMN evidence jsonb CHECK (jsonb_typeof(evidence) = 'object'),
    ADD CHECK (num_nonnulls(request_id, review_token, finalized_by_doctor_id, evidence) IN (0, 4));

CREATE FUNCTION guard_managed_draft_item_delete() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    header prescriptions;
    encounter medical_encounters;
BEGIN
    SELECT * INTO header FROM prescriptions WHERE id = OLD.prescription_id;
    SELECT * INTO encounter FROM medical_encounters WHERE id = header.encounter_id;
    IF encounter.room_id IS NULL OR header.creation_digest IS NULL THEN
        RAISE EXCEPTION 'Historical prescription items cannot be deleted' USING ERRCODE = '23514';
    END IF;
    PERFORM require_open_outpatient_visit(encounter.visit_id);
    PERFORM 1 FROM prescriptions WHERE id = header.id AND status = 'draft'
        AND signed_at IS NULL FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Only unsigned draft items can be replaced' USING ERRCODE = '23514';
    END IF;
    RETURN OLD;
END;
$$;

DROP TRIGGER reject_delete ON prescription_items;
CREATE TRIGGER reject_delete BEFORE DELETE ON prescription_items
    FOR EACH ROW EXECUTE FUNCTION guard_managed_draft_item_delete();

CREATE FUNCTION guard_phase4_managed_prescription() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    encounter medical_encounters;
BEGIN
    SELECT * INTO encounter FROM medical_encounters WHERE id = NEW.encounter_id;
    IF encounter.room_id IS NULL THEN
        RETURN NEW;
    END IF;
    PERFORM require_open_outpatient_visit(encounter.visit_id);
    IF NEW.creation_digest IS NULL OR encounter.status <> 'in_progress'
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

CREATE TRIGGER guard_phase4_managed_prescription BEFORE INSERT OR UPDATE ON prescriptions
    FOR EACH ROW EXECUTE FUNCTION guard_phase4_managed_prescription();

CREATE OR REPLACE FUNCTION guard_outpatient_finalization() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    closing_room medical_encounters;
BEGIN
    PERFORM require_open_outpatient_visit(NEW.visit_id);
    SELECT * INTO closing_room FROM medical_encounters
        WHERE id = NEW.closing_encounter_id AND visit_id = NEW.visit_id;
    IF closing_room.room_id IS NULL OR closing_room.status NOT IN ('completed', 'skipped')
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
                OR resolution_revision > closing_room.resolution_revision)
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
            SELECT 1 FROM ancillary_orders o WHERE o.visit_id = NEW.visit_id AND o.is_required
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
