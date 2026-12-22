#!/usr/bin/env python3
"""Register derived and pooled BioSamples through the EMBL-EBI BioSamples API.

Each row of the input table describes one new sample:

  * a DERIVED sample (a tissue, a nucleic-acid extract, a Hi-C tissue ...) made
    from an existing specimen-level BioSample: fill `derived_from` with the
    parent accession and `organism_part` with the tissue;
  * a POOLED ("virtual") sample, for RNA or DNA from several samples that was
    pooled before library prep: fill `composed_of` with the component
    accessions, comma-separated.

The collection metadata (organism, collector, place, date, sex, tolid,
checklist ...) is copied from the parent (or, for a pool, the attributes that
all components share), so only what differs has to be given. A derived sample
gets the attribute `sample derived from` and a BioSamples "derived from"
relationship to its parent. A pool gets the attribute `composed of`, listing
its components, and no "derived from".

Samples registered here are public as soon as they are submitted (unless
--hold is given), unlike samples registered through ENA Webin, which stay
private until read data refers to them.

Input: a tab-separated file with a header. Columns (`-` or empty = not set):
  alias          required; unique sample name, e.g. rScePer1_spleen_DNA
  accession      for a sample that already exists (e.g. RNA samples registered
                 in Webin): nothing is created for the row, but it can be a
                 pool component and it fills --runs
  derived_from   parent accession (SAMEA...) for a derived sample
  composed_of    pool components (comma-separated): accessions, or aliases of
                 other rows of this table (those rows must come first)
  libraries      optional; library names (comma-separated) whose runs belong
                 to this sample, used with --runs. For a pooled library list
                 it on the pool row only.
  organism_part  tissue (free text in ERC000053), e.g. SPLEEN, HEART, MUSCLE;
                 for a pool it defaults to the components' parts
  title          optional; default "<species> <tolid> <part> sample"
  description    optional; a default naming the parent(s) is written
  comment        ignored (notes for yourself)
  any other column is set as a sample attribute with that name (overriding the
  copied value), e.g. a `sex` or `lifestage` column.

Modes:
  (default)      build the JSON from the parents, write it out and check it
                 with the BioSamples validation service; no login needed.
  --no-validate  only build the JSON.
  --login        log in also without --submit (a parent that is still
                 private can only be read with the owner's login).
  --submit       register the samples. Without --prod, on the BioSamples TEST
                 server (wwwdev), where nothing is kept.

Credentials: the same config.yaml-style files as ena_submit.sh
(`username: Webin-XXXX` / `password: ...`), chosen with -p NAME
(~/.ena/NAME.yaml) or -p path. Default CNAG.

Output (in --outdir, default .): one <alias>.json per sample and
biosamples.<server>.tsv mapping alias -> accession (appended, so a rerun
skips samples already registered there). With --runs RUNS.tsv, also
RUNS.biosamples.tsv: the runs table with biosample_accession set for every
library named in the `libraries` column (samples not registered yet appear as
<alias>), ready for submit_metadata.sh.

A table for one specimen can be drafted from the LIMS with
lims_biosample_table.py (cnag-aat/scripts; CNAG only).

Examples:
  derive_biosamples.py rScePer1.derived.tsv                 # build + validate
  derive_biosamples.py --submit rScePer1.derived.tsv        # test server
  derive_biosamples.py --submit --prod rScePer1.derived.tsv # for real
  derive_biosamples.py --submit --prod --runs runs.tsv rScePer1.derived.tsv
"""
import argparse
import csv
import datetime as dt
import json
import os
import re
import sys
import urllib.error
import urllib.parse
import urllib.request

PROD = {"biosamples": "https://www.ebi.ac.uk/biosamples",
        "token": "https://www.ebi.ac.uk/ena/submit/webin/auth/token"}
TEST = {"biosamples": "https://wwwdev.ebi.ac.uk/biosamples",
        "token": "https://wwwdev.ebi.ac.uk/ena/submit/webin/auth/token"}
# Parents are always read from production: that is where they live.
READ_BASE = PROD["biosamples"]

