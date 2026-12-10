CREATE TABLE outpatient_departments (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    code text NOT NULL UNIQUE CHECK (btrim(code) <> ''),
    name text NOT NULL CHECK (btrim(name) <> '')
);

ALTER TABLE outpatient_rooms ADD COLUMN department_id uuid REFERENCES outpatient_departments(id);
CREATE INDEX ix_outpatient_room_department ON outpatient_rooms(department_id);

CREATE TABLE outpatient_doctor_departments (
    doctor_id uuid NOT NULL REFERENCES doctors(id),
    department_id uuid NOT NULL REFERENCES outpatient_departments(id),
    PRIMARY KEY (doctor_id, department_id)
);

CREATE TABLE outpatient_shifts (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    code text NOT NULL UNIQUE CHECK (btrim(code) <> ''),
    name text NOT NULL CHECK (btrim(name) <> '')
);

CREATE TABLE outpatient_doctor_schedules (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    doctor_id uuid NOT NULL REFERENCES doctors(id),
    room_id uuid NOT NULL REFERENCES outpatient_rooms(id),
    shift_id uuid NOT NULL REFERENCES outpatient_shifts(id),
    clinic_date date NOT NULL CHECK (isfinite(clinic_date)),
    CONSTRAINT uq_outpatient_doctor_schedule UNIQUE (clinic_date, shift_id, room_id, doctor_id)
);
