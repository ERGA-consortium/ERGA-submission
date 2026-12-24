#!/usr/bin/env bash
# ena_submit.sh - submit XML files (project/study, sample, experiment, run,
# analysis) to the ENA Webin drop-box with curl, writing the submission.xml
# for you.
#
# ---------------------------------------------------------------------------
# CONFIGURING CREDENTIALS (once per Webin account)
# ---------------------------------------------------------------------------
# Credentials use the same format as the config.yaml read by
# submit_metadata.sh, so one file per account serves both scripts:
#
#   mkdir -p ~/.ena && chmod 700 ~/.ena
#   cat > ~/.ena/CBP.yaml <<'EOF'
#   username: Webin-XXXXX
#   password: yourpassword
#   EOF
#   chmod 600 ~/.ena/CBP.yaml
#
# Repeat for each account (e.g. ~/.ena/CNAG.yaml, ~/.ena/ERGA.yaml). Then pick
# the account by name (-p CBP) or by path (-p ~/.ena/CBP.yaml). Names are
# looked up in $ENA_CRED_DIR (default ~/.ena) as NAME.yaml, NAME.yml or NAME.
# Without -p the CNAG account is used (~/.ena/CNAG.yaml); set ENA_PROFILE to
# change that default.
# The same file works for submit_metadata.sh:  -c ~/.ena/CBP.yaml
#
# The password is passed to curl on stdin, never on the command line, so it
# does not show up in `ps` or in your shell history.
#
# ---------------------------------------------------------------------------
# EXAMPLES
# ---------------------------------------------------------------------------
#   # Test server first (default): nothing is kept. Uses the CNAG account.
#   ena_submit.sh nxParLilf1.study.xml
#
#   # Real submission, kept private for 2 months (default, as in ENA)
#   ena_submit.sh --prod nxParLilf1.study.xml
#
#   # Real submission, released immediately
#   ena_submit.sh --prod --release nxParLilf1.study.xml
#
#   # Real submission, kept private for 6 months / until a date
#   ena_submit.sh --prod --hold-for 6m nxParLilf1.study.xml
#   ena_submit.sh --prod --hold 2027-06-30 nxParLilf1.exp.xml nxParLilf1.runs.xml
#
#   # Umbrella projects (the CBP and ERGA accounts): create a new umbrella
#   ena_submit.sh -p CBP --prod --release umbrella.xml
#
#   # Add children to an existing umbrella (MODIFY). Give the umbrella XML
#   # with the alias it was registered with, listing only the new children:
#   ena_submit.sh -p ERGA --prod --modify umbrella_update.xml
#   # or let --child fill them in: it replaces the children in the XML, or
#   # adds them if there are none, so any copy of the umbrella XML will do
#   ena_submit.sh -p CBP --prod --child PRJEB111111,PRJEB222222 umbrella.xml
#
#   # or give the umbrella's accession and its XML is fetched from ENA
#   ena_submit.sh -p CBP --prod --child PRJEB111111 PRJEB999999
#
#   # Add a publication (PubMed ID) to an existing umbrella, by accession
#   ena_submit.sh --prod --pubmed 43154102 PRJEB77820
#
#   # Release, or change the hold date of, objects already submitted: give
#   # their accessions instead of XML files (use the account that owns them)
#   ena_submit.sh -p CBP --prod --release -a PRJEB333333
#   ena_submit.sh --prod --hold 2027-06-30 -a PRJEB111111,PRJEB222222
#
#   # See exactly what would be sent, without sending
#   ena_submit.sh --prod --hold-for 1y --dry-run nxParLilf1.study.xml
#
# Run './ena_submit.sh -h' for all options.

set -euo pipefail

PROG=$(basename "$0")
ENA_CRED_DIR="${ENA_CRED_DIR:-$HOME/.ena}"
DEFAULT_PROFILE="${ENA_PROFILE:-CNAG}"
DEFAULT_HOLD="2m"   # hold period for ADD when no --release/--hold/--hold-for
TEST_URL="https://wwwdev.ebi.ac.uk/ena/submit/drop-box/submit/"
PROD_URL="https://www.ebi.ac.uk/ena/submit/drop-box/submit/"
FETCH_URL="https://www.ebi.ac.uk/ena/submit/drop-box/projects/"

