ALTER TABLE patients
    ADD COLUMN citizen_id_number text,
    ADD COLUMN health_insurance_number text,
    ADD CONSTRAINT uq_patient_citizen_id UNIQUE (citizen_id_number),
    ADD CONSTRAINT uq_patient_health_insurance UNIQUE (health_insurance_number);

-- V20 has no source columns for either identifier. Existing charts keep their MRNs
-- and start with NULL identifiers. Translate uniqueness failures without exposing values.
CREATE FUNCTION update_patient_reception_identifiers(
    patient_id uuid, citizen_id text, insurance_number text
) RETURNS text LANGUAGE plpgsql AS $$
DECLARE
    constraint_name text;
BEGIN
    UPDATE patients
    SET citizen_id_number = coalesce(citizen_id, citizen_id_number),
        health_insurance_number = coalesce(insurance_number, health_insurance_number)
    WHERE id = patient_id AND deleted_at IS NULL;

    IF NOT FOUND THEN
        RETURN 'not_found';
    END IF;
    RETURN 'updated';
EXCEPTION WHEN unique_violation THEN
    GET STACKED DIAGNOSTICS constraint_name = CONSTRAINT_NAME;
    IF constraint_name IN ('uq_patient_citizen_id', 'uq_patient_health_insurance') THEN
        RETURN constraint_name;
    END IF;
    RAISE;
END;
$$;
