from pathlib import Path
from uuid import UUID
import json
import secrets
import sys

here = Path(__file__).resolve().parent
sys.path.insert(0, str(here.parent / "gateway"))
import acceptance as a

cmd = sys.argv[1]
if cmd == "setup":
    actors = {"admin":5, "reception":3, "room":3, "cashier":3, "pharmacy":3,
              "doctor_a":4, "doctor_b":4, "performer":3, "verifier":3,
              "patient_a":2, "patient_b":2, "unlinked":2, "ordinary":1}
    accounts, users = {}, {}
    for actor, role in actors.items():
        username = f"fe7-{a.RUN}-{actor}"
        credentials = {"usernameOrEmail": username, "password": "Synthetic!" + secrets.token_hex(16)}
        record = a.call("POST", "/auth/register", body={"username": username,
            "email": username + "@example.invalid", "password": credentials["password"]}, status=(200,201))
        users[actor] = str(UUID(record["id"]))
        accounts[actor] = credentials
        a.mysql(f"UPDATE users SET role = {role}, is_activated = 1 WHERE id = '{users[actor]}';")
        if actor not in ("patient_a", "patient_b", "unlinked"):
            a.TOKENS[actor] = a.call("POST", "/auth/login", body=credentials)["accessToken"]
    rooms, doctors, diagnosis, meds, service, lot = a.fixture(users)
    print(json.dumps({"run": a.RUN, "accounts": accounts, "users": users, "rooms": rooms,
        "doctors": doctors, "diagnosis": diagnosis, "medications": meds, "service": service, "lot": lot}))
elif cmd == "ledger":
    visit, lot = [str(UUID(v)) for v in sys.argv[2:4]]
    data = a.Workflow((None,None,None,None,None,lot)).ledger({"id":visit})
    data["details"] = json.loads(a.pg(f"""
        SELECT jsonb_build_object(
          'allocated', (SELECT coalesce(sum(e.examination_price_vnd),0)
                        FROM outpatient_examination_payment_items i
                        JOIN medical_encounters e ON e.id=i.encounter_id WHERE i.visit_id='{visit}'),
          'charged', (SELECT coalesce(sum(patient_pay_vnd),0) FROM outpatient_charges WHERE visit_id='{visit}'),
          'balance', (SELECT patient_due_vnd-previously_paid_vnd FROM outpatient_settlements WHERE visit_id='{visit}'),
          'closure', (SELECT count(*) FROM outpatient_administrative_closures WHERE visit_id='{visit}')
        );
    """))
    print(json.dumps(data))
elif cmd == "stale":
    visit = str(UUID(sys.argv[2]))
    a.pg(f"UPDATE outpatient_visits SET revision=revision+1 WHERE id='{visit}';", readonly=False)
elif cmd == "link":
    visit, actor = [str(UUID(v)) for v in sys.argv[2:4]]
    a.pg(f"""UPDATE patients SET external_user_id='{actor}'
        WHERE id=(SELECT patient_id FROM outpatient_visits WHERE id='{visit}');""", readonly=False)
elif cmd == "versions":
    data = {"hospital": a.pg("SELECT version FROM flyway_schema_history WHERE success ORDER BY installed_rank DESC LIMIT 1;"),
            "user": a.mysql("SELECT version FROM flyway_schema_history WHERE success ORDER BY installed_rank DESC LIMIT 1;")}
    print(json.dumps(data))