# Attributes of the parent that describe the parent record itself, not the
# organism or its collection, and so are not copied.
NOT_COPIED = {
    "sra accession", "submitter id", "external id", "alias", "title",
    "description", "organism part", "sample derived from", "sample same as",
    "sample symbiont of", "composed of", "insdc center name", "insdc status",
    "insdc first public", "insdc last update", "insdc center alias",
    "ena first public", "ena last update", "broker name", "relationship",
}
# ENA spreadsheet placeholders that should not be propagated.
PLACEHOLDERS = {"0000-00-00", "**other_somatic_animal_tissue**"}
CHECKLIST_KEYS = {"checklist", "ena-checklist"}
RESERVED_COLUMNS = {"alias", "accession", "derived_from", "composed_of",
                    "organism_part", "title", "description", "libraries",
                    "comment"}


def die(msg):
    sys.exit("derive_biosamples: " + msg)


def http(method, url, body=None, token=None, accept="application/json"):
    data = None if body is None else json.dumps(body).encode()
    headers = {"Accept": accept}
    if data is not None:
        headers["Content-Type"] = "application/json"
    if token:
        headers["Authorization"] = "Bearer " + token
    req = urllib.request.Request(url, data=data, method=method, headers=headers)
    try:
        with urllib.request.urlopen(req, timeout=120) as r:
            return r.status, r.read().decode()
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode(errors="replace")


def read_credentials(profile):
    cand = [profile]
    d = os.environ.get("ENA_CRED_DIR", os.path.expanduser("~/.ena"))
    for p in (profile, profile.upper()):
        cand += [os.path.join(d, p + ext) for ext in (".yaml", ".yml", "")]
    for c in cand:
        if os.path.isfile(c):
            vals = {}
            for line in open(c):
                m = re.match(r"\s*(username|password)\s*:\s*(\S+)", line)
                if m:
                    vals[m.group(1)] = m.group(2)
            if "username" in vals and "password" in vals:
                return vals["username"], vals["password"]
            die("%s needs 'username:' and 'password:' lines" % c)
    die("no credentials for '%s' (looked for it and in %s); see ena_submit.sh -h"
        % (profile, d))


def get_token(server, user, password):
    st, body = http("POST", server["token"],
                    {"authRealms": ["ENA"], "username": user, "password": password},
                    accept="*/*")
    if st != 200 or body.count(".") != 2:
        die("login as %s failed (HTTP %s): %s" % (user, st, body[:300]))
    return body.strip()


def fetch(acc, token=None):
    """A sample from production BioSamples (with the token, private ones too)."""
    st, body = http("GET", "%s/samples/%s" % (READ_BASE, urllib.parse.quote(acc)),
                    token=token)
    if st != 200:
        hint = "" if token else " (if it is private, add --login)"
        die("cannot read %s from BioSamples: HTTP %s%s" % (acc, st, hint))
    return json.loads(body)


def text(sample, key):
    for k, v in sample.get("characteristics", {}).items():
        if k.lower() == key.lower() and v:
            return v[0].get("text", "")
    return ""


def copyable(sample, keep_checklist=True):
    out = {}
    for k, v in sample.get("characteristics", {}).items():
        kl = k.lower()
        if kl in NOT_COPIED or (not keep_checklist and kl in CHECKLIST_KEYS):
            continue
        v = [x for x in v if x.get("text", "").lower() not in PLACEHOLDERS]
        if v:
            out[k] = v
    return out


def attr(value):
    return [{"text": value}]


def set_attr(chars, key, value):
    """Set an attribute, replacing one with the same name in any letter case."""
    for k in [k for k in chars if k.lower() == key.lower()]:
        del chars[k]
    chars[key] = attr(value)


def clean(v):
    v = (v or "").strip()
    return "" if v == "-" else v


ACC_RE = re.compile(r"^(SAM[EDN][A-Z]?\d+|ERS\d+|[DS]RS\d+)$")


