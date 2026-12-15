"""Gateway variant of the outpatient operator discovery acceptance runner."""
from datetime import datetime, timedelta, timezone
from pathlib import Path
from urllib.error import HTTPError
from urllib.request import Request, urlopen
from uuid import UUID, uuid4
import json
import os
import re
import secrets
import subprocess
import sys
import traceback

ROOT = Path(__file__).resolve().parents[2]
ARTIFACTS = ROOT / "data" / "gateway-acceptance"
COMPOSE = json.loads(os.environ["STAGING_COMPOSE"]) if "STAGING_COMPOSE" in os.environ else [
    "docker", "compose", "-p", "outpatient-gateway-acceptance",
    "--env-file", "data/gateway-acceptance/stack.env",
    "-f", "docker-compose.yml", "-f", "tests/gateway/compose.yml",
]
HOST = {"hospital": "http://127.0.0.1:19882", "user": "http://127.0.0.1:19881",
        "jwks": "http://127.0.0.1:19883", "gateway": "http://127.0.0.1:19880"}
if "STAGING_COMPOSE" in os.environ:
    HOST = {"gateway": "http://127.0.0.1:19680", "user": "http://127.0.0.1:19681",
            "hospital": "http://127.0.0.1:19682", "jwks": "http://127.0.0.1:19683"}
H = "/api/v1/hospital"
O = H + "/outpatient"
P = O + "/pharmacy"
CASHIER_LOOKUP = O + "/cashier/visits/lookup"
PHARMACY_LOOKUP = P + "/visits/lookup"
ASSIGNED_ROOMS = O + "/room-encounters/assigned"
SERVICE_GRANTS = O + "/ancillary/service-grants"
RUN = uuid4().hex[:8]
REPORT = {"run": RUN, "checks": {}, "requests": [], "evidence": {}}
TOKENS = {}

def check(condition, label):
    if not condition:
        raise AssertionError(label)

def new_id():
    return str(uuid4())

def call(method, path, actor=None, body=None, status=200, key=None, service="gateway", trace_id=None):
    correlation = "oa-" + RUN + "-" + str(len(REPORT["requests"]) + 1)
    headers = {"X-Correlation-ID": correlation, "Accept": "application/json"}
    if actor:
        headers["Authorization"] = "Bearer " + TOKENS[actor]
    if body is not None:
        headers["Content-Type"] = "application/json"
    if key:
        headers["Idempotency-Key"] = key
    if trace_id:
        headers["traceparent"] = f"00-{trace_id}-{uuid4().hex[:16]}-01"
    request = Request(HOST[service] + path,
                      data=None if body is None else json.dumps(body).encode(),
                      headers=headers, method=method)
    try:
        response = urlopen(request, timeout=25)
    except HTTPError as error:
        response = error
    with response:
        raw = response.read()
        # Neither login responses nor clinical/identity payloads are saved.
        data = json.loads(raw) if raw else {}
        route = re.sub(r"[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}", "{id}", path.split("?", 1)[0])
        evidence = {"service": service, "actor": actor or "anonymous", "method": method,
                    "path": route, "status": response.status,
                    "correlationId": response.headers.get("X-Correlation-ID")}
        if data.get("code"):
            evidence["code"] = data["code"]
        REPORT["requests"].append(evidence)
        allowed = (status,) if isinstance(status, int) else status
        check(response.status in allowed, str(evidence) + f" expected {allowed}")
        if service == "gateway":
            check(evidence["correlationId"] == correlation, "Gateway echoed the request correlation ID")
            check(not response.headers.get("Set-Cookie"), "Gateway response has no session cookie")
        if trace_id:
            check(data.get("meta", {}).get("traceId") == trace_id, "Hospital continued the supplied W3C trace")
            check(data.get("meta", {}).get("correlationId") == correlation,
                  "Hospital received the Gateway correlation ID")
            REPORT["evidence"]["propagatedTraceId"] = trace_id
        return data["data"] if data.get("data") is not None else data

def pg(sql, readonly=True):
    if readonly:
        sql = "BEGIN TRANSACTION READ ONLY;\n" + sql + "\nCOMMIT;"
    result = subprocess.run(COMPOSE + [
        "exec", "-T", "postgres", "psql", "-XqAt", "-F", "|", "-v", "ON_ERROR_STOP=1",
        "-U", "acceptance_hospital", "-d", "acceptance_hospital"
    ], input=sql, encoding="utf-8", capture_output=True, cwd=ROOT)
    if result.returncode:
        raise RuntimeError("Isolated PostgreSQL command failed: " + result.stderr.splitlines()[0])
    return result.stdout.strip()

def mysql(sql):
    result = subprocess.run(COMPOSE + ["exec", "-T", "mysql", "sh", "-ec",
        'MYSQL_PWD="$MYSQL_PASSWORD" exec mysql -N -B -h 127.0.0.1 -u "$MYSQL_USER" "$MYSQL_DATABASE"'
    ], input=sql, encoding="utf-8", capture_output=True, cwd=ROOT)
    if result.returncode:
        raise RuntimeError("Isolated MySQL command failed: " + result.stderr.splitlines()[0])
    return result.stdout.strip()

def config():
    for service in ("hospital", "user", "jwks"):
        for endpoint in ("/actuator/health", "/actuator/health/readiness"):
            check(call("GET", endpoint, service=service)["status"] == "UP", service + " health")
    for owner in ("user", "learning"):
        keys = call("GET", "/api/v1/jwks/" + owner, service="jwks")
        ids = [key["kid"] for key in keys["keys"]]
        check(bool(ids) and all("d" not in key for key in keys["keys"]), owner + " public JWKS")
        REPORT["evidence"][owner + "KeyIds"] = ids
    report_contract = call("GET", "/v3/api-docs", service="hospital")
    paths = report_contract["paths"]
    route_policy = Path(os.environ.get("STAGING_ROUTE_POLICY", ROOT / "springboot-gateway-api/src/main/resources/public-routes.txt"))
    hospital_policy = set()
    for line in route_policy.read_text(encoding="utf-8").splitlines():
        if line.startswith("hospital "):
            _, methods, path = line.split()
            hospital_policy.update((method.lower(), path) for method in methods.split(","))
    hospital_contract = {(method, path) for path, operations in paths.items()
                         if not path.startswith(H + "/technical/")
                         for method in operations if method in ("get", "post", "put", "patch", "delete")}
    check(hospital_policy == hospital_contract, "Gateway Hospital allowlist matches the public OpenAPI operations")
    REPORT["evidence"]["hospitalMigration"] = pg(
        "SELECT version FROM flyway_schema_history WHERE success ORDER BY installed_rank DESC LIMIT 1;")
    REPORT["evidence"]["userMigration"] = mysql(
        "SELECT version FROM flyway_schema_history WHERE success ORDER BY installed_rank DESC LIMIT 1;")
    expected = json.loads(os.environ.get("STAGING_MIGRATIONS", '{"postgres":{"latest":"29"},"mysql":{"latest":"2"}}'))
    check(REPORT["evidence"]["hospitalMigration"] == expected["postgres"]["latest"], "Hospital Flyway version")
    check(REPORT["evidence"]["userMigration"] == expected["mysql"]["latest"], "User Flyway version")
    return paths

