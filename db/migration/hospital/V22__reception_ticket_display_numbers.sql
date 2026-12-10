ALTER TABLE outpatient_queue_counters
    ADD COLUMN last_reception_display_number integer;

ALTER TABLE outpatient_tickets
    ADD COLUMN reception_display_number integer CHECK (
        reception_display_number IS NULL OR
        (room_id IS NULL AND reception_display_number BETWEEN 1000 AND 3999)
    );

-- Old numbers remain public and reserve their slot if they overlap the new range.
CREATE UNIQUE INDEX uq_reception_display_number ON outpatient_tickets (
    counter_id, (coalesce(reception_display_number, ticket_number))
) WHERE room_id IS NULL;

CREATE FUNCTION protect_reception_display_number() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF OLD.reception_display_number IS DISTINCT FROM NEW.reception_display_number THEN
        RAISE EXCEPTION 'Reception display numbers are immutable' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER protect_reception_display_number BEFORE UPDATE ON outpatient_tickets
    FOR EACH ROW EXECUTE FUNCTION protect_reception_display_number();

CREATE OR REPLACE FUNCTION issue_outpatient_ticket(
    ticket_id uuid, queue_date date, queue_name text, target_visit uuid,
    target_encounter uuid, target_room uuid, actor_id uuid
) RETURNS outpatient_tickets
LANGUAGE plpgsql AS $$
DECLARE
    issued outpatient_tickets;
    queue_id uuid;
    next_number bigint;
    lane_start integer;
    last_display integer;
    display_number integer;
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
    RETURNING id, last_number, last_reception_display_number
    INTO queue_id, next_number, last_display;

    IF queue_name IS NOT NULL THEN
        lane_start := CASE queue_name
            WHEN 'bhyt' THEN 1000 WHEN 'priority' THEN 2000 WHEN 'non_bhyt' THEN 3000
        END;

        SELECT candidate INTO display_number
        FROM generate_series(coalesce(last_display + 1, lane_start), lane_start + 999) candidate
        WHERE NOT EXISTS (
            SELECT 1 FROM outpatient_tickets old
            WHERE old.counter_id = queue_id AND old.room_id IS NULL
              AND coalesce(old.reception_display_number, old.ticket_number) = candidate
        )
        ORDER BY candidate LIMIT 1;

        IF display_number IS NULL THEN
            RAISE EXCEPTION 'Reception lane is full for the clinic day' USING ERRCODE = 'P0422';
        END IF;

        UPDATE outpatient_queue_counters SET last_reception_display_number = display_number
        WHERE id = queue_id;
    END IF;

    INSERT INTO outpatient_tickets(id, counter_id, ticket_number, visit_id, encounter_id,
        room_id, changed_by_user_id, reception_display_number)
    VALUES (ticket_id, queue_id, next_number, target_visit, target_encounter, target_room,
        actor_id, display_number)
    RETURNING * INTO issued;
    RETURN issued;
END;
$$;