def component(c, token, local, need_acc):
    """(accession, sample JSON) of a pool component: an accession, or the
    alias of another row of the table."""
    if c in local:
        acc, js = local[c]["accession"], local[c]["sample"]
        if js is None:                     # a row with an existing accession
            js = fetch(acc, token)
            local[c]["sample"] = js
        if not acc:
            if need_acc:
                die("component %s has no accession yet (did its row fail?)" % c)
            acc = "<%s>" % c               # filled in at submission
        return acc, js
    if not ACC_RE.match(c):
        die("pool component %s is neither an accession nor an alias in the table" % c)
    js = fetch(c, token)
    return js["accession"], js


def build(row, token, extra_cols, local, need_acc):
    alias = clean(row.get("alias"))
    parent = clean(row.get("derived_from"))
    comps = [c.strip() for c in clean(row.get("composed_of")).split(",") if c.strip()]
    part = clean(row.get("organism_part"))
    if not alias:
        die("a row has no alias")
    if bool(parent) == bool(comps):
        die("%s: give either derived_from or composed_of" % alias)

    if parent:
        p = fetch(parent, token)
        parents = [p["accession"]]
        chars = copyable(p)
        if not part:
            die("%s: organism_part is needed for a derived sample" % alias)
        what = part.lower().replace("_", " ")
        who = text(p, "tolid") or p.get("name", parent)
        default_desc = ("%s sample derived from specimen %s (BioSample %s)."
                        % (what.capitalize(), who, parents[0]))
        set_attr(chars, "sample derived from", parents[0])
    else:
        got = [component(c, token, local, need_acc) for c in comps]
        parents = [g[0] for g in got]
        ps = [g[1] for g in got]
        # keep the attributes on which all components agree; a pool does not
        # fit one checklist's single organism part, so the checklist is dropped
        orgs = {text(x, "organism") for x in ps}
        if len(orgs) != 1:
            die("%s: the components are not all the same organism: %s"
                % (alias, ", ".join(sorted(orgs))))

        def texts(c):
            return {k.lower(): [a.get("text") for a in v] for k, v in c.items()}
        common = copyable(ps[0], keep_checklist=False)
        for x in ps[1:]:
            other = texts(copyable(x, keep_checklist=False))
            common = {k: v for k, v in common.items()
                      if other.get(k.lower()) == [a.get("text") for a in v]}
        chars = common
        if not text({"characteristics": chars}, "organism"):
            chars["organism"] = attr(orgs.pop())
        if not part:
            seen = []
            for x in ps:
                t = text(x, "organism part")
                if t and t.lower() not in PLACEHOLDERS and t not in seen:
                    seen.append(t)
            part = ", ".join(seen)
        what = "pooled " + (part.lower() if part else "")
        who = text(ps[0], "tolid") or text(ps[0], "specimen_id") or alias
        default_desc = ("Pool of %d samples (%s), pooled before library "
                        "preparation." % (len(parents), ", ".join(parents)))
        set_attr(chars, "composed of", ",".join(parents))

    org = text({"characteristics": chars}, "organism") or "?"
    if part:
        set_attr(chars, "organism part", part)
    set_attr(chars, "title", clean(row.get("title")) or
             "%s %s %s sample" % (org, who, what.strip()))
    set_attr(chars, "description", clean(row.get("description")) or default_desc)
    for c in extra_cols:
        v = clean(row.get(c))
        if v:
            set_attr(chars, c, v)
    return alias, parents, {"name": alias, "characteristics": chars}


def existing(server, alias, token, account):
    """Accession of a sample with this name owned by the account, if any."""
    q = urllib.parse.urlencode({"filter": "name:" + alias, "size": "20"})
    st, body = http("GET", "%s/samples?%s" % (server["biosamples"], q), token=token)
    if st != 200:
        return None
    for s in json.loads(body).get("_embedded", {}).get("samples", []):
        if s.get("name") == alias and s.get("webinSubmissionAccountId") in (account, None):
            return s.get("accession")
    return None