def bootstrap_accounts():
    roles = {"admin": 5, "reception": 3, "cashier": 3, "room": 3, "doctor_a": 4,
             "doctor_b": 4, "performer": 3, "verifier": 3, "pharmacy": 3, "ordinary": 1}
    users = {}
    credentials = {}
    activation = {}
    session = {}
    for actor in roles:
        username = f"oa-{RUN}-{actor}"
        password = "Acceptance-" + secrets.token_hex(12) + "a9!"
        credentials[actor] = {"usernameOrEmail": username, "password": password}
        account = call("POST", "/auth/register", body={
            "username": username, "email": username + "@example.invalid", "password": password,
        }, status=(200, 201))
        users[actor] = str(UUID(account["id"]))
        activation[actor] = account["isActivated"]
    # Registration assigns only USER. User has no supported role assignment API.
    # Bootstrap the isolated admin directly, then activate every other account via User.
    role_sql = "\n".join(f"UPDATE users SET role = {role} WHERE id = '{users[actor]}';"
                         for actor, role in roles.items())
    mysql(role_sql + f"\nUPDATE users SET is_activated = 1 WHERE id = '{users['admin']}';")

    def login(actor):
        token = call("POST", "/auth/login", body=credentials[actor])
        TOKENS[actor] = token["accessToken"]
        if actor == "ordinary":
            session.update(token)

    login("admin")
    for actor in roles:
        if actor == "admin":
            continue
        if not activation[actor]:
            call("PATCH", "/admin/users/" + users[actor] + "/activation", "admin",
                 {"isActivated": True}, (200, 204), service="user")
        login(actor)
    call("GET", "/admin/users/" + users["doctor_a"], "admin", service="user")
    call("GET", "/internal/users/" + users["doctor_a"], "doctor_a", status=401, service="user")
    return users, session


def session_and_boundary(users, session):
    for path in ("/internal/users/" + users["doctor_a"], "/admin/users/" + users["doctor_a"] + "/private",
                 "/api/v1/jwks/user", "/api/v1/jwks/learning", "/actuator/health",
                 "/actuator/health/readiness", "/actuator/prometheus", "/v3/api-docs",
                 "/swagger-ui/index.html", H + "/technical/jwks", H + "/technical/users/" + users["doctor_a"]):
        result = call("GET", path, "admin", status=404)
        check(result["code"] == "GATEWAY_ROUTE_NOT_FOUND", "Gateway rejects private route")
    call("GET", O + "/rooms", "room", trace_id=uuid4().hex)
    rotated = call("POST", "/auth/refresh", body={"refreshToken": session["refreshToken"]})
    check(rotated["refreshToken"] != session["refreshToken"], "User rotated the refresh token")
    old = call("POST", "/auth/refresh", body={"refreshToken": session["refreshToken"]}, status=403)
    check(old["code"] == "AUTH_REFRESH_TOKEN_REVOKED", "User revoked the earlier refresh token")
    TOKENS["ordinary"] = rotated["accessToken"]
    logout = call("POST", "/auth/logout", "ordinary", {"refreshToken": rotated["refreshToken"]})
    check(logout["success"], "User confirmed logout")
    revoked = call("POST", "/auth/refresh", body={"refreshToken": rotated["refreshToken"]}, status=403)
    check(revoked["code"] == "AUTH_REFRESH_TOKEN_REVOKED", "User revoked the refresh session on logout")


def upstream_outage():
    try:
        subprocess.run(COMPOSE + ["stop", "hospital-api"], cwd=ROOT, check=True)
        error = call("GET", O + "/rooms", "room", status=502)
        check(error["code"] == "GATEWAY_UPSTREAM_UNAVAILABLE", "Gateway identifies a connectivity failure")
        denied = call("POST", "/auth/logout", body={"refreshToken": "unavailable-test"}, status=401)
        check(not denied, "User remains reachable while Hospital is stopped")
    finally:
        subprocess.run(COMPOSE + ["up", "-d", "--no-build", "--wait", "--wait-timeout", "120", "hospital-api"],
                       cwd=ROOT, check=True)
    call("GET", O + "/rooms", "room")

