#!/usr/bin/env python3
"""Correct attributes of samples already registered in ENA, in bulk.

For each sample accession (ERS... or SAMEA...) the current sample XML is
fetched from ENA, attributes are corrected, and every sample that changed is
written to one SAMPLE_SET XML to send with
    ena_submit.sh --modify fixed_samples.xml
(test server first, then --prod), using the account that owns the samples.

Corrections (any combination):
  --from-parent TAG[,TAG]  copy these attributes from the sample's parent:
                           the accession in its "sample derived from"
                           attribute, or the SAMEA... named after "derived
                           from" in its description. The parent is read from
                           BioSamples. Default when nothing else is asked:
                           geographic location (latitude) and (longitude).
  --set TAG=VALUE          set an attribute (added if missing); repeatable.
  --drop TAG               remove an attribute; repeatable.

Nothing is sent: the script only writes the XML and a report of what changed
(old -> new). Text that looks mis-encoded (a U+FFFD replacement character) is
reported too, as it usually needs --from-parent for that attribute.

Samples are fetched with the Webin login (-p NAME as for ena_submit.sh), so
private samples work; --public reads them from the ENA browser instead, without
a login (public samples only, e.g. to try the script).

Accessions come from the command line and/or -f FILE (one per line, first
column; a Webin samples report .csv also works with --match to pick rows by
alias or title, e.g. --match CN19411).

Examples:
  fix_ena_samples.py -o rScePer1.samples.fix.xml ERS30616329 ERS30616330
  fix_ena_samples.py -f samples-report.csv --match 'rTimLep1|CN19411' -o lizards.fix.xml
  fix_ena_samples.py --from-parent "collecting institution" ERS30616331 -o fix.xml
  ena_submit.sh --modify rScePer1.samples.fix.xml
"""
import argparse
import base64
import csv
import json
import os
import re
import sys
import urllib.error
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET

DROPBOX = "https://www.ebi.ac.uk/ena/submit/drop-box/samples/%s?format=xml"
BROWSER = "https://www.ebi.ac.uk/ena/browser/api/xml/%s"
BIOSAMPLES = "https://www.ebi.ac.uk/biosamples/samples/%s"
LATLON = ["geographic location (latitude)", "geographic location (longitude)"]
# attributes ENA adds itself; they must not be sent back
ENA_OWN = re.compile(r"^ENA-(?!CHECKLIST$)", re.I)


def die(msg):
    sys.exit("fix_ena_samples: " + msg)


def read_credentials(profile):
    d = os.environ.get("ENA_CRED_DIR", os.path.expanduser("~/.ena"))
    cand = [profile] + [os.path.join(d, p + e) for p in (profile, profile.upper())
                        for e in (".yaml", ".yml", "")]
    for c in cand:
        if os.path.isfile(c):
            v = dict(re.findall(r"^\s*(username|password)\s*:\s*(\S+)", open(c).read(), re.M))
            if len(v) == 2:
                return v["username"], v["password"]
            die("%s needs 'username:' and 'password:' lines" % c)
    die("no credentials for '%s'; see ena_submit.sh -h" % profile)


def get(url, auth=None):
    h = {}
    if auth:
        h["Authorization"] = "Basic " + base64.b64encode(("%s:%s" % auth).encode()).decode()
    req = urllib.request.Request(url, headers=h)
    try:
        with urllib.request.urlopen(req, timeout=120) as r:
            return r.status, r.read()
    except urllib.error.HTTPError as e:
        return e.code, e.read()


def fetch_sample(acc, auth):
    st, body = get(DROPBOX % urllib.parse.quote(acc), auth) if auth else \
        get(BROWSER % urllib.parse.quote(acc))
    if st != 200:
        die("cannot fetch %s (HTTP %s): %s" % (acc, st, body[:300]))
    root = ET.fromstring(body)
    s = root if root.tag == "SAMPLE" else root.find("SAMPLE")
    if s is None:
        die("no SAMPLE in the XML returned for " + acc)
    return s


_parents = {}


def parent_attrs(acc):
    if acc not in _parents:
        st, body = get(BIOSAMPLES % acc)
        if st != 200:
            die("cannot read parent %s from BioSamples (HTTP %s)" % (acc, st))
        ch = json.loads(body)["characteristics"]
        _parents[acc] = {k.lower(): (v[0].get("text", ""), v[0].get("unit")) for k, v in ch.items() if v}
    return _parents[acc]


def attributes(s):
    sa = s.find("SAMPLE_ATTRIBUTES")
    if sa is None:
        sa = ET.SubElement(s, "SAMPLE_ATTRIBUTES")
    return sa


def find_attr(sa, tag):
    for a in sa.findall("SAMPLE_ATTRIBUTE"):
        if (a.findtext("TAG") or "").strip().lower() == tag.lower():
            return a
    return None


def set_attr(sa, tag, value, unit=None):
    """Returns the old value (None if the attribute was missing)."""
    a = find_attr(sa, tag)
    if a is None:
        a = ET.SubElement(sa, "SAMPLE_ATTRIBUTE")
        ET.SubElement(a, "TAG").text = tag
        ET.SubElement(a, "VALUE").text = value
        if unit:
            ET.SubElement(a, "UNITS").text = unit
        return None
    v = a.find("VALUE")
    if v is None:
        v = ET.SubElement(a, "VALUE")
    old = v.text
    v.text = value
    return old