usage() {
cat <<EOF
Usage: $PROG [-p PROFILE] [options] FILE.xml [FILE.xml ...]
       $PROG [-p PROFILE] [--prod] --release|--hold DATE|--hold-for PERIOD -a ACC[,ACC...]
       $PROG [-p PROFILE] [--prod] [--child ACC[,ACC...]] [--pubmed PMID[,PMID...]] PRJEBxxxxx|FILE.xml

Submits XML files to the ENA Webin drop-box. The type of each file (PROJECT,
STUDY, SAMPLE, EXPERIMENT, RUN, ANALYSIS) is read from its root element, so
just list the files. A submission.xml is written for you unless you give one.

Credentials:
  -p, --profile NAME|FILE  Webin account: a name looked up in $ENA_CRED_DIR
                           (NAME.yaml, NAME.yml or NAME) or a path to a
                           config.yaml-style file (username:/password:).
                           Default: $DEFAULT_PROFILE (change with ENA_PROFILE).

Server (default: test server, where nothing is kept):
      --prod               Submit to the production server.
      --test               Submit to the test server (default).

Action (default: ADD):
      --modify             Update objects already submitted (MODIFY).
      --validate           Ask ENA to validate only (VALIDATE); nothing is
                           submitted, even with --prod.

Release (default for ADD: keep private for 2 months, like ENA's default):
      --release            Release immediately (RELEASE).
      --hold YYYY-MM-DD    Keep private until this date (HOLD).
      --hold-for PERIOD    Keep private for a period from today, e.g. 3m,
                           6m, 1y, 90d, 2w, "6 months", "1 year".
                           ENA allows at most 2 years.
  These apply to the objects in the files, and cannot be used with --modify:
  ENA needs the accession to release or hold an object that already exists.
  For that, use -a.

Release or hold objects already submitted:
  -a, --accession ACC[,ACC...]
                           Send only a submission.xml that releases (with
                           --release) or holds (with --hold/--hold-for) these
                           accessions, e.g. PRJEB12345, ERS123, ERR123.
                           Give no XML files. Repeat the option or separate
                           accessions with commas. Use the account that owns
                           the objects. ENA refuses to hold a released object.

Umbrella children:
  -c, --child ACC[,ACC...] Add these child projects to an existing umbrella.
                           Give the umbrella's accession, or one umbrella XML
                           (with the alias it was registered with); its children are replaced by
                           these, or added if it has none, and it is submitted
                           with MODIFY. Repeat the option or separate
                           accessions with commas. Only the new children are
                           needed. Without --child, an umbrella XML can also
                           be sent as it is with --modify.
                           MODIFY replaces the project's links, so an XML file
                           without its PUBMED links removes them; giving the
                           accession keeps them.

Publications:
      --pubmed PMID[,PMID...]
                           Add these PubMed IDs to an existing project, as
                           PUBMED links in PROJECT_LINKS, and submit it with
                           MODIFY. Give the project's accession, or one
                           project XML. Links already in the XML are kept, and
                           PubMed IDs already there are skipped. Repeat the
                           option or separate IDs with commas. Can be combined
                           with --child.

With --child or --pubmed, a project accession (e.g. PRJEB12345) can be given
instead of an XML file: its XML, as registered, is fetched from the production
server (also when submitting to the test server) with the account's login, so
use the account that owns the project. Private projects work too.

Checks: every XML must be well-formed (xmllint, or python3). An umbrella XML
must have one <PROJECT> with an alias or accession, a <TITLE>, and child
accessions that look like PRJEB12345; with --modify it needs at least one
(except with --pubmed).

Other:
  -s, --submission FILE    Use this submission.xml instead of writing one
                           (the release options are then not allowed).
  -o, --outdir DIR         Where to save the submission.xml and the receipt
                           (default: current directory).
  -n, --dry-run            Show the XML that would be sent and the curl
                           command, but do not send anything.
  -h, --help               Show this help.

Exit status is 0 only if ENA answers success="true".
EOF
}

die() { echo "$PROG: error: $*" >&2; exit 1; }
warn() { echo "$PROG: warning: $*" >&2; }

# ---- dates (GNU date on Linux, BSD date on macOS) --------------------------
is_gnu_date() { date --version >/dev/null 2>&1; }

# date_plus N UNIT  (UNIT: d, w, m, y)  -> YYYY-MM-DD
date_plus() {
    local n=$1 u=$2 word
    if is_gnu_date; then
        case $u in d) word=days ;; w) word=weeks ;; m) word=months ;; y) word=years ;; esac
        date -d "+$n $word" +%Y-%m-%d
    else
        date -v+"$n$u" +%Y-%m-%d
    fi
}