def fill_runs(runs, rows, local, outdir):
    """Write a copy of the runs table with biosample_accession filled in from
    the `libraries` column."""
    lib2acc = {}
    for r in rows:
        alias = clean(r.get("alias"))
        acc = local[alias]["accession"] or "<%s>" % alias
        for lib in re.split(r"[,\s]+", clean(r.get("libraries"))):
            if lib:
                if lib in lib2acc and lib2acc[lib] != acc:
                    die("library %s is given to two samples (%s, %s); for a pooled "
                        "library list it only on the pool row" % (lib, lib2acc[lib], acc))
                lib2acc[lib] = acc
    with open(runs, newline="") as fh:
        rd = csv.reader(fh, delimiter="\t")
        head = next(rd)
        body = [x for x in rd if any(v.strip() for v in x)]
    for need in ("library_name", "biosample_accession"):
        if need not in head:
            die("%s has no %s column" % (runs, need))
    li, bi = head.index("library_name"), head.index("biosample_accession")
    out = os.path.join(outdir, re.sub(r"\.tsv$", "", os.path.basename(runs)) + ".biosamples.tsv")
    missing, pending, changed = set(), set(), 0
    for x in body:
        x += [""] * (len(head) - len(x))
        acc = lib2acc.get(x[li].strip())
        if acc is None:
            if not clean(x[bi]):
                missing.add(x[li])
            continue
        if acc.startswith("<"):
            pending.add(acc)
        if clean(x[bi]) and x[bi].strip() != acc:
            print("  note: library %s had %s, now %s" % (x[li], x[bi], acc))
        x[bi] = acc
        changed += 1
    with open(out, "w", newline="") as fh:
        w = csv.writer(fh, delimiter="\t", lineterminator="\n")
        w.writerow(head)
        w.writerows(body)
    print("wrote %s (%d of %d rows given a sample)" % (out, changed, len(body)))
    if missing:
        print("  WARNING: no sample for libraries: " + ", ".join(sorted(missing)))
    if pending:
        print("  aliases not yet registered are written as <alias>: " + ", ".join(sorted(pending)))