def fixture(users):
    admin = users["admin"]
    doctor_a, doctor_b = users["doctor_a"], users["doctor_b"]
    pg(f"""
        BEGIN;
        INSERT INTO doctors(external_user_id, license_authority, license_number, given_name)
        VALUES ('{doctor_a}', 'SYNTHETIC', '{RUN}-A', 'Acceptance {RUN} A'),
               ('{doctor_b}', 'SYNTHETIC', '{RUN}-B', 'Acceptance {RUN} B');
        INSERT INTO outpatient_rooms(code, name)
        VALUES ('OA-{RUN}-A', 'Acceptance Room A'), ('OA-{RUN}-B', 'Acceptance Room B');
        INSERT INTO outpatient_room_operator_assignments(room_id, staff_user_id, assigned_by_user_id)
        SELECT id, '{users["room"]}', '{admin}' FROM outpatient_rooms WHERE code LIKE 'OA-{RUN}-%';
        INSERT INTO outpatient_cashier_assignments(staff_user_id, assigned_by_user_id)
        VALUES ('{users["cashier"]}', '{admin}');
        INSERT INTO pharmacy_staff_assignments(staff_user_id, assigned_by_user_id)
        VALUES ('{users["pharmacy"]}', '{admin}');
        INSERT INTO ancillary_services(code, name, service_kind)
        VALUES ('OA-{RUN}-LAB', 'Synthetic acceptance laboratory service', 'lab');
        INSERT INTO ancillary_tariffs(service_id, effective_dates, price_vnd, recorded_by_user_id)
        SELECT id, daterange(DATE '2000-01-01', NULL), 60000, '{admin}'
        FROM ancillary_services WHERE code = 'OA-{RUN}-LAB';
        INSERT INTO ancillary_staff_assignments(service_id, staff_user_id, can_verify, assigned_by_user_id)
        SELECT id, '{users["performer"]}'::uuid, false, '{admin}'::uuid FROM ancillary_services
        WHERE code = 'OA-{RUN}-LAB'
        UNION ALL
        SELECT id, '{users["verifier"]}'::uuid, true, '{admin}'::uuid FROM ancillary_services
        WHERE code = 'OA-{RUN}-LAB';
        INSERT INTO diagnosis_codes(coding_system, system_version, code, description)
        VALUES ('SYNTHETIC', '1', 'OA-{RUN}-DX', 'Synthetic acceptance diagnosis');
        WITH category AS (
            INSERT INTO medication_categories(code, name)
            VALUES ('OA-{RUN}', 'Synthetic acceptance medication group') RETURNING id
        )
        INSERT INTO medications(category_id, code, generic_name, dosage_form, strength)
        SELECT id, 'OA-{RUN}-IN', 'Synthetic stocked item', 'tablet', 'Fixture only' FROM category
        UNION ALL
        SELECT id, 'OA-{RUN}-OUT', 'Synthetic unavailable item', 'tablet', 'Fixture only' FROM category;
        COMMIT;
    """, readonly=False)

    rooms = call("GET", O + "/rooms?size=100", "reception")["items"]
    room_ids = {row["code"][-1]: row["id"] for row in rooms if row["code"].startswith("OA-" + RUN)}
    doctors = call("GET", H + "/doctors?name=Acceptance%20" + RUN, "room")["items"]
    doctor_ids = {row["displayName"][-1]: row["id"] for row in doctors}
    check(set(room_ids) == {"A", "B"}, "Both room IDs can be discovered")
    check(set(doctor_ids) == {"A", "B"}, "Live User doctor eligibility lookup")

    today = datetime.now(timezone(timedelta(hours=7))).date().isoformat()
    sched = O + "/scheduling"
    department = call("POST", sched + "/departments", "admin",
                      {"code": "OA-" + RUN, "name": "Acceptance Department"}, 201)["id"]
    shift = call("POST", sched + "/shifts", "admin",
                 {"code": "OA-" + RUN, "name": "Acceptance Clinic"}, 201)["id"]
    for room, room_id in room_ids.items():
        call("PUT", sched + f"/rooms/{room_id}/department", "admin",
             {"departmentId": department}, (200, 204))
        call("PUT", sched + f"/doctors/{doctor_ids[room]}/departments/{department}",
             "admin", status=204)
        call("POST", sched + "/assignments", "admin", {
            "date": today, "shiftId": shift, "roomId": room_id, "doctorId": doctor_ids[room]
        }, 201)
        listed = call("GET", sched + f"/assignments?date={today}&shiftId={shift}&roomId={room_id}",
                      "room")
        check(any(row["doctorId"] == doctor_ids[room] for row in items(listed)),
              "Schedule discovery")
    if pg("SELECT count(*) FROM examination_rates WHERE payment_category = 'service';") == "0":
        call("POST", O + "/examination-rates", "admin",
             {"paymentCategory": "SERVICE", "effectiveFrom": today, "unitPriceVnd": 44000}, 201)
    diagnoses = call("GET", H + "/diagnosis-codes?page=0&size=50", "doctor_a")
    diagnosis = next(item["id"] for item in items(diagnoses) if item["code"] == f"OA-{RUN}-DX")
    med = call("GET", O + "/medications?size=100", "doctor_a")
    medications = {row["code"].split("-")[-1]: row["id"] for row in items(med)
                   if row["code"].startswith("OA-" + RUN)}
    services = call("GET", O + "/ancillary/catalog?size=100", "doctor_a")
    lab = next(item["id"] for item in items(services) if item["code"] == f"OA-{RUN}-LAB")
    for medication in medications.values():
        call("PUT", P + "/catalog/" + medication, "admin",
             {"stockUnit": "tablet", "unitPriceVnd": 1500})
    receipt = call("POST", P + "/catalog/" + medications["IN"] + "/stock-receipts", "admin",
                   {"requestId": new_id(), "lotNumber": "OA-" + RUN,
                    "expiresOn": "2099-01-01", "quantity": 20}, 201)
    return room_ids, doctor_ids, diagnosis, medications, lab, receipt["lotId"]

def items(data):
    return data["items"] if isinstance(data, dict) else data