# period_to_date "6m" | "6 months" | "1y" | "90d" | "2w" -> YYYY-MM-DD
period_to_date() {
    local s
    s=$(printf '%s' "$1" | tr 'A-Z' 'a-z' | tr -d ' ')
    if [[ $s =~ ^([0-9]+)(d|days?|w|wks?|weeks?|m|mos?|months?|y|yrs?|years?)$ ]]; then
        date_plus "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]:0:1}"
    else
        die "cannot read period '$1' (use e.g. 3m, 6m, 1y, 90d, 2w, \"6 months\")"
    fi
}

valid_date() {
    [[ $1 =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || return 1
    if is_gnu_date; then
        [ "$(date -d "$1" +%Y-%m-%d 2>/dev/null)" = "$1" ]
    else
        [ "$(date -j -f %Y-%m-%d "$1" +%Y-%m-%d 2>/dev/null)" = "$1" ]
    fi
}

# ---- credentials -----------------------------------------------------------
resolve_cred() {
    local p=$1 c up
    if [ -f "$p" ]; then echo "$p"; return; fi
    up=$(printf '%s' "$p" | tr 'a-z' 'A-Z')
    for c in "$ENA_CRED_DIR/$p.yaml" "$ENA_CRED_DIR/$p.yml" "$ENA_CRED_DIR/$p" \
             "$ENA_CRED_DIR/$up.yaml" "$ENA_CRED_DIR/$up.yml" "$ENA_CRED_DIR/$up"; do
        if [ -f "$c" ]; then echo "$c"; return; fi
    done
    die "no credentials for '$p' (looked for $p and $ENA_CRED_DIR/$p.yaml); see the top of $PROG"
}

# value of "key: value" in a config.yaml-style file
cred_value() {
    awk -v k="$1" '
        { sub(/\r$/, "") }
        $0 ~ "^[[:space:]]*" k "[[:space:]]*:" {
            sub("^[[:space:]]*" k "[[:space:]]*:[[:space:]]*", "")
            sub(/[[:space:]]+$/, "")
            if ($0 ~ /^".*"$/ || $0 ~ /^\x27.*\x27$/) $0 = substr($0, 2, length($0) - 2)
            print; exit
        }' "$2"
}

# ---- XML type from the root element ----------------------------------------
xml_type() {
    local root
    root=$(awk 'match($0, /<[A-Za-z_]+/) { print substr($0, RSTART + 1, RLENGTH - 1); exit }' "$1")
    case $root in
        PROJECT_SET|PROJECT)       echo PROJECT ;;
        STUDY_SET|STUDY)           echo STUDY ;;
        SAMPLE_SET|SAMPLE)         echo SAMPLE ;;
        EXPERIMENT_SET|EXPERIMENT) echo EXPERIMENT ;;
        RUN_SET|RUN)               echo RUN ;;
        ANALYSIS_SET|ANALYSIS)     echo ANALYSIS ;;
        SUBMISSION_SET|SUBMISSION) echo SUBMISSION ;;
        *) die "$1: unknown root element '<$root>'" ;;
    esac
}

# ---- checks before sending ------------------------------------------------
# Well-formed XML (xmllint or python3, whichever is there)
check_wellformed() {
    local out
    if command -v xmllint >/dev/null 2>&1; then
        out=$(xmllint --noout "$1" 2>&1) || die "$1 is not well-formed XML:"$'\n'"$out"
    elif command -v python3 >/dev/null 2>&1; then
        out=$(python3 -c 'import sys, xml.dom.minidom as m; m.parse(sys.argv[1])' "$1" 2>&1 | tail -1) ||
            die "$1 is not well-formed XML: $out"
    else
        warn "neither xmllint nor python3 found; $1 not checked for well-formedness"
    fi
}

