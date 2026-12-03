CREATE TABLE outpatient_queue_counters (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    clinic_date date NOT NULL CHECK (isfinite(clinic_date)),
    reception_queue text CHECK (reception_queue IN ('bhyt', 'non_bhyt', 'priority')),
    room_id uuid REFERENCES outpatient_rooms(id),
    last_number bigint NOT NULL CHECK (last_number > 0),
    CHECK (num_nonnulls(reception_queue, room_id) = 1),
    UNIQUE NULLS NOT DISTINCT (clinic_date, reception_queue, room_id)
);

CREATE TABLE outpatient_tickets (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    counter_id uuid NOT NULL REFERENCES outpatient_queue_counters(id),
    ticket_number bigint NOT NULL CHECK (ticket_number > 0),
    visit_id uuid REFERENCES outpatient_visits(id),
    encounter_id uuid,
    room_id uuid,
    status text NOT NULL DEFAULT 'waiting'
        CHECK (status IN ('waiting', 'missed', 'serving', 'served', 'cancelled')),
    changed_by_user_id uuid NOT NULL,
    changed_at timestamptz NOT NULL DEFAULT clock_timestamp() CHECK (isfinite(changed_at)),
    reason text CHECK (btrim(reason) <> ''),
    UNIQUE (counter_id, ticket_number),
    UNIQUE (encounter_id),
    FOREIGN KEY (encounter_id, visit_id, room_id)
        REFERENCES medical_encounters(id, visit_id, room_id),
    CHECK (num_nonnulls(encounter_id, room_id) IN (0, 2)),
    CHECK (encounter_id IS NULL OR visit_id IS NOT NULL),
    CHECK (status <> 'cancelled' OR reason IS NOT NULL)
);

CREATE INDEX ix_outpatient_active_ticket ON outpatient_tickets(counter_id, status, ticket_number)
    WHERE status IN ('waiting', 'missed', 'serving');
CREATE INDEX ix_outpatient_ticket_visit ON outpatient_tickets(visit_id) WHERE visit_id IS NOT NULL;
CREATE UNIQUE INDEX uq_outpatient_reception_ticket_visit ON outpatient_tickets(visit_id)
    WHERE encounter_id IS NULL AND visit_id IS NOT NULL AND status <> 'cancelled';

CREATE TABLE outpatient_ticket_events (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    ticket_id uuid NOT NULL REFERENCES outpatient_tickets(id),
    status text NOT NULL CHECK (status IN ('waiting', 'missed', 'serving', 'served', 'cancelled')),
    actor_user_id uuid NOT NULL,
    occurred_at timestamptz NOT NULL CHECK (isfinite(occurred_at)),
    visit_id uuid REFERENCES outpatient_visits(id),
    reason text CHECK (btrim(reason) <> '')
);
CREATE INDEX ix_outpatient_ticket_event_timeline
    ON outpatient_ticket_events(ticket_id, occurred_at, id);

CREATE FUNCTION guard_outpatient_ticket() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    queue_room uuid;
BEGIN
    SELECT room_id INTO queue_room FROM outpatient_queue_counters WHERE id = NEW.counter_id;
    IF NEW.room_id IS DISTINCT FROM queue_room THEN
        RAISE EXCEPTION 'Ticket must use the queue for its room' USING ERRCODE = '23514';
    END IF;
    IF TG_OP = 'INSERT' AND NEW.status <> 'waiting' THEN
        RAISE EXCEPTION 'Tickets are issued in waiting status' USING ERRCODE = '23514';
    END IF;
    IF TG_OP = 'UPDATE' THEN
        IF ROW(NEW.id, NEW.counter_id, NEW.ticket_number, NEW.encounter_id, NEW.room_id)
                IS DISTINCT FROM
           ROW(OLD.id, OLD.counter_id, OLD.ticket_number, OLD.encounter_id, OLD.room_id)
           OR (OLD.visit_id IS NOT NULL AND OLD.visit_id IS DISTINCT FROM NEW.visit_id)
           OR NOT (CASE OLD.status
               WHEN 'waiting' THEN NEW.status IN ('missed', 'serving', 'cancelled')
               WHEN 'missed' THEN NEW.status IN ('serving', 'cancelled')
               WHEN 'serving' THEN NEW.status IN ('missed', 'served', 'cancelled')
               ELSE false
           END) THEN
            RAISE EXCEPTION 'Invalid ticket transition or identity change' USING ERRCODE = '23514';
        END IF;
        NEW.changed_at := clock_timestamp();
    END IF;
    IF NEW.visit_id IS NOT NULL THEN
        PERFORM lock_managed_visit(NEW.visit_id);
    END IF;
    RETURN NEW;