def parent_of(s, sa):
    a = find_attr(sa, "sample derived from")
    if a is not None and (a.findtext("VALUE") or "").strip():
        return a.findtext("VALUE").strip()
    m = re.search(r"derived from[^.]*?\b(SAM[EDN][A-Z]?\d+)", s.findtext("DESCRIPTION") or "")
    return m.group(1) if m else None


def accessions(a):
    accs = list(a.accessions)
    if a.file:
        with open(a.file, newline="", encoding="utf-8-sig") as fh:
            if a.file.endswith(".csv"):
                for r in csv.DictReader(fh):
                    text = " ".join([r.get("alias", ""), r.get("title", "")])
                    if not a.match or re.search(a.match, text):
                        accs.append(r.get("id") or r.get("accession"))
            else:
                for line in fh:
                    f = line.split()
                    if f and not f[0].startswith("#"):
                        accs.append(f[0])
    seen, out = set(), []
    for x in accs:
        if x and x not in seen:
            seen.add(x)
            out.append(x)
    return out


def main():
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("accessions", nargs="*", help="ERS... or SAMEA... accessions")
    ap.add_argument("-f", "--file", help="file of accessions, or a Webin samples report .csv")
    ap.add_argument("--match", help="regex on alias/title to pick rows of a samples report")
    ap.add_argument("--from-parent", action="append", default=[], metavar="TAG[,TAG]",
                    help="attributes to copy from the parent (default: latitude and longitude)")
    ap.add_argument("--set", action="append", default=[], metavar="TAG=VALUE")
    ap.add_argument("--drop", action="append", default=[], metavar="TAG")
    ap.add_argument("-p", "--profile", default=os.environ.get("ENA_PROFILE", "CNAG"),
                    help="Webin account owning the samples (default CNAG)")
    ap.add_argument("--public", action="store_true",
                    help="read the samples from the ENA browser, without login (public samples only)")
    ap.add_argument("-o", "--out", required=True, help="SAMPLE_SET XML to write")
    a = ap.parse_args()

    copy = [t.strip() for x in a.from_parent for t in x.split(",") if t.strip()]
    sets = []
    for x in a.set:
        if "=" not in x:
            die("--set needs TAG=VALUE: " + x)
        sets.append(tuple(p.strip() for p in x.split("=", 1)))
    if not (copy or sets or a.drop):
        copy = list(LATLON)
    accs = accessions(a)
    if not accs:
        die("no accessions given")
    auth = None if a.public else read_credentials(a.profile)

    out = ET.Element("SAMPLE_SET")
    changed = 0
    for acc in accs:
        s = fetch_sample(acc, auth)
        sa = attributes(s)
        name = "%s (%s)" % (s.get("accession") or acc, s.get("alias") or "-")
        log = []
        if copy:
            par = parent_of(s, sa)
            if not par:
                print("%s: no parent found; --from-parent skipped" % name)
            else:
                pa = parent_attrs(par)
                for tag in copy:
                    if tag.lower() not in pa:
                        log.append("%s: not in parent %s, left as is" % (tag, par))
                        continue
                    val, unit = pa[tag.lower()]
                    cur = find_attr(sa, tag)
                    if cur is not None and (cur.findtext("VALUE") or "").strip() == val:
                        continue
                    old = set_attr(sa, tag, val, unit)
                    log.append("%s: %s -> %s (from %s)" % (tag, old, val, par))
        for tag, val in sets:
            cur = find_attr(sa, tag)
            if cur is not None and (cur.findtext("VALUE") or "").strip() == val:
                continue
            log.append("%s: %s -> %s" % (tag, set_attr(sa, tag, val), val))
        for tag in a.drop:
            cur = find_attr(sa, tag)
            if cur is not None:
                sa.remove(cur)
                log.append("%s: %s -> (removed)" % (tag, cur.findtext("VALUE")))
        bad = [x for x in [s.findtext("TITLE"), s.findtext("DESCRIPTION")] +
               [(t.findtext("TAG"), t.findtext("VALUE")) for t in sa.findall("SAMPLE_ATTRIBUTE")]
               if "\ufffd" in str(x)]
        for x in bad:
            print("%s: WARNING mis-encoded text: %s" % (name, x if isinstance(x, str) else "%s = %s" % x))
        if not log:
            print("%s: nothing to change" % name)
            continue
        print("%s:\n  %s" % (name, "\n  ".join(log)))
        if not any("->" in x for x in log):
            continue
        # keep only what ENA accepts in a submission
        for t in [t for t in sa.findall("SAMPLE_ATTRIBUTE") if ENA_OWN.match(t.findtext("TAG") or "")]:
            sa.remove(t)
        for el in s.findall("SAMPLE_LINKS"):
            s.remove(el)
        for k in [k for k in s.attrib if k not in ("accession", "alias", "center_name", "broker_name")]:
            del s.attrib[k]
        out.append(s)
        changed += 1

    if changed:
        ET.indent(out)
        ET.ElementTree(out).write(a.out, encoding="UTF-8", xml_declaration=True)
        print("wrote %s: %d of %d samples changed. Send it with: ena_submit.sh --modify %s"
              % (a.out, changed, len(accs), a.out))
    else:
        print("no sample needs a change; nothing written")


if __name__ == "__main__":
    main()
