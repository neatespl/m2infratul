#!/usr/bin/env python3
"""Lista komputerow z AD (OU podane w argumentach) -> JSON na stdout.

Uruchamiane na serwerze Ansible (tasks/ad-komputery.yml). Kerberos: konto z AD_USER (np. svc-ansible@MARCEL2.VET),
haslo w zmiennej AD_PASSWORD; bilet tylko w katalogu tymczasowym. Wymaga: kinit, ldapsearch (rola ad_client).

  ad_komputery.py --base "OU=!COMPUTERS,DC=MARCEL2,DC=VET" --ou RADIOWA=R --ou WOLOSKA=W --dc m2rad01.marcel2.vet ...

Dla kazdego komputera: nazwa, fqdn, lokalizacja, ou, ip (DNS), winrm (port 5985 odpowiada), system, ostatnie
logowanie (lastLogonTimestamp, dokladnosc ~14 dni), wlaczony, opis.
"""
import argparse, base64, concurrent.futures as cf, datetime as dt, json, os, socket, subprocess, sys, tempfile


def ldif_entries(text):
    for block in text.strip().split("\n\n"):
        e = {}
        for line in block.splitlines():
            if line.startswith("#") or ":" not in line:
                continue
            k, _, v = line.partition(":")
            if v.startswith(":"):
                v = base64.b64decode(v[1:].strip()).decode("utf-8", "replace")
            else:
                v = v.strip()
            e.setdefault(k.lower(), []).append(v)
        if "dn" in e:
            yield e


def probe(c):
    try:
        c["ip"] = next(a[4][0] for a in socket.getaddrinfo(c["fqdn"], None, socket.AF_INET))
    except Exception:
        c["ip"] = ""
    c["winrm"] = False
    if c["ip"]:
        try:
            socket.create_connection((c["ip"], 5985), timeout=2).close()
            c["winrm"] = True
        except OSError:
            pass
    return c


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--base", required=True)
    ap.add_argument("--ou", action="append", required=True, help="NAZWA_OU=lokalizacja")
    ap.add_argument("--dc", action="append", required=True)
    ap.add_argument("--domain", required=True)
    a = ap.parse_args()
    ous = dict(x.split("=", 1) for x in a.ou)

    with tempfile.TemporaryDirectory() as d:
        env = dict(os.environ, KRB5CCNAME="FILE:" + os.path.join(d, "cc"))
        r = subprocess.run(["kinit", os.environ["AD_USER"]], input=os.environ["AD_PASSWORD"] + "\n",
                           text=True, env=env, capture_output=True)
        if r.returncode:
            sys.exit("kinit %s: %s" % (os.environ["AD_USER"], r.stderr.strip()))
        out, err = None, ""
        for dc in a.dc:
            r = subprocess.run(["ldapsearch", "-LLL", "-Q", "-o", "ldif-wrap=no", "-Y", "GSSAPI", "-H", "ldap://" + dc,
                                "-b", a.base, "(objectCategory=computer)", "name", "dNSHostName", "operatingSystem",
                                "operatingSystemVersion", "lastLogonTimestamp", "userAccountControl", "description"],
                               env=env, capture_output=True, text=True)
            if r.returncode == 0:
                out = r.stdout
                break
            err += "%s: %s; " % (dc, r.stderr.strip())
        if out is None:
            sys.exit("ldapsearch: " + err)

    comps = []
    for e in ldif_entries(out):
        dn = e["dn"][0]
        parts = [p.split("=", 1)[1].upper() for p in dn.split(",") if p.upper().startswith("OU=")]
        lok = next((ous[o] for o in parts if o in ous), None)
        if lok is None:
            continue
        name = e.get("name", [""])[0]
        llt = int(e.get("lastlogontimestamp", ["0"])[0] or 0)
        ost = (dt.datetime(1601, 1, 1) + dt.timedelta(microseconds=llt // 10)).strftime("%Y-%m-%d") if llt else ""
        comps.append({
            "name": name.lower(),
            "fqdn": (e.get("dnshostname", [""])[0] or "%s.%s" % (name, a.domain)).lower(),
            "lok": lok,
            "ou": next(o for o in parts if o in ous),
            "system": " ".join(x for x in (e.get("operatingsystem", [""])[0], e.get("operatingsystemversion", [""])[0]) if x),
            "ostatnio": ost,
            "wlaczony": not (int(e.get("useraccountcontrol", ["0"])[0]) & 2),
            "opis": e.get("description", [""])[0],
        })
    with cf.ThreadPoolExecutor(32) as ex:
        comps = list(ex.map(probe, comps))
    comps.sort(key=lambda c: (c["lok"], c["name"]))
    print(json.dumps(comps, ensure_ascii=False))


if __name__ == "__main__":
    main()