class Workflow:
    def __init__(self, fixture_ids):
        self.rooms, self.doctors, self.diagnosis, self.medications, self.lab, self.lot = fixture_ids
        self.doctor_visits = {}

    @staticmethod
    def cashier_visit(mrn, action, expected_visit):
        lookup = call("POST", CASHIER_LOOKUP, "cashier", {"medicalRecordNumber": mrn})
        visit, = [item for item in items(lookup) if action in item["actions"]]
        check(visit["visitId"] == expected_visit, "Cashier independently discovered the correct visit")
        check("medicalRecordNumber" not in visit and "patientId" not in visit,
              "Cashier lookup returns operational fields only")
        return O + "/visits/" + visit["visitId"]

    def intake(self, rooms):
        reception = O + "/reception"
        issue = call("POST", reception + "/tickets", "reception",
                     {"requestId": new_id(), "queue": "NON_BHYT"}, 201)
        waiting = call("GET", reception + "/tickets?queue=NON_BHYT", "reception")
        check(any(ticket["id"] == issue["id"] for ticket in items(waiting)),
              "Reception discovers the issued number in the lane")
        called = call("POST", reception + "/calls", "reception",
                      {"requestId": new_id(), "queue": "NON_BHYT"})
        check(called["id"] == issue["id"] and called["status"] == "serving", "Reception claim")
        ticket = reception + "/tickets/" + called["id"]
        # A known synthetic chart number represents the number presented by the patient.
        # The test does not copy the MRN or any ID into operator discovery from another response.
        mrn = "OA-" + RUN + "-" + uuid4().hex[:10]
        patient = call("POST", H + "/patients", "reception",
                       {"medicalRecordNumber": mrn, "givenName": "Synthetic"}, 201)
        looked_up = call("POST", ticket + "/patient-lookup", "reception",
                         {"type": "MRN", "value": mrn})
        check(looked_up["id"] == patient["id"], "Supported MRN lookup")
        registered = call("POST", ticket + "/visit", "reception",
                          {"patientId": patient["id"], "paymentCategory": "SERVICE",
                           "roomIds": [self.rooms[room] for room in rooms]}, 201)
        visit = self.cashier_visit(mrn, "REVIEW_EXAMINATION_PAYMENT", registered["id"])
        check(not items(call("POST", PHARMACY_LOOKUP, "pharmacy", {"medicalRecordNumber": mrn})),
              "Unpaid visit is hidden from pharmacy lookup")
        quote = call("GET", visit, "cashier")
        check(quote["quote"]["amountVnd"] == 44000 * len(rooms), "Original examination pricing")
        paid = call("POST", visit + "/examination-payment", "cashier",
                    {"quoteToken": quote["quote"]["token"], "method": "CASH"}, 201, key=new_id())
        check(paid["intakeStatus"] == "paid", "Paid intake")
        check(call("GET", ticket, "reception")["status"] == "served", "Reception slot released")
        return dict(paid, presentedMrn=mrn)

    def open(self, paid, room):
        doctor = "doctor_" + room.lower()
        room_id = self.rooms[room]
        route = O + "/rooms/" + room_id
        queue = call("GET", route + "/tickets", "room")
        paid_room = next(row for row in paid["rooms"] if row["room"]["id"] == room_id)
        check(any(ticket["id"] == paid_room["ticketId"] for ticket in items(queue)),
              "Room staff discover the patient waiting")
        called = call("POST", route + "/calls", "room", {"requestId": new_id()})
        check(called["id"] == paid_room["ticketId"], "Operator called the correct room ticket")
        current = call("GET", route + "/tickets/current", "room")
        check(current["id"] == called["id"], "Current room work discovered")
        encounter = called["encounterId"]
        progress = self.progress(paid, encounter, "room")
        path = O + "/room-encounters/" + encounter
        call("PUT", path + "/physician", "room",
             {"doctorId": self.doctors[room], "expectedUpdatedAt": progress["updatedAt"]})
        call("POST", path + "/arrival", "room")
        discovered, = [item for item in items(call("GET", ASSIGNED_ROOMS, doctor))
                       if item["status"] == "arrived"]
        check(discovered["encounterId"] == encounter and discovered["ticket"]["id"] == called["id"],
              "Assigned doctor independently discovers the arrived managed room")
        encounter = discovered["encounterId"]
        self.doctor_visits[encounter] = discovered["ticket"]["visitId"]
        started = call("POST", self.room(encounter) + "/start", doctor)
        check(started["status"] == "in_progress", "Physician starts assigned room")
        active = items(call("GET", ASSIGNED_ROOMS, doctor))
        check(any(row["encounterId"] == encounter and row["status"] == "in_progress"
                  for row in active), "Doctor worklist includes the active managed room")
        legacy = items(call("GET", H + "/encounters/assigned?status=in_progress", doctor))
        check(all(row["id"] != encounter for row in legacy), "Legacy queue contract is preserved")
        other = "doctor_b" if doctor == "doctor_a" else "doctor_a"
        other_rooms = items(call("GET", ASSIGNED_ROOMS, other))
        check(all(row["encounterId"] != encounter for row in other_rooms),
              "Other doctor cannot discover this managed room")
        call("GET", H + "/encounters/" + encounter + "/notes", other, status=404)
        return encounter, discovered["ticket"]["id"], started["startedAt"]

    def progress(self, paid, encounter, actor):
        result = call("GET", self.visit(paid) + "/progress", actor)
        return next(room for room in result["rooms"] if room["encounterId"] == encounter)

    def skip(self, paid, room):
        encounter = next(row["encounterId"] for row in paid["rooms"]
                         if row["room"]["id"] == self.rooms[room])
        skipped = call("POST", self.room(encounter) + "/skip", "room",
                       {"reason": "Synthetic patient declined the unvisited room."})
        check(skipped["status"] == "skipped" and skipped["ticket"]["status"] == "cancelled"
              and not skipped.get("startedAt"), "Pre-care skip")
        return encounter

    def note(self, encounter, doctor, kind):
        chart = H + "/encounters/" + encounter
        note = call("POST", chart + "/notes", doctor,
                    {"type": kind, "content": "Synthetic acceptance note."}, 201)
        signed = call("POST", chart + "/notes/" + note["id"] + "/signature", doctor,
                      {"expectedRevision": note["revision"]})
        check(signed["status"] == "signed", kind + " note signed")

    def chart(self, encounter, doctor):
        chart = H + "/encounters/" + encounter
        self.note(encounter, doctor, "assessment")
        call("POST", chart + "/diagnoses", doctor,
             {"diagnosisCodeId": self.diagnosis, "primary": True}, 201)
        call("PUT", chart + "/conclusion", doctor, {"conclusion": "Synthetic room assessment."})

    def prescription(self, encounter, doctor, lines):
        path = self.room(encounter) + "/prescriptions"
        draft = call("POST", path, doctor, {"requestId": new_id(), "items": [
            {"medicationId": self.medications[code], "dosage": "Synthetic entry",
             "administrationRoute": "Synthetic route", "frequency": "Synthetic frequency",
             "quantity": quantity, "quantityUnit": "tablet"} for code, quantity in lines
        ]}, 201)
        signed = call("POST", path + "/" + draft["id"] + "/signature", doctor,
                      {"expectedRevision": draft["revision"]})
        check(signed["status"] == "signed", "Prescription signed")
        return draft["id"]

    def complete(self, encounter, doctor):
        complete = call("POST", self.room(encounter) + "/completion", doctor)
        check(complete["status"] == "completed" and complete["ticket"]["status"] == "served",
              "Completed room and ticket")

    def order(self, encounter, required=True):
        return call("POST", self.room(encounter) + "/ancillary-orders", "doctor_a",
                    {"serviceId": self.lab, "clinicalRequest": "Synthetic laboratory request.",
                     "required": required}, 201, key=new_id())["order"]["id"]

    def approve(self, paid, order, deposit, defer=False, required=True):
        visit = self.cashier_visit(paid["presentedMrn"], "REVIEW_ANCILLARY_FINANCE", paid["id"])
        finance = call("GET", visit + "/ancillary-finance", "cashier")
        selected, = [row for row in finance["orders"] if row["required"] is required]
        check(selected["id"] == order and selected["estimatedPatientPayVnd"] == 60000,
              "Cashier discovers the order and 60,000 VND proposal")
        approval = {"expectedRevision": finance["revision"], "orderIds": [selected["id"]],
                    "receivedVnd": deposit}
        if deposit != 60000:
            approval["cashierExplanation"] = "Synthetic agreed advance and deferred balance."
        if defer:
            approval["deferToSettlement"] = True
        approved = call("POST", visit + "/ancillary-authorizations", "cashier",
                        approval, 201, key=new_id())
        check(approved["orders"][0]["patientPayVnd"] == 60000, "Confirmed service tariff")
        return approved

    @staticmethod
    def granted_service(actor):
        grants = call("GET", SERVICE_GRANTS, actor)
        grant, = [row for row in grants if row["code"] == "OA-" + RUN + "-LAB"]
        check(grant["canVerify"] == (actor == "verifier"), "Grant describes verifier permissions")
        return O + "/ancillary/services/" + grant["serviceId"]

    def claim(self, order, required=True):
        service = self.granted_service("performer")
        scope = service + "/worklist"
        worklist = call("GET", scope, "performer")
        selected, = [row["order"] for row in items(worklist) if row["order"]["required"] is required]
        check(selected["id"] == order, "Performer discovers assigned-service work")
        work = service + "/orders/" + selected["id"]
        call("POST", work + "/start", "performer")
        return work

    def begin(self, work):
        response = call("POST", work + "/work-start", "performer")
        check(response["order"]["stage"] == "work_started"
              and "workStartedAt" in response["order"], "Actual work start")

    def perform_verify(self, encounter, order, work):
        performed = call("POST", work + "/performance", "performer")
        replay = call("POST", work + "/performance", "performer")
        check(performed["order"]["performedAt"] == replay["order"]["performedAt"],
              "Performance retry preserves original record")
        call("PUT", work + "/result-draft", "performer",
             {"expectedRevision": 0, "numericValue": 13.4, "unit": "g/dL"})
        verifier_service = self.granted_service("verifier")
        verifier_work = call("GET", verifier_service + "/worklist", "verifier")
        selected, = [row["order"] for row in items(verifier_work)
                     if row["order"]["stage"] == "awaiting_verification"]
        check(selected["id"] == order, "Verifier discovers pending result")
        verify_path = verifier_service + "/orders/" + selected["id"]
        draft = call("GET", verify_path + "/results", "verifier")["draft"]
        result = call("POST", verify_path + "/result-verification", "verifier",
                      {"draftId": draft["id"]})
        visit = O + "/visits/" + self.doctor_visits[encounter]
        readback = call("GET", visit + f"/room-encounters/{encounter}/ancillary-orders/"
                        + order + "/results", "doctor_a")
        check(result["revision"] == 1 and readback["current"]["values"]["numericValue"] == 13.4,
              "Ordering physician reads the verified electronic result")

    def sign(self, paid, encounter, doctor, clinical="completed_care"):
        rooms = items(call("GET", ASSIGNED_ROOMS, doctor))
        assigned, = [row for row in rooms if row["status"] in ("completed", "left_during_care")]
        check(assigned["encounterId"] == encounter and assigned["ticket"]["visitId"] == paid["id"],
              "Doctor rediscovers finalization from managed worklist")
        visit = O + "/visits/" + assigned["ticket"]["visitId"]
        review = call("GET", visit + "/finalization-review", doctor)
        check(review["canFinalize"] and review["responsibleEncounterId"] == encounter
              and review["responsibleDoctorId"] == self.doctors[doctor[-1].upper()], "Correct signer")
        signed = call("POST", visit + "/finalization", doctor,
                      {"requestId": new_id(), "reviewToken": review["reviewToken"],
                       "conclusion": "Synthetic clinical review and outstanding follow-up."}, 201)
        persisted = call("GET", visit + "/finalization", doctor)
        check(signed["clinicalOutcome"] == clinical and persisted == signed, "Signed record readback")
        return signed

    def settle(self, paid, expected, administrative=False, require_movement=False):
        visit = self.cashier_visit(paid["presentedMrn"], "REVIEW_SETTLEMENT", paid["id"])
        review = call("GET", visit + "/settlement-review", "cashier")
        check(review["status"] == "ready_for_settlement", "Cashier can review signed or administrative visit")
        breakdown = review["breakdown"]
        for name, amount in expected.items():
            check(breakdown[name] == amount, "Unexpected settlement amount: " + name)
        check(review["movementConfirmationRequired"] is require_movement,
              "Cashier movement confirmation requirement")
        request = {"requestId": new_id(), "reviewToken": review["reviewToken"]}
        if administrative:
            request["administrativeReason"] = "Synthetic patient skipped all rooms before care."
        if require_movement:
            error = call("POST", visit + "/settlement", "cashier", request, 409)
            check(error["code"] == "OUTPATIENT_SETTLEMENT_MOVEMENT_REQUIRED", "Cashier must confirm cash")
            check(self.ledger(paid)["settlements"] == 0
                  and not self.ledger(paid)["balancing"], "Absent patient leaves no fictitious movement")
            request["movementConfirmed"] = True
        settled = call("POST", visit + "/settlement", "cashier", request, 201)
        posted = self.ledger(paid)
        replay = call("POST", visit + "/settlement", "cashier", request)
        check(replay == settled, "Cashier confirmation replay returns the same settlement")
        check(posted["settlements"] == 1 and self.ledger(paid) == posted,
              "Settlement replay does not change the ledger")
        check(not items(call("POST", CASHIER_LOOKUP, "cashier",
                             {"medicalRecordNumber": paid["presentedMrn"]})),
              "Settled visit leaves the cashier work lookup")
        return settled

    def ledger(self, paid):
        visit_id = paid["id"]
        return json.loads(pg(f"""
            SELECT jsonb_build_object(
                'money', (SELECT coalesce(jsonb_object_agg(kind, counts), '{{}}'::jsonb)
                    FROM (SELECT kind, jsonb_build_array(count(*), sum(amount_vnd)) AS counts
                          FROM outpatient_money_movements WHERE visit_id = '{visit_id}' GROUP BY kind) m),
                'charges', (SELECT count(*) FROM outpatient_charges WHERE visit_id = '{visit_id}'),
                'settlements', (SELECT count(*) FROM outpatient_settlements WHERE visit_id = '{visit_id}'),
                'balancing', (SELECT count(*) FROM outpatient_money_movements WHERE visit_id = '{visit_id}'
                    AND kind IN ('settlement_refund','settlement_collection')),
                'finalizations', (SELECT count(*) FROM outpatient_finalizations WHERE visit_id = '{visit_id}'),
                'examinationAllocations', (SELECT count(*) FROM outpatient_examination_payment_items
                    WHERE visit_id = '{visit_id}'),
                'stock', (SELECT on_hand FROM pharmacy_stock_lots WHERE id = '{self.lot}'),
                'pharmacyMovements', (SELECT count(*) FROM pharmacy_stock_movements m
                    JOIN pharmacy_sales s ON s.id = m.sale_id WHERE s.visit_id = '{visit_id}'),
                'sales', (SELECT count(*) FROM pharmacy_sales WHERE visit_id = '{visit_id}')
            );
        """))

    @staticmethod
    def visit(paid):
        return O + "/visits/" + paid["id"]

    @staticmethod
    def room(encounter):
        return O + "/room-encounters/" + encounter

    def main(self):
        paid = self.intake(["A", "B"])
        encounter_a, ticket_a, started_a = self.open(paid, "A")
        self.note(encounter_a, "doctor_a", "patient_report")
        self.chart(encounter_a, "doctor_a")
        first_rx = self.prescription(encounter_a, "doctor_a", [("IN", 2)])
        order = self.order(encounter_a)
        approval = self.approve(paid, order, 75000)
        check(approval["receivedVnd"] == 75000, "Agreed deposit received once")
        paused = call("POST", self.room(encounter_a) + "/pause", "doctor_a", {"orderIds": [order]})
        check(paused["status"] == "paused" and paused["ticket"]["id"] == ticket_a
              and paused["awaitedResults"]["pendingOrderIds"] == [order], "Pause retains identity")
        encounter_b, _, _ = self.open(paid, "B")
        self.chart(encounter_b, "doctor_b")
        second_rx = self.prescription(encounter_b, "doctor_b", [("IN", 3), ("OUT", 1)])
        self.complete(encounter_b, "doctor_b")
        work = self.claim(order)
        self.begin(work)
        self.perform_verify(encounter_a, order, work)
        waiting, = [room for room in items(call("GET", ASSIGNED_ROOMS, "doctor_a"))
                    if room["status"] == "paused"]
        check(waiting["encounterId"] == encounter_a and waiting["awaitedResults"]["readyToResume"],
              "Verified result makes original room ready to resume")
        resumed = call("POST", self.room(waiting["encounterId"]) + "/resume", "doctor_a")
        check(resumed["encounterId"] == encounter_a and resumed["ticket"]["id"] == ticket_a
              and resumed["startedAt"] == started_a and resumed["ticket"]["status"] == "serving",
              "A resumes its original room encounter, ticket and start")
        self.complete(encounter_a, "doctor_a")

        other_review = call("GET", self.visit(paid) + "/finalization-review", "doctor_b")
        check(not other_review["canFinalize"], "B cannot sign after A completed latest")
        cashier_visit = self.cashier_visit(paid["presentedMrn"], "REVIEW_SETTLEMENT", paid["id"])
        unsigned = call("GET", cashier_visit + "/settlement-review", "cashier")
        check(unsigned["status"] == "awaiting_clinical_signature", "Cashier waits for signer")
        check(not items(call("POST", PHARMACY_LOOKUP, "pharmacy",
                             {"medicalRecordNumber": paid["presentedMrn"]})),
              "Signed prescriptions do not expose an unsettled visit in pharmacy lookup")
        call("GET", self.pharmacy_prescriptions(paid["id"]), "pharmacy", status=409)
        signed = self.sign(paid, encounter_a, "doctor_a")
        check(sum(len(room["prescriptions"]) for room in signed["evidence"]["clinical"]) == 2,
              "Both signed prescriptions retained")
        self.settle(paid, {"examinationPaidVnd": 88000, "examinationRefundVnd": 0,
                           "ancillaryPatientChargesVnd": 60000, "ancillaryDepositsVnd": 75000,
                           "balanceVnd": -15000})
        ledger = self.ledger(paid)
        check(ledger["money"] == {"examination_payment": [1, 88000],
                                  "ancillary_deposit": [1, 75000], "settlement_refund": [1, 15000]}
              and ledger["charges"] == 1 and ledger["examinationAllocations"] == 2,
              "One examination payment, deposit, ancillary charge, and exact refund")
        REPORT["evidence"]["mainCashierLedger"] = ledger
        return paid, first_rx, second_rx

    def purchase(self, paid, first_rx, second_rx):
        path = self.pharmacy(paid)
        before = self.ledger(paid)
        prescriptions = items(call("GET", path, "pharmacy"))
        check({row["prescriptionId"]: row["purchaseStatus"] for row in prescriptions}
              == {first_rx: "available", second_rx: "available"}, "Pharmacy discovers both signed prescriptions")
        selected, = [row for row in prescriptions if len(row["items"]) == 1]
        check(selected["prescriptionId"] == first_rx, "Selected prescription came from pharmacy list")
        rx = path + "/" + selected["prescriptionId"]
        quote = call("GET", rx + "/review", "pharmacy")
        check(quote["canPurchase"] and quote["totalVnd"] == 3000, "Server-priced entire prescription")
        request = {"requestId": new_id(), "reviewToken": quote["reviewToken"]}
        receipt = call("POST", rx + "/sale", "pharmacy", request, 201)
        posted = self.ledger(paid)
        check(receipt["paidVnd"] == 3000 and len(receipt["items"]) == 1
              and bool(receipt["paymentReference"]), "Receipt confirms full local payment")
        check(call("GET", rx + "/sale", "pharmacy") == receipt
              and call("POST", rx + "/sale", "pharmacy", request) == receipt,
              "Receipt readback and purchase retry")
        after = self.ledger(paid)
        check(after == posted and after["sales"] == 1 and after["pharmacyMovements"] == 1
              and before["stock"] - after["stock"] == 2 and before["money"] == after["money"]
              and before["settlements"] == after["settlements"], "One sale and stock deduction")
        prescriptions = items(call("GET", path, "pharmacy"))
        check({row["prescriptionId"]: row["purchaseStatus"] for row in prescriptions}
              == {first_rx: "dispensed", second_rx: "available"}, "Unpurchased prescription is still available")
        REPORT["evidence"]["mainAfterPharmacy"] = after

    def insufficient(self, paid=None, prescription=None):
        if paid is None:
            paid = self.intake(["A"])
            encounter, _, _ = self.open(paid, "A")
            self.chart(encounter, "doctor_a")
            prescription = self.prescription(encounter, "doctor_a", [("IN", 3), ("OUT", 1)])
            self.complete(encounter, "doctor_a")
            self.sign(paid, encounter, "doctor_a")
            self.settle(paid, {"balanceVnd": 0})
        path = self.pharmacy(paid)
        selected, = [item for item in items(call("GET", path, "pharmacy")) if len(item["items"]) == 2]
        check(selected["prescriptionId"] == prescription and selected["purchaseStatus"] == "available",
              "Two-item prescription with one shortage is discoverable")
        rx = path + "/" + selected["prescriptionId"]
        before = self.ledger(paid)
        quote = call("GET", rx + "/review", "pharmacy")
        check(not quote["canPurchase"] and len(quote["blockers"]) == 1
              and quote["blockers"][0]["code"] == "PHARMACY_INSUFFICIENT_STOCK", "Single item stock blocker")
        rejected = call("POST", rx + "/sale", "pharmacy",
                        {"requestId": new_id(), "reviewToken": quote["reviewToken"]}, 409)
        check(rejected["code"] == "PHARMACY_ITEMS_UNAVAILABLE", "Atomic pharmacy rejection")
        call("GET", rx + "/sale", "pharmacy", status=404)
        check(self.ledger(paid) == before, "Rejected purchase did not change payment, stock or dispensing")
        REPORT["evidence"]["shortage"] = {"itemCount": 2, "blockedItems": 1,
                                          "stockBeforeAndAfter": before["stock"]}

    def skip_last(self):
        paid = self.intake(["A", "B"])
        encounter, _, _ = self.open(paid, "A")
        self.chart(encounter, "doctor_a")
        self.complete(encounter, "doctor_a")
        skipped = self.skip(paid, "B")
        self.sign(paid, encounter, "doctor_a")
        settled = self.settle(paid, {"examinationPaidVnd": 88000,
                                     "examinationRefundVnd": 44000, "balanceVnd": -44000})
        refundable = [row for row in settled["breakdown"]["allocations"] if row["refundableVnd"] > 0]
        check(len(refundable) == 1 and refundable[0]["encounterId"] == skipped
              and refundable[0]["collectedVnd"] == 44000 == refundable[0]["refundableVnd"],
              "Only B's original allocation was refunded")
        REPORT["evidence"]["skipLast"] = self.ledger(paid)

    def skip_all(self):
        paid = self.intake(["A", "B"])
        self.skip(paid, "A")
        self.skip(paid, "B")
        outcome = self.settle(paid, {"examinationPaidVnd": 88000,
                                     "examinationRefundVnd": 88000, "balanceVnd": -88000},
                              administrative=True)
        ledger = self.ledger(paid)
        check(outcome["closureType"] == "administrative" and ledger["finalizations"] == 0
              and ledger["money"]["settlement_refund"] == [1, 88000],
              "Administrative closure refunded both room fees without a clinical signature")
        check(not items(call("POST", PHARMACY_LOOKUP, "pharmacy",
                             {"medicalRecordNumber": paid["presentedMrn"]})),
              "Settled visit without signed prescriptions is hidden from pharmacy lookup")
        REPORT["evidence"]["skipAll"] = ledger

    def departure(self):
        paid = self.intake(["A"])
        encounter, ticket, original_start = self.open(paid, "A")
        self.note(encounter, "doctor_a", "patient_report")
        started = self.order(encounter)
        refused = self.order(encounter, required=False)
        self.approve(paid, started, 16000, defer=True)
        self.approve(paid, refused, 0, defer=True, required=False)
        work = self.claim(started)
        self.begin(work)
        self.claim(refused, required=False)
        path = self.room(encounter)
        call("POST", path + "/pause", "doctor_a", {"orderIds": [started]})
        departure = {"reason": "Synthetic patient left while awaiting a result.",
                     "clinicalNote": "Initial report reviewed. Assessment and follow-up remain incomplete."}
        call("POST", path + "/departure", "room", departure, 403)
        call("POST", path + "/departure", "doctor_b", departure, 404)
        result = call("POST", path + "/departure", "doctor_a", departure)
        check(result["status"] == "left_during_care" and result["startedAt"] == original_start
              and result["ticket"]["id"] == ticket and result["ticket"]["status"] == "cancelled",
              "Departure leaves original clinical start and cancels the ticket")
        visit = self.visit(paid)
        review = call("GET", visit + "/finalization-review", "doctor_a")
        actions = {blocker.get("action") for blocker in review["blockers"]}
        check({"record_refusal_and_cancel", "complete_performance"} <= actions
              and not review["canFinalize"], "Explicit ancillary dispositions block signature")
        call("POST", path + f"/ancillary-orders/{refused}/cancel", "doctor_a",
             {"reason": "Synthetic refusal before work began."})
        call("POST", path + f"/ancillary-orders/{started}/cancel", "doctor_a",
             {"reason": "Synthetic invalid cancellation attempt."}, 409)
        self.perform_verify(encounter, started, work)
        completed = self.sign(paid, encounter, "doctor_a", "incomplete_care")
        room = completed["evidence"]["rooms"][0]
        check(room["status"] == "left_during_care" and room["departureNote"] == departure["clinicalNote"]
              and not completed["evidence"]["clinical"][0]["activeDiagnosisIds"],
              "Incomplete care is signed without a fabricated diagnosis")
        self.settle(paid, {"examinationPaidVnd": 44000, "examinationRefundVnd": 0,
                           "ancillaryPatientChargesVnd": 60000, "ancillaryDepositsVnd": 16000,
                           "balanceVnd": 44000}, require_movement=True)
        ledger = self.ledger(paid)
        check(ledger["charges"] == 1 and ledger["money"]["settlement_collection"] == [1, 44000],
              "Only started work was charged and the actual collection posts once")
        REPORT["evidence"]["departure"] = ledger

    def access(self, paid):
        call("GET", O + "/rooms", status=401)
        call("GET", O + "/rooms", "ordinary", status=403)
        lookup = {"medicalRecordNumber": paid["presentedMrn"]}
        for route, unassigned in ((CASHIER_LOOKUP, "reception"), (PHARMACY_LOOKUP, "cashier")):
            call("POST", route, body=lookup, status=401)
            call("POST", route, "ordinary", lookup, 403)
            call("POST", route, unassigned, lookup, 403)
        call("GET", ASSIGNED_ROOMS, status=401)
        call("GET", ASSIGNED_ROOMS, "room", status=403)
        call("GET", SERVICE_GRANTS, status=401)
        call("GET", SERVICE_GRANTS, "ordinary", status=403)
        check(call("GET", SERVICE_GRANTS, "room") == [], "Unassigned staff receive no grants")
        call("GET", self.visit(paid) + "/settlement-review", "reception", status=403)
        call("GET", self.pharmacy_prescriptions(paid["id"]), "cashier", status=403)
        service = self.granted_service("performer")
        call("GET", service + "/worklist", "room", status=403)
        call("GET", O + "/ancillary/catalog", "performer", status=403)

    def discovery_boundaries(self, paid, routes):
        for method, path in (("post", CASHIER_LOOKUP), ("post", PHARMACY_LOOKUP),
                             ("get", ASSIGNED_ROOMS), ("get", SERVICE_GRANTS)):
            check(method in routes.get(path, {}), "Discovery entry point is in live OpenAPI")
        for route, actor in ((CASHIER_LOOKUP, "cashier"), (PHARMACY_LOOKUP, "pharmacy")):
            check(items(call("POST", route, actor, {"medicalRecordNumber": "OA-UNKNOWN"})) == [],
                  "Unknown MRN returns an empty page")
            call("POST", route, actor, {"medicalRecordNumber": 1234}, 400)
            call("POST", route, actor, {"medicalRecordNumber": "OA-UNKNOWN", "size": 0}, 400)
        pharmacy_rows = items(call("POST", PHARMACY_LOOKUP, "pharmacy",
                                   {"medicalRecordNumber": paid["presentedMrn"], "size": 1}))
        check(len(pharmacy_rows) == 1, "Bounded pharmacy lookup")
        check(items(call("POST", PHARMACY_LOOKUP, "pharmacy",
                         {"medicalRecordNumber": paid["presentedMrn"],
                          "after": pharmacy_rows[0]["visitId"], "size": 1})) == [],
              "Pharmacy cursor advances past the selected visit")
        grants = call("GET", SERVICE_GRANTS + "?size=1", "performer")
        check(len(grants) == 1 and call("GET", SERVICE_GRANTS + "?size=1&after="
              + grants[0]["serviceId"], "performer") == [], "Grant list uses service UUID pagination")
        check(items(call("GET", ASSIGNED_ROOMS, "doctor_a")) == [],
              "Signed and settled work leaves the active managed worklist")
        REPORT["evidence"]["discoveryRoutes"] = [CASHIER_LOOKUP, ASSIGNED_ROOMS,
                                                SERVICE_GRANTS, PHARMACY_LOOKUP]

    def pharmacy(self, paid):
        results = call("POST", PHARMACY_LOOKUP, "pharmacy", {
            "medicalRecordNumber": paid["presentedMrn"]
        })
        visit, = items(results)
        check(visit["visitId"] == paid["id"] and bool(visit["settledAt"]),
              "Pharmacist discovers the correct settled visit by exact MRN")
        return self.pharmacy_prescriptions(visit["visitId"])

    @staticmethod
    def pharmacy_prescriptions(visit_id):
        return P + "/visits/" + visit_id + "/prescriptions"