# Umbrella project: one PROJECT with an alias or accession, child project
# accessions that look right, and at least one child when modifying.
check_umbrella() {
    local f=$1 n acc nchild=0 bad=""
    n=$(grep -o '<PROJECT[ >/]' "$f" | wc -l | tr -d ' ')
    [ "$n" = 1 ] || die "$f: an umbrella XML must contain exactly one <PROJECT> (found $n)"
    grep -Eq '<PROJECT[^>]*(alias|accession)="[^"]' "$f" || die "$f: <PROJECT> needs an alias or accession attribute"
    grep -q '<TITLE>' "$f" || die "$f: <PROJECT> has no <TITLE>"
    for acc in $(grep -o '<CHILD_PROJECT[^>]*accession="[^"]*"' "$f" | sed 's/.*accession="//; s/"$//'); do
        nchild=$((nchild + 1))
        [[ $acc =~ ^PRJ[EDN][A-Z][0-9]+$ ]] || bad="$bad $acc"
    done
    [ -z "$bad" ] || die "$f: child project accession(s) that do not look like PRJEB12345:$bad"
    if [ "$(grep -o '<CHILD_PROJECT' "$f" | wc -l | tr -d ' ')" != "$nchild" ]; then
        die "$f: every <CHILD_PROJECT> needs an accession attribute"
    fi
    if [ "$action" = MODIFY ] && [ "$nchild" = 0 ] && [ ${#pubmed[@]} -eq 0 ]; then
        die "$f: modifying an umbrella without any <CHILD_PROJECT> (use --child to add children)"
    fi
    echo "Umbrella:   $(grep -Eo '<PROJECT[^>]*(alias|accession)="[^"]*"' "$f" | head -1 | grep -Eo '(alias|accession)="[^"]*"' | tail -1), $nchild child project(s): $(grep -o '<CHILD_PROJECT[^>]*accession="[^"]*"' "$f" | sed 's/.*accession="//; s/"$//' | tr '\n' ' ')"
}

# fetch_project ACC FILE: the project XML as registered (needs $user, $pass)
fetch_project() {
    local http
    http=$(curl_auth -o "$2" -w '%{http_code}' "$FETCH_URL$1") || die "could not fetch $1 from ENA"
    [ "$http" = 200 ] && grep -q "<PROJECT[^>]*accession=\"$1\"" "$2" && return
    rm -f "$2"
    die "could not fetch $1 from ENA (HTTP $http); is it a project owned by $user? Choose the account with -p"
}

# add_pubmed IN OUT: copy the project XML, adding the PubMed IDs in new_pubmed
# to its PROJECT_LINKS, or a new PROJECT_LINKS where the schema puts it (before
# PROJECT_ATTRIBUTES / </PROJECT>)
add_pubmed() {
    local id links=""
    for id in ${new_pubmed[@]+"${new_pubmed[@]}"}; do
        links="$links            <PROJECT_LINK>\n                <XREF_LINK>\n                    <DB>PUBMED</DB>\n                    <ID>$id</ID>\n                </XREF_LINK>\n            </PROJECT_LINK>\n"
    done
    awk -v links="$links" '
        function insert(i, text,    before) {
            before = substr($0, 1, i - 1)
            if (before ~ /[^[:space:]]/) { print before; before = "" }
            printf "%s", text
            $0 = before substr($0, i)
            done = 1
        }
        !done && links != "" {
            if (i = index($0, "</PROJECT_LINKS>")) insert(i, links)
            else if ((i = index($0, "<PROJECT_ATTRIBUTES")) || (i = index($0, "</PROJECT>")))
                { if (!open) insert(i, "        <PROJECT_LINKS>\n" links "        </PROJECT_LINKS>\n") }
            if (/<PROJECT_LINKS[ >]/) open = 1
        }
        { print }' "$1" > "$2"
}

# ---- options ----------------------------------------------------------------
profile=$DEFAULT_PROFILE; url=$TEST_URL; server=TEST; action=ADD
release_mode=""; hold_date=""; submission_file=""; outdir="."; dry_run=0
xml_files=(); children=(); targets=(); pubmed=()

while [ $# -gt 0 ]; do
    case $1 in
        -p|--profile)    [ $# -ge 2 ] || die "$1 needs a value"; profile=$2; shift 2 ;;
        --prod)          url=$PROD_URL; server=PRODUCTION; shift ;;
        --test)          url=$TEST_URL; server=TEST; shift ;;
        --modify)        action=MODIFY; shift ;;
        --validate)      action=VALIDATE; shift ;;
        --release)       [ -z "$release_mode" ] || die "choose one of --release, --hold, --hold-for"
                         release_mode=release; shift ;;
        --hold)          [ $# -ge 2 ] || die "$1 needs a date"
                         [ -z "$release_mode" ] || die "choose one of --release, --hold, --hold-for"
                         valid_date "$2" || die "--hold needs a date as YYYY-MM-DD, got '$2'"
                         release_mode=hold; hold_date=$2; shift 2 ;;
        --hold-for)      [ $# -ge 2 ] || die "$1 needs a period"
                         [ -z "$release_mode" ] || die "choose one of --release, --hold, --hold-for"
                         release_mode=hold; hold_date=$(period_to_date "$2"); shift 2 ;;
        -c|--child)      [ $# -ge 2 ] || die "$1 needs an accession"
                         for acc in $(printf '%s' "$2" | tr ',;' '  '); do children+=("$acc"); done
                         shift 2 ;;
        --pubmed|--pmid) [ $# -ge 2 ] || die "$1 needs a PubMed ID"
                         for id in $(printf '%s' "$2" | tr ',;' '  '); do
                             [[ $id =~ ^[1-9][0-9]{0,8}$ ]] || die "'$id' does not look like a PubMed ID (digits only, e.g. 43154102)"
                             case " ${pubmed[*]-} " in *" $id "*) ;; *) pubmed+=("$id") ;; esac
                         done
                         [ ${#pubmed[@]} -gt 0 ] || die "$1 needs a PubMed ID"
                         shift 2 ;;
        -a|--accession)  [ $# -ge 2 ] || die "$1 needs an accession"
                         for acc in $(printf '%s' "$2" | tr ',;' '  '); do targets+=("$acc"); done
                         shift 2 ;;
        -s|--submission) [ $# -ge 2 ] || die "$1 needs a file"; submission_file=$2; shift 2 ;;
        -o|--outdir)     [ $# -ge 2 ] || die "$1 needs a directory"; outdir=$2; shift 2 ;;
        -n|--dry-run)    dry_run=1; shift ;;
        -h|--help)       usage; exit 0 ;;
        --)              shift; xml_files+=("$@"); break ;;
        -*)              die "unknown option '$1' (see -h)" ;;
        *)               xml_files+=("$1"); shift ;;
    esac
