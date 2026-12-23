#!/usr/bin/env python3
"""Konfiguracja Semaphore jako kod (bez sekretow).

  export  - zapisuje projekt z dzialajacej instancji do JSON (szablony, srodowiska, harmonogramy)
  apply   - tworzy/aktualizuje projekt na instancji wg JSON (klucze czyta z plikow /opt/semaphore/keys)

Uruchamiac na serwerze Semaphore jako uzytkownik semaphore; haslo admina Semaphore na stdin:
  sudo -u semaphore python3 semaphore_sync.py export ninfratul > semaphore/project.json
  sudo -u semaphore python3 semaphore_sync.py apply semaphore/project.json --instance m2ransible01

Harmonogram jest aktywny tylko na instancji wskazanej w "owner" (na pozostalych: wylaczony = zapas).
"""
import argparse, http.cookiejar, json, socket, ssl, sys, urllib.error, urllib.request

B = "https://127.0.0.1/api"
_ctx = ssl._create_unverified_context()   # lokalnie, certyfikat self-signed
_op = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(http.cookiejar.CookieJar()),
                                  urllib.request.HTTPSHandler(context=_ctx))


def call(method, path, data=None):
    req = urllib.request.Request(B + path, method=method,
                                 data=json.dumps(data).encode() if data is not None else None,
                                 headers={"Content-Type": "application/json"})
    try:
        with _op.open(req) as f:
            body = f.read()
            return json.loads(body) if body else None
    except urllib.error.HTTPError as e:
        sys.exit(f"API {method} {path}: {e.code} {e.read()[:400]!r}")


def login(user):
    call("POST", "/auth/login", {"auth": user, "password": sys.stdin.readline().strip()})


def project_id(name):
    for p in call("GET", "/projects"):
        if p["name"] == name:
            return p["id"]
    return None


# ---------------------------------------------------------------- export
def export(name):
    pid = project_id(name) or sys.exit(f"brak projektu {name}")
    keys = {k["id"]: k for k in call("GET", f"/project/{pid}/keys")}
    repos = {r["id"]: r for r in call("GET", f"/project/{pid}/repositories")}
    invs = {i["id"]: i for i in call("GET", f"/project/{pid}/inventory")}
    envs = {e["id"]: e for e in call("GET", f"/project/{pid}/environment")}
    tpls = sorted(call("GET", f"/project/{pid}/templates"), key=lambda t: t["id"])
    tname = {t["id"]: t["name"] for t in tpls}
    vlist = sorted((v for v in call("GET", f"/project/{pid}/views") if v["title"] != "All"), key=lambda v: v["position"])
    views = {v["id"]: v["title"] for v in vlist}
    out = {
        "project": name,
        "keys": [{"name": k["name"], "type": k["type"],
                  "login": (k.get("ssh") or {}).get("login") or (k.get("login_password") or {}).get("login") or "",
                  "file": "/opt/semaphore/keys/CHANGEME"} for k in keys.values() if k["type"] != "none"],
        "repositories": [{"name": r["name"], "git_url": r["git_url"], "git_branch": r["git_branch"],
                          "key": keys[r["ssh_key_id"]]["name"]} for r in repos.values()],
        "inventories": [{"name": i["name"], "type": i["type"], "inventory": i["inventory"],
                         "key": keys[i["ssh_key_id"]]["name"] if i.get("ssh_key_id") else None,
                         "repository": repos[i["repository_id"]]["name"] if i.get("repository_id") else None}
                        for i in invs.values()],
        "environments": [{"name": e["name"], "json": json.loads(e["json"] or "{}")} for e in envs.values()],
        "views": [v["title"] for v in vlist],
        "templates": [],
        "schedules": [],
    }
    for t in tpls:
        d = call("GET", f"/project/{pid}/templates/{t['id']}")
        out["templates"].append({
            "name": d["name"], "playbook": d["playbook"], "description": d.get("description") or "",
            "inventory": invs[d["inventory_id"]]["name"], "repository": repos[d["repository_id"]]["name"],
            "environment": envs[d["environment_id"]]["name"] if d.get("environment_id") else None,
            "vaults": [keys[v["vault_key_id"]]["name"] for v in d.get("vaults") or []],
            "survey_vars": d.get("survey_vars") or [],
            "view": views.get(d.get("view_id")),
        })
    for s in call("GET", f"/project/{pid}/schedules"):
        out["schedules"].append({"name": s["name"], "template": tname[s["template_id"]],
                                 "cron": s["cron_format"], "owner": socket.gethostname()})
    print(json.dumps(out, indent=2, ensure_ascii=False))


# ---------------------------------------------------------------- apply
def upsert(path, items, obj, key="name"):
    cur = next((x for x in items if x[key] == obj[key]), None)
    if cur:
        obj["id"] = cur["id"]
        call("PUT", f"{path}/{cur['id']}", obj)
        return cur["id"], "upd"
    return call("POST", path, obj)["id"], "new"