END;
$$;

CREATE FUNCTION record_outpatient_ticket_event() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    INSERT INTO outpatient_ticket_events(ticket_id, status, actor_user_id, occurred_at,
        visit_id, reason)
    VALUES (NEW.id, NEW.status, NEW.changed_by_user_id, NEW.changed_at, NEW.visit_id, NEW.reason);
    RETURN NEW;
END;
$$;

CREATE TRIGGER guard_outpatient_ticket BEFORE INSERT OR UPDATE ON outpatient_tickets
    FOR EACH ROW EXECUTE FUNCTION guard_outpatient_ticket();
CREATE TRIGGER record_outpatient_ticket_event AFTER INSERT OR UPDATE ON outpatient_tickets
    FOR EACH ROW EXECUTE FUNCTION record_outpatient_ticket_event();

-- Reuse the original ticket ID on retry. Concurrent requests either see the original
-- ticket or lose the primary-key race and retry after rolling back.
CREATE FUNCTION issue_outpatient_ticket(
    ticket_id uuid, queue_date date, queue_name text, target_visit uuid,
    target_encounter uuid, target_room uuid, actor_id uuid
) RETURNS outpatient_tickets
LANGUAGE plpgsql AS $$
DECLARE
    issued outpatient_tickets;
    queue_id uuid;
    next_number bigint;
BEGIN
    IF target_visit IS NOT NULL THEN
        PERFORM lock_managed_visit(target_visit);
    END IF;

    SELECT * INTO issued FROM outpatient_tickets WHERE id = ticket_id;
    IF FOUND THEN
        IF ROW(issued.encounter_id, issued.room_id)
                IS DISTINCT FROM ROW(target_encounter, target_room)
           OR (target_visit IS NOT NULL AND issued.visit_id IS DISTINCT FROM target_visit)
           OR NOT EXISTS (
                SELECT 1 FROM outpatient_queue_counters queue WHERE queue.id = issued.counter_id
                  AND queue.clinic_date = queue_date
                  AND queue.reception_queue IS NOT DISTINCT FROM queue_name
           ) OR NOT EXISTS (
                SELECT 1 FROM outpatient_ticket_events event
                WHERE event.ticket_id = issue_outpatient_ticket.ticket_id
                  AND event.status = 'waiting' AND event.actor_user_id = actor_id
           ) THEN
            RAISE EXCEPTION 'Ticket request conflicts with its original scope'
                USING ERRCODE = '23514';
        END IF;
        RETURN issued;
    END IF;

    INSERT INTO outpatient_queue_counters(clinic_date, reception_queue, room_id, last_number)
    VALUES (queue_date, queue_name, target_room, 1)
    ON CONFLICT (clinic_date, reception_queue, room_id)
    DO UPDATE SET last_number = outpatient_queue_counters.last_number + 1
    RETURNING id, last_number INTO queue_id, next_number;

    INSERT INTO outpatient_tickets(id, counter_id, ticket_number, visit_id, encounter_id,
        room_id, changed_by_user_id)
    VALUES (ticket_id, queue_id, next_number, target_visit, target_encounter, target_room, actor_id)
    RETURNING * INTO issued;
    RETURN issued;
END;
$$;

CREATE TABLE ancillary_services (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    code text NOT NULL UNIQUE CHECK (btrim(code) <> ''),
    name text NOT NULL CHECK (btrim(name) <> ''),
    service_kind text NOT NULL CHECK (service_kind IN ('lab', 'imaging', 'other')),
    lab_test_id uuid UNIQUE REFERENCES lab_tests(id),
    is_active boolean NOT NULL DEFAULT true,
    CHECK (lab_test_id IS NULL OR service_kind = 'lab')
);

CREATE TABLE ancillary_orders (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    visit_id uuid NOT NULL,
    ordering_encounter_id uuid NOT NULL,
    ordering_doctor_id uuid NOT NULL REFERENCES doctors(id),
    ordered_by_user_id uuid NOT NULL,
    service_id uuid NOT NULL REFERENCES ancillary_services(id),
    is_required boolean NOT NULL,
    status text NOT NULL DEFAULT 'ordered'
        CHECK (status IN ('ordered', 'in_progress', 'completed', 'cancelled')),
    performer_user_id uuid,
    ordered_at timestamptz NOT NULL DEFAULT now() CHECK (isfinite(ordered_at)),
    resolved_at timestamptz CHECK (isfinite(resolved_at) AND resolved_at >= ordered_at),
    cancellation_reason text CHECK (btrim(cancellation_reason) <> ''),
    UNIQUE (id, visit_id),
    UNIQUE (id, ordering_encounter_id),
    FOREIGN KEY (ordering_encounter_id, visit_id) REFERENCES medical_encounters(id, visit_id),
    CHECK ((status IN ('completed', 'cancelled')) = (resolved_at IS NOT NULL)),
    CHECK (status NOT IN ('in_progress', 'completed') OR performer_user_id IS NOT NULL),
    CHECK ((status = 'cancelled') = (cancellation_reason IS NOT NULL))
);