def main():
    ap = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("table", help="tab-separated table, one sample per row")
    ap.add_argument("-p", "--profile", default=os.environ.get("ENA_PROFILE", "CNAG"),
                    help="Webin account: NAME (~/.ena/NAME.yaml) or a path (default CNAG)")
    ap.add_argument("--no-validate", action="store_true",
                    help="only build the JSON; do not call the validation service")
    ap.add_argument("--login", action="store_true",
                    help="log in even without --submit (needed when a parent is private)")
    ap.add_argument("--submit", action="store_true", help="register the samples")
    ap.add_argument("--prod", action="store_true",
                    help="use the production server (default: test server)")
    ap.add_argument("--hold", metavar="YYYY-MM-DD",
                    help="keep the samples private until this date (default: public now)")
    ap.add_argument("--runs", metavar="RUNS.tsv",
                    help="runs table to copy with biosample_accession filled in "
                         "from the 'libraries' column")
    ap.add_argument("-o", "--outdir", default=".", help="where to write JSON and the accession table")
    a = ap.parse_args()

    if a.no_validate and a.submit:
        die("--no-validate and --submit cannot be combined")
    server, sname = (PROD, "prod") if a.prod else (TEST, "test")
    release = (dt.datetime.strptime(a.hold, "%Y-%m-%d") if a.hold
               else dt.datetime.now(dt.timezone.utc)).strftime("%Y-%m-%dT%H:%M:%SZ")

    with open(a.table, newline="") as fh:
        rows = [r for r in csv.DictReader(fh, delimiter="\t")
                if any(clean(v) for v in r.values())]
    if not rows:
        die("no rows in " + a.table)
    cols = list(rows[0].keys())
    if "alias" not in cols:
        die("the table needs an 'alias' column")
    extra = [c for c in cols if c not in RESERVED_COLUMNS]
    aliases = [clean(r.get("alias")) for r in rows]
    if not all(aliases):
        die("every row needs an alias")
    dup = {x for x in aliases if aliases.count(x) > 1}
    if dup:
        die("duplicate aliases: " + ", ".join(sorted(dup)))

    token = sub_token = account = None
    if a.submit or a.login:
        account, pw = read_credentials(a.profile)
        # the token for reading private parents comes from production;
        # submissions to the test server need a test-server token
        token = get_token(PROD, account, pw)
        sub_token = token if a.prod else get_token(TEST, account, pw)
        pw = None

    os.makedirs(a.outdir, exist_ok=True)
    acc_file = os.path.join(a.outdir, "biosamples.%s.tsv" % sname)
    done = {}
    if os.path.exists(acc_file):
        for line in open(acc_file):
            f = line.rstrip("\n").split("\t")
            if len(f) >= 2 and f[0] != "alias":
                done[f[0]] = f[1]

    # alias -> accession (if known) and JSON (once built or fetched)
    local = {}
    for r in rows:
        al, acc = clean(r.get("alias")), clean(r.get("accession"))
        if acc and not ACC_RE.match(acc):
            die("%s: accession %s does not look like a sample accession" % (al, acc))
        local[al] = {"accession": acc or (done.get(al) if a.submit else None),
                     "sample": None}

    failures = 0
    for row in rows:
        alias = clean(row.get("alias"))
        if clean(row.get("accession")):
            print("%s\texisting %s" % (alias, clean(row.get("accession"))))
            continue
        alias, parents, sample = build(row, token, extra, local, a.submit)
        sample["release"] = release
        if account:
            sample["webinSubmissionAccountId"] = account
        local[alias]["sample"] = sample
        path = os.path.join(a.outdir, alias + ".json")
        with open(path, "w") as fh:
            json.dump(sample, fh, indent=1, ensure_ascii=False)
        part = sample["characteristics"].get("organism part", [{}])[0].get("text", "-")
        print("%s\t%s <- %s\t%s" % (alias, part, ",".join(parents), path))
        if a.no_validate:
            continue
        if a.submit and alias in done:
            print("  already registered on %s: %s (in %s); skipped" % (sname, done[alias], acc_file))
            continue
        # validation (checklist rules) is read-only and needs no login
        st, body = http("POST", PROD["biosamples"] + "/validate", sample, token=token)
        if st not in (200, 201):
            failures += 1
            print("  NOT VALID (HTTP %s): %s" % (st, body[:1500]))
            continue
        print("  valid")
        if not a.submit:
            continue

        prev = existing(server, alias, sub_token, account)
        if prev:
            print("  a sample named %s already exists on %s: %s; skipped" % (alias, sname, prev))
            local[alias]["accession"] = prev
            continue
        st, body = http("POST", server["biosamples"] + "/samples", sample, token=sub_token)
        if st not in (200, 201):
            failures += 1
            print("  SUBMISSION FAILED (HTTP %s): %s" % (st, body[:1500]))
            continue
        new = json.loads(body)
        acc = new["accession"]
        local[alias]["accession"] = acc
        # A derived sample is linked to its parent. The relationship needs the
        # new accession as its source, so it is added with an update of the
        # sample just created. A pool only has its `composed of` attribute.
        rel = "-"
        if clean(row.get("derived_from")):
            new["relationships"] = [{"source": acc, "type": "derived from", "target": t}
                                    for t in parents]
            st, body = http("PUT", "%s/samples/%s" % (server["biosamples"], acc), new,
                            token=sub_token)
            rel = "yes" if st in (200, 201) else "NO"
            if rel == "NO":
                failures += 1
                print("  registered as %s, but adding the 'derived from' relationship failed "
                      "(HTTP %s): %s" % (acc, st, body[:800]))
        print("  registered: %s" % acc)
        new_file = not os.path.exists(acc_file)
        with open(acc_file, "a") as fh:
            if new_file:
                fh.write("alias\taccession\tparents\torganism_part\trelationship_added\n")
            fh.write("%s\t%s\t%s\t%s\t%s\n" % (alias, acc, ",".join(parents), part, rel))
        with open(path, "w") as fh:
            json.dump(new, fh, indent=1, ensure_ascii=False)

    if a.runs:
        fill_runs(a.runs, rows, local, a.outdir)
    if a.submit:
        print("(%s server%s)" % (sname.upper(), "" if a.prod else
              ": nothing is kept. Add --prod to register for real"))
    elif not a.no_validate:
        print("(validated only; add --submit to register)")
    if failures:
        sys.exit(1)


if __name__ == "__main__":
    main()