def apply(fname, instance):
    spec = json.load(open(fname, encoding="utf-8"))
    name = spec["project"]
    pid = project_id(name) or call("POST", "/projects", {"name": name})["id"]
    log = lambda *a: print(f"[{name}]", *a)
    P = f"/project/{pid}"

    kid = {}
    cur_keys = call("GET", f"{P}/keys")
    for k in cur_keys:
        if k["type"] == "none":
            kid["None"] = k["id"]
    for k in spec["keys"]:
        try:
            secret = open(k["file"], encoding="utf-8").read()
        except OSError:   # np. uruchomione bez sudo: istniejacy klucz zostaje bez zmian
            ex = next((c for c in cur_keys if c["name"] == k["name"]), None)
            if not ex:
                sys.exit(f"brak pliku {k['file']} dla nowego klucza {k['name']}")
            kid[k["name"]] = ex["id"]
            log("klucz", k["name"], "bez zmian (plik niedostepny)")
            continue
        obj = {"name": k["name"], "type": k["type"], "project_id": pid}
        if k["type"] == "ssh":
            obj["ssh"] = {"login": k.get("login", ""), "private_key": secret, "passphrase": ""}
        else:
            obj["login_password"] = {"login": k.get("login", ""), "password": secret.strip()}
        kid[k["name"]], st = upsert(f"{P}/keys", cur_keys, obj)
        log("klucz", k["name"], st)

    rid = {}
    cur = call("GET", f"{P}/repositories")
    for r in spec["repositories"]:
        rid[r["name"]], st = upsert(f"{P}/repositories", cur, {
            "name": r["name"], "project_id": pid, "git_url": r["git_url"],
            "git_branch": r["git_branch"], "ssh_key_id": kid[r["key"]]})
        log("repo", r["name"], st)

    iid = {}
    cur = call("GET", f"{P}/inventory")
    for i in spec["inventories"]:
        iid[i["name"]], st = upsert(f"{P}/inventory", cur, {
            "name": i["name"], "project_id": pid, "type": i["type"], "inventory": i["inventory"],
            "ssh_key_id": kid.get(i["key"]) if i["key"] else None,
            "become_key_id": kid.get(i["become_key"]) if i.get("become_key") else None,
            "repository_id": rid.get(i["repository"]) if i["repository"] else None})
        log("inventory", i["name"], st)

    eid = {}
    cur = call("GET", f"{P}/environment")
    for e in spec["environments"]:
        eid[e["name"]], st = upsert(f"{P}/environment", cur, {
            "name": e["name"], "project_id": pid, "json": json.dumps(e["json"]), "env": "{}"})
        log("srodowisko", e["name"], st)

    # widoki = zakladki szablonow ("All" Semaphore tworzy sam)
    vid = {}
    cur = call("GET", f"{P}/views")
    for n, v in enumerate(spec.get("views", []), 1):
        vid[v], st = upsert(f"{P}/views", cur, {"title": v, "project_id": pid, "position": n}, key="title")
        log("widok", v, st)

    tid = {}
    cur = call("GET", f"{P}/templates")
    for t in spec["templates"]:
        env = eid[t["environment"] or "default"]
        obj = {"name": t["name"], "project_id": pid, "playbook": t["playbook"], "description": t["description"],
               "inventory_id": iid[t["inventory"]], "repository_id": rid[t["repository"]],
               "environment_id": env, "environment_ids": [env], "app": "ansible", "type": "",
               "survey_vars": t["survey_vars"], "view_id": vid.get(t.get("view")),
               "vaults": [{"vault_key_id": kid[v], "type": "password"} for v in t["vaults"]]}
        # zmiana nazwy: szablon o starej nazwie ("dawniej") dostaje nowa - zostaje historia zadan i harmonogramy
        if not any(x["name"] == t["name"] for x in cur):
            for old in t.get("dawniej", []):
                x = next((x for x in cur if x["name"] == old), None)
                if x:
                    x["name"] = t["name"]
                    log("zmiana nazwy:", old, "->", t["name"])
                    break
        tid[t["name"]], st = upsert(f"{P}/templates", cur, obj)
        if st == "upd":   # PUT nie zawsze zapisuje vaults/srodowisko - druga proba po pelnym GET
            d = call("GET", f"{P}/templates/{tid[t['name']]}")
            d.update({k: obj[k] for k in ("name", "environment_id", "environment_ids", "vaults", "survey_vars", "view_id")})
            call("PUT", f"{P}/templates/{d['id']}", d)
        log("szablon", t["name"], st)

    cur = call("GET", f"{P}/schedules")
    for s in spec["schedules"]:
        active = s["owner"] == instance
        obj = {"name": s["name"], "project_id": pid, "template_id": tid[s["template"]],
               "cron_format": s["cron"], "active": active}
        _, st = upsert(f"{P}/schedules", cur, obj)
        log("harmonogram", s["name"], st, "AKTYWNY" if active else f"wylaczony (wlasciciel: {s['owner']})")

    # kontrola: srodowisko szablonow (API w 2.20 potrafi je zignorowac przy PUT)
    for t in spec["templates"]:
        d = call("GET", f"{P}/templates/{tid[t['name']]}")
        want = eid[t["environment"] or "default"]
        if d.get("environment_id") != want:
            log(f"UWAGA: szablon '{t['name']}' ma srodowisko {d.get('environment_id')}, powinien {want} "
                f"(popraw w UI albo: UPDATE project__template_environment SET environment_id={want} "
                f"WHERE template_id={d['id']};)")


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--user", default="neates")
    sp = ap.add_subparsers(dest="cmd", required=True)
    e = sp.add_parser("export"); e.add_argument("project")
    a = sp.add_parser("apply"); a.add_argument("file"); a.add_argument("--instance", default=socket.gethostname())
    args = ap.parse_args()
    login(args.user)
    export(args.project) if args.cmd == "export" else apply(args.file, args.instance)