CREATE INDEX ix_outpatient_ancillary_work ON ancillary_orders(visit_id, status, ordered_at, id);
CREATE INDEX ix_outpatient_required_ancillary ON ancillary_orders(visit_id)
    WHERE is_required AND status IN ('ordered', 'in_progress');

ALTER TABLE lab_orders
    ADD COLUMN ancillary_order_id uuid UNIQUE,
    ADD FOREIGN KEY (ancillary_order_id, encounter_id)
        REFERENCES ancillary_orders(id, ordering_encounter_id);

CREATE TABLE ancillary_result_revisions (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    order_id uuid NOT NULL REFERENCES ancillary_orders(id),
    component_code text NOT NULL CHECK (btrim(component_code) <> ''),
    revision integer NOT NULL CHECK (revision > 0),
    replaces_revision integer,
    reported_by_user_id uuid NOT NULL,
    verified_by_user_id uuid NOT NULL,
    observed_at timestamptz NOT NULL CHECK (isfinite(observed_at)),
    verified_at timestamptz NOT NULL CHECK (isfinite(verified_at) AND verified_at >= observed_at),
    numeric_value numeric CHECK (numeric_value NOT IN ('NaN', 'Infinity', '-Infinity')),
    text_value text CHECK (btrim(text_value) <> ''),
    unit text CHECK (btrim(unit) <> ''),
    attachment_id uuid REFERENCES medical_attachments(id),
    correction_reason text CHECK (btrim(correction_reason) <> ''),
    audit_id uuid UNIQUE REFERENCES clinical_audit_logs(id),
    UNIQUE (order_id, component_code, revision),
    FOREIGN KEY (order_id, component_code, replaces_revision)
        REFERENCES ancillary_result_revisions(order_id, component_code, revision),
    CHECK (num_nonnulls(numeric_value, text_value, attachment_id) > 0),
    CHECK (num_nonnulls(numeric_value, text_value) <= 1),
    CHECK ((revision = 1 AND replaces_revision IS NULL AND correction_reason IS NULL)
        OR (revision > 1 AND replaces_revision IS NOT NULL
            AND replaces_revision = revision - 1 AND correction_reason IS NOT NULL))
);

CREATE FUNCTION guard_ancillary_result() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    target_visit uuid;
    work_status text;
BEGIN
    SELECT visit_id INTO target_visit FROM ancillary_orders WHERE id = NEW.order_id;
    PERFORM lock_managed_visit(target_visit);

    SELECT status INTO work_status FROM ancillary_orders WHERE id = NEW.order_id;
    IF (NEW.revision = 1 AND work_status NOT IN ('in_progress', 'completed'))
        OR (NEW.revision > 1 AND work_status <> 'completed') THEN
        RAISE EXCEPTION 'Verified results require active or completed ancillary work'
            USING ERRCODE = '23514';
    END IF;
    IF NEW.attachment_id IS NOT NULL AND NOT EXISTS (
        SELECT 1 FROM medical_attachments attachment
        JOIN medical_encounters encounter ON encounter.id = attachment.encounter_id
        WHERE attachment.id = NEW.attachment_id AND attachment.deleted_at IS NULL
          AND encounter.visit_id = target_visit
    ) THEN
        RAISE EXCEPTION 'Result attachment must belong to the same outpatient visit'
            USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER guard_ancillary_result BEFORE INSERT ON ancillary_result_revisions
    FOR EACH ROW EXECUTE FUNCTION guard_ancillary_result();

CREATE TRIGGER protect_outpatient_ticket BEFORE DELETE ON outpatient_tickets
    FOR EACH ROW EXECUTE FUNCTION reject_record_mutation();
CREATE TRIGGER protect_outpatient_ticket_event BEFORE UPDATE OR DELETE ON outpatient_ticket_events
    FOR EACH ROW EXECUTE FUNCTION reject_record_mutation();
CREATE TRIGGER protect_ancillary_order BEFORE DELETE ON ancillary_orders
    FOR EACH ROW EXECUTE FUNCTION reject_record_mutation();
CREATE TRIGGER protect_ancillary_result BEFORE UPDATE OR DELETE ON ancillary_result_revisions
    FOR EACH ROW EXECUTE FUNCTION reject_record_mutation();

