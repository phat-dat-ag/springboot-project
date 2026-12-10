ALTER TABLE clinical_notes
    DROP CONSTRAINT clinical_notes_note_type_check,
    ADD CHECK (note_type IN ('assessment', 'progress', 'procedure', 'addendum', 'patient_report'));

-- Snapshot the catalog values currently available for pre-existing diagnoses.
ALTER TABLE encounter_diagnoses
    ADD COLUMN catalog_system varchar(40),
    ADD COLUMN catalog_version varchar(40),
    ADD COLUMN catalog_code varchar(40),
    ADD COLUMN catalog_description text;

ALTER TABLE encounter_diagnoses DISABLE TRIGGER z_maintain_updated_at;
UPDATE encounter_diagnoses diagnosis
SET catalog_system = catalog.coding_system,
    catalog_version = catalog.system_version,
    catalog_code = catalog.code,
    catalog_description = catalog.description
FROM diagnosis_codes catalog
WHERE catalog.id = diagnosis.diagnosis_code_id;
ALTER TABLE encounter_diagnoses ENABLE TRIGGER z_maintain_updated_at;

ALTER TABLE encounter_diagnoses
    ALTER COLUMN catalog_system SET NOT NULL,
    ALTER COLUMN catalog_version SET NOT NULL,
    ALTER COLUMN catalog_code SET NOT NULL,
    ALTER COLUMN catalog_description SET NOT NULL;

CREATE FUNCTION snapshot_encounter_diagnosis_catalog() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'INSERT' OR OLD.diagnosis_code_id IS DISTINCT FROM NEW.diagnosis_code_id THEN
        SELECT coding_system, system_version, code, description
        INTO NEW.catalog_system, NEW.catalog_version, NEW.catalog_code, NEW.catalog_description
        FROM diagnosis_codes WHERE id = NEW.diagnosis_code_id FOR SHARE;
    ELSIF ROW(NEW.catalog_system, NEW.catalog_version, NEW.catalog_code, NEW.catalog_description)
        IS DISTINCT FROM
        ROW(OLD.catalog_system, OLD.catalog_version, OLD.catalog_code, OLD.catalog_description)
    THEN
        RAISE EXCEPTION 'A recorded diagnosis catalog snapshot is immutable' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER snapshot_encounter_diagnosis_catalog BEFORE INSERT OR UPDATE ON encounter_diagnoses
    FOR EACH ROW EXECUTE FUNCTION snapshot_encounter_diagnosis_catalog();

CREATE TABLE clinical_conclusion_templates (
    code varchar(40) PRIMARY KEY CHECK (btrim(code) <> ''),
    template_text varchar(4000) NOT NULL CHECK (btrim(template_text) <> ''),
    is_active boolean NOT NULL DEFAULT true
);

ALTER TABLE medical_encounters
    ADD COLUMN conclusion_template_code varchar(40) REFERENCES clinical_conclusion_templates(code),
    ADD COLUMN conclusion_template_text varchar(4000),
    ADD CHECK (num_nonnulls(conclusion_template_code, conclusion_template_text) IN (0, 2)),
    ADD CHECK (conclusion_template_code IS NULL OR clinical_conclusion IS NOT NULL),
    ADD CHECK (btrim(conclusion_template_text) <> '');