def save():
    report_path = Path(os.environ.get("STAGING_GATEWAY_REPORT", ARTIFACTS / ("results-" + RUN + ".json")))
    report_path.write_text(json.dumps(REPORT, indent=2), encoding="utf-8")

def scenario(name, action):
    try:
        result = action()
        REPORT["checks"][name] = {"status": "PASS"}
        print("PASS " + name, flush=True)
        return result
    except Exception as error:
        REPORT["checks"][name] = {"status": "FAIL", "errorType": type(error).__name__}
        print("FAIL " + name, flush=True)
        if "STAGING_COMPOSE" not in os.environ or os.environ.get("STAGING_DEBUG") == "1":
            traceback.print_exc()
        return None
    finally:
        save()

def main():
    routes = scenario("serviceHealthJwksMigrations", config)
    if routes is None:
        return 1
    accounts = scenario("realLoginAndSetup", bootstrap_accounts)
    if accounts is None:
        return 1
    users, session = accounts
    fixture_ids = scenario("isolatedHospitalFixtures", lambda: fixture(users))
    if fixture_ids is None:
        return 1
    scenario("sessionPrivateRoutesAndTrace", lambda: session_and_boundary(users, session))
    workflow = Workflow(fixture_ids)
    main_result = scenario("mainClinicalAndCashierJourney", workflow.main)
    if main_result is None:
        REPORT["checks"]["pharmacyPurchaseAndReplay"] = {
            "status": "BLOCKED", "reason": "Main journey did not return settled prescriptions."
        }
    else:
        scenario("pharmacyPurchaseAndReplay", lambda: workflow.purchase(*main_result))
    scenario("skipLastRoom", workflow.skip_last)
    scenario("skipAllRooms", workflow.skip_all)
    scenario("departureAfterCareStarts", workflow.departure)
    scenario("insufficientPharmacyStock",
             lambda: workflow.insufficient(main_result[0], main_result[2])
             if main_result else workflow.insufficient())
    if main_result:
        scenario("authorization", lambda: workflow.access(main_result[0]))
        scenario("independentOperatorDiscovery", lambda: workflow.discovery_boundaries(main_result[0], routes))
    else:
        scenario("authorizationWithoutVisit", lambda: (
            call("GET", O + "/rooms", status=401),
            call("GET", O + "/rooms", "ordinary", status=403),
            call("GET", O + f"/ancillary/services/{workflow.lab}/worklist", "room", status=403)))
    scenario("upstreamUnavailableAndRecovery", upstream_outage)
    save()
    return 0 if all(check["status"] == "PASS" for check in REPORT["checks"].values()) else 1

if __name__ == "__main__":
    sys.exit(main())