done

if [ ${#targets[@]} -gt 0 ]; then
    [ ${#xml_files[@]} -eq 0 ] || die "-a releases or holds objects already submitted; give no XML files with it"
    [ -n "$release_mode" ] || die "-a needs --release, --hold or --hold-for"
    [ "$action" = ADD ] || die "-a cannot be combined with --modify or --validate"
    [ ${#children[@]} -eq 0 ] || die "-a cannot be combined with --child"
    [ ${#pubmed[@]} -eq 0 ] || die "-a cannot be combined with --pubmed"
    [ -z "$submission_file" ] || die "-a cannot be combined with your own submission.xml"
    for acc in "${targets[@]}"; do
        [[ $acc =~ ^[A-Z]{2,6}[0-9]+$ ]] || die "'$acc' does not look like an ENA accession (e.g. PRJEB12345, ERS123, ERR123)"
    done
else
    [ ${#xml_files[@]} -gt 0 ] || { usage >&2; die "no XML files given"; }
    if [ "$action" = MODIFY ] && [ -n "$release_mode" ]; then
        die "--release/--hold/--hold-for cannot be combined with --modify (ENA needs the accession): submit the MODIFY without them, then release or hold with -a ACCESSION"
    fi
fi
command -v curl >/dev/null || die "curl not found"

# Hold date: in the future and at most 2 years away
if [ "$release_mode" = hold ]; then
    today=$(date +%Y-%m-%d)
    max=$(date_plus 2 y)
    [[ $hold_date > $today ]] || die "hold date $hold_date is not in the future"
    [[ $hold_date > $max ]] && die "hold date $hold_date is more than 2 years away (ENA maximum: $max)"
fi

cred=$(resolve_cred "$profile")
perms=$(ls -l "$cred" | cut -c5-10)
[ "$perms" = "------" ] || warn "$cred can be read by other users; run: chmod 600 $cred"
user=$(cred_value username "$cred")
pass=$(cred_value password "$cred")
[ -n "$user" ] && [ -n "$pass" ] || die "$cred needs 'username:' and 'password:' lines"

# curl with the Webin login. The password goes to curl as a config on stdin
# (-K -), not on the command line
curl_auth() {
    local pass_esc
    pass_esc=$(printf '%s' "$pass" | sed 's/\\/\\\\/g; s/"/\\"/g')
    printf 'user = "%s:%s"\n' "$user" "$pass_esc" | curl -sS -K - "$@"
}

mkdir -p "$outdir"
# the process id keeps two submissions in the same second from overwriting each other's receipt
stamp=$(date +%Y%m%d_%H%M%S)_$$

if [ ${#pubmed[@]} -gt 0 ]; then
    [ -z "$release_mode" ] || die "--release/--hold/--hold-for cannot be used with --pubmed"
    [ -z "$submission_file" ] || die "--pubmed cannot be combined with your own submission.xml"
fi

# A project accession instead of an XML file: fetch its XML from ENA
if [ ${#xml_files[@]} -gt 0 ]; then
    for f in "${xml_files[@]}"; do
        [[ $f =~ ^PRJ[EDN][A-Z][0-9]+$ ]] && [ ! -e "$f" ] || continue
        [ $((${#children[@]} + ${#pubmed[@]})) -gt 0 ] || die "$f: a project accession instead of an XML file needs --child or --pubmed (to release or hold it, use -a)"
        [ ${#xml_files[@]} -eq 1 ] || die "give one project accession and no other files"
        case " ${children[*]-} " in *" $f "*) die "$f cannot be its own child" ;; esac
        [ "$action" != VALIDATE ] || die "--validate only works for new objects, not for $f, which is already registered; try the change on the test server instead (no --prod)"
        fetched="$outdir/$f.fetched.$stamp.xml"
        fetch_project "$f" "$fetched"
        echo "Fetched:    $f -> $fetched"
        xml_files=("$fetched")
    done
fi

# Sort the files by type; one file per type
form=(); types=" "
for f in ${xml_files[@]+"${xml_files[@]}"}; do
    [ -f "$f" ] || die "file not found: $f"
    t=$(xml_type "$f")
    if [ "$t" = SUBMISSION ]; then
        [ -z "$submission_file" ] || die "two submission files given ($submission_file and $f)"
        submission_file=$f; continue
    fi
    case $types in *" $t "*) die "more than one $t file given; ENA takes one per submission" ;; esac
    types="$types$t "
    form+=(-F "$t=@$f")
done
[ ${#form[@]} -gt 0 ] || [ ${#targets[@]} -gt 0 ] || die "no PROJECT/STUDY/SAMPLE/EXPERIMENT/RUN/ANALYSIS file given"

# Umbrella children: copy the given umbrella XML with its children replaced (or added)
umbrella_xml=""
if [ ${#children[@]} -gt 0 ]; then
    [ ${#form[@]} -eq 2 ] && [ "$types" = " PROJECT " ] || die "--child needs exactly one umbrella XML (PROJECT) and no other files"
    [ -z "$release_mode" ] || die "--release/--hold/--hold-for cannot be used with --child"
    [ -z "$submission_file" ] || die "--child cannot be combined with your own submission.xml"
    [ "$action" = VALIDATE ] || action=MODIFY
    template=${form[1]#PROJECT=@}
    grep -q '<UMBRELLA_PROJECT' "$template" || die "$template is not an umbrella project (no <UMBRELLA_PROJECT>)"
    [ "$(grep -o '<PROJECT[ >]' "$template" | wc -l | tr -d ' ')" = 1 ] || die "$template must contain exactly one <PROJECT>"
    block="        <RELATED_PROJECTS>\n"
    for acc in "${children[@]}"; do
        [[ $acc =~ ^PRJ[EDN][A-Z][0-9]+$ ]] || die "'$acc' does not look like a project accession (e.g. PRJEB12345)"
        block="$block            <RELATED_PROJECT>\n                <CHILD_PROJECT accession=\"$acc\"/>\n            </RELATED_PROJECT>\n"
    done
    block="$block        </RELATED_PROJECTS>\n"
    name=${children[0]}
    [ ${#children[@]} -eq 1 ] || name="${name}_and_$(( ${#children[@]} - 1 ))_more"
    umbrella_xml="$outdir/umbrella.add_$name.$stamp.xml"
    # Replace the RELATED_PROJECTS block, or insert one where the schema puts
    # it (before PROJECT_LINKS / PROJECT_ATTRIBUTES / </PROJECT>)
    # Text sharing a line with the old block's tags is kept.
    awk -v block="$block" '
        function keep(t) { if (t ~ /[^[:space:]]/) print t }
        !skip && /<RELATED_PROJECTS[ >]/ {
            i = index($0, "<RELATED_PROJECTS")
            keep(substr($0, 1, i - 1))
            if (!done) { printf "%s", block; done = 1 }
            rest = substr($0, i)
            j = index(rest, "</RELATED_PROJECTS>")
            if (j) keep(substr(rest, j + length("</RELATED_PROJECTS>")))
            else skip = 1
            next
        }
        skip {
            j = index($0, "</RELATED_PROJECTS>")
            if (j) { keep(substr($0, j + length("</RELATED_PROJECTS>"))); skip = 0 }
            next
        }
        !done && (/<PROJECT_LINKS[ >]/ || /<PROJECT_ATTRIBUTES[ >]/ || /<\/PROJECT>/) { printf "%s", block; done = 1 }
        { print }' "$template" > "$umbrella_xml"
    form=(-F "PROJECT=@$umbrella_xml")
fi

# Publications: copy the project XML with the new PubMed IDs added to its links
if [ ${#pubmed[@]} -gt 0 ]; then
    [ ${#form[@]} -eq 2 ] && [ "$types" = " PROJECT " ] || die "--pubmed needs exactly one project accession or project XML, and no other files"
    [ -z "$submission_file" ] || die "--pubmed cannot be combined with your own submission.xml"
    [ "$action" = VALIDATE ] || action=MODIFY
    template=${form[1]#PROJECT=@}
    [ "$(grep -o '<PROJECT[ >]' "$template" | wc -l | tr -d ' ')" = 1 ] || die "$template must contain exactly one <PROJECT>"
    flat=$(tr -d ' \t\r\n' < "$template" | tr 'a-z' 'A-Z')
    new_pubmed=()
    for id in "${pubmed[@]}"; do
        case $flat in
            *"<DB>PUBMED</DB><ID>$id</ID>"*) echo "PubMed:     $id is already in the project, skipped" ;;
            *) new_pubmed+=("$id") ;;
        esac
    done
    if [ ${#new_pubmed[@]} -eq 0 ] && [ ${#children[@]} -eq 0 ]; then
        echo "Nothing to add; nothing sent."
        exit 0
    fi
    if [ ${#new_pubmed[@]} -gt 0 ]; then
        umbrella_xml="$outdir/project.add_pubmed_${new_pubmed[0]}.$stamp.xml"
        add_pubmed "$template" "$umbrella_xml"
        flat=$(tr -d ' \t\r\n' < "$umbrella_xml")
        for id in "${new_pubmed[@]}"; do
            case $flat in *"<DB>PUBMED</DB><ID>$id</ID>"*) ;; *) die "could not add PubMed ID $id to $template" ;; esac
        done
        echo "PubMed:     adding ${new_pubmed[*]}"
        form=(-F "PROJECT=@$umbrella_xml")
    fi
fi

# Check every file that will be sent
umbrella_info=""
for ((i = 1; i < ${#form[@]}; i += 2)); do
    f=${form[$i]#*=@}
    check_wellformed "$f"
    if [ "${form[$i]%%=*}" = PROJECT ] && grep -q '<UMBRELLA_PROJECT' "$f"; then
        umbrella_info=$(check_umbrella "$f")
    fi
done

# submission.xml
if [ -n "$submission_file" ]; then
    [ -f "$submission_file" ] || die "file not found: $submission_file"
    [ -z "$release_mode" ] || die "--release/--hold/--hold-for cannot be combined with your own submission.xml"
    [ "$action" = ADD ] || die "--modify/--validate cannot be combined with your own submission.xml"
    sub_xml=$submission_file
    sub_desc="your own ($submission_file)"
else
    if [ -z "$release_mode" ] && [ "$action" = ADD ]; then
        release_mode=hold; hold_date=$(period_to_date "$DEFAULT_HOLD")
    fi
    [ "$action" != VALIDATE ] || release_mode=""
    sub_xml="$outdir/submission.$stamp.xml"
    {
        echo '<?xml version="1.0" encoding="UTF-8"?>'
        echo '<SUBMISSION>'
        echo '    <ACTIONS>'
        if [ ${#targets[@]} -gt 0 ]; then
            for acc in "${targets[@]}"; do
                case $release_mode in
                    release) echo "        <ACTION><RELEASE target=\"$acc\"/></ACTION>" ;;
                    hold)    echo "        <ACTION><HOLD target=\"$acc\" HoldUntilDate=\"$hold_date\"/></ACTION>" ;;
                esac
            done
        else
            echo "        <ACTION><$action/></ACTION>"
            case $release_mode in
                release) echo '        <ACTION><RELEASE/></ACTION>' ;;
                hold)    echo "        <ACTION><HOLD HoldUntilDate=\"$hold_date\"/></ACTION>" ;;
            esac
        fi
        echo '    </ACTIONS>'
        echo '</SUBMISSION>'
    } > "$sub_xml"
    if [ ${#targets[@]} -gt 0 ]; then
        case $release_mode in
            release) sub_desc="release immediately: ${targets[*]}" ;;
            hold)    sub_desc="hold until $hold_date: ${targets[*]}" ;;
        esac
    else
        case $release_mode in
            release) sub_desc="$action, release immediately" ;;
            hold)    sub_desc="$action, hold until $hold_date" ;;
            *)       sub_desc="$action" ;;
        esac
    fi
fi

echo "Server:     $server ($url)"
echo "Account:    $user ($cred)"
echo "Submission: $sub_desc"
[ -z "$umbrella_info" ] || echo "$umbrella_info"
if [ ${#form[@]} -gt 0 ]; then
    echo "Files:"
    for ((i = 1; i < ${#form[@]}; i += 2)); do echo "    ${form[$i]}"; done
fi

if [ "$dry_run" = 1 ]; then
    echo
    echo "--- $sub_xml"
    cat "$sub_xml"
    if [ -n "$umbrella_xml" ]; then
        echo "--- $umbrella_xml"
        cat "$umbrella_xml"
    fi
    echo "---"
    printf 'curl -sS -K - -F "SUBMISSION=@%s"' "$sub_xml"
    for ((i = 1; i < ${#form[@]}; i += 2)); do printf ' -F "%s"' "${form[$i]}"; done
    printf ' "%s"\n' "$url"
    echo "(dry run: nothing sent; the password is given to curl on stdin)"
    exit 0
fi

receipt="$outdir/receipt.$stamp.xml"
http=$(curl_auth -o "$receipt" -w '%{http_code}' \
        -F "SUBMISSION=@$sub_xml" ${form[@]+"${form[@]}"} "$url") || die "curl failed (receipt, if any: $receipt)"

echo
echo "HTTP $http; receipt saved to $receipt"
if ! grep -q 'success="true"' "$receipt" 2>/dev/null; then
    grep -oE '<ERROR>[^<]*</ERROR>' "$receipt" 2>/dev/null | sed -E 's#</?ERROR>##g; s/^/  ERROR: /' || true
    [ -s "$receipt" ] || echo "  (empty reply; check the account name and password)"
    die "submission was NOT accepted"
fi

echo "Accepted (success=\"true\"). Accessions:"
grep -oE '<(PROJECT|STUDY|SAMPLE|EXPERIMENT|RUN|ANALYSIS|SUBMISSION) [^>]*accession="[^"]*"[^>]*>' "$receipt" |
    sed -E 's/^<([A-Z]+) .*accession="([^"]*)".*alias="([^"]*)".*/  \1  \2  \3/; s/^<([A-Z]+) .*accession="([^"]*)".*/  \1  \2/' || true
grep -oE '<INFO>[^<]*</INFO>' "$receipt" | sed -E 's#</?INFO>##g; s/^/  INFO: /' || true
[ "$server" = TEST ] && echo "(TEST server: nothing was kept. Add --prod to submit for real.)"
exit 0
