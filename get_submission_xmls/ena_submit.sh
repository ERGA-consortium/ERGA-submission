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
#   # Umbrella projects (the CBP and ERGA accounts): create a new umbrella, or
#   # add children to an existing one with --modify
#   ena_submit.sh -p CBP --prod umbrella.xml
#   ena_submit.sh -p ERGA --prod --modify umbrella.xml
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

usage() {
cat <<EOF
Usage: $PROG [-p PROFILE] [options] FILE.xml [FILE.xml ...]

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
  With --modify, no release or hold action is added unless you ask for one.

Other:
  -s, --submission FILE    Use this submission.xml instead of writing one
                           (the release options are then not allowed).
  -o, --outdir DIR         Where to save the submission.xml and the receipt
                           (default: current directory).
  -n, --dry-run            Show the submission.xml and the curl command, but
                           do not send anything.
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

# ---- options ----------------------------------------------------------------
profile=$DEFAULT_PROFILE; url=$TEST_URL; server=TEST; action=ADD
release_mode=""; hold_date=""; submission_file=""; outdir="."; dry_run=0
xml_files=()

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
        -s|--submission) [ $# -ge 2 ] || die "$1 needs a file"; submission_file=$2; shift 2 ;;
        -o|--outdir)     [ $# -ge 2 ] || die "$1 needs a directory"; outdir=$2; shift 2 ;;
        -n|--dry-run)    dry_run=1; shift ;;
        -h|--help)       usage; exit 0 ;;
        --)              shift; xml_files+=("$@"); break ;;
        -*)              die "unknown option '$1' (see -h)" ;;
        *)               xml_files+=("$1"); shift ;;
    esac
done

[ ${#xml_files[@]} -gt 0 ] || { usage >&2; die "no XML files given"; }
command -v curl >/dev/null || die "curl not found"

# Hold date: in the future and at most 2 years away
if [ "$release_mode" = hold ]; then
    today=$(date +%Y-%m-%d)
    max=$(date_plus 2 y)
    [[ $hold_date > $today ]] || die "hold date $hold_date is not in the future"
    [[ $hold_date > $max ]] && die "hold date $hold_date is more than 2 years away (ENA maximum: $max)"
fi

# Sort the files by type; one file per type
form=(); types=" "
for f in "${xml_files[@]}"; do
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
[ ${#form[@]} -gt 0 ] || die "no PROJECT/STUDY/SAMPLE/EXPERIMENT/RUN/ANALYSIS file given"

mkdir -p "$outdir"
stamp=$(date +%Y%m%d_%H%M%S)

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
        echo "        <ACTION><$action/></ACTION>"
        case $release_mode in
            release) echo '        <ACTION><RELEASE/></ACTION>' ;;
            hold)    echo "        <ACTION><HOLD HoldUntilDate=\"$hold_date\"/></ACTION>" ;;
        esac
        echo '    </ACTIONS>'
        echo '</SUBMISSION>'
    } > "$sub_xml"
    case $release_mode in
        release) sub_desc="$action, release immediately" ;;
        hold)    sub_desc="$action, hold until $hold_date" ;;
        *)       sub_desc="$action" ;;
    esac
fi

cred=$(resolve_cred "$profile")
perms=$(ls -l "$cred" | cut -c5-10)
[ "$perms" = "------" ] || warn "$cred can be read by other users; run: chmod 600 $cred"
user=$(cred_value username "$cred")
pass=$(cred_value password "$cred")
[ -n "$user" ] && [ -n "$pass" ] || die "$cred needs 'username:' and 'password:' lines"

echo "Server:     $server ($url)"
echo "Account:    $user ($cred)"
echo "Submission: $sub_desc"
echo "Files:"
for ((i = 1; i < ${#form[@]}; i += 2)); do echo "    ${form[$i]}"; done

if [ "$dry_run" = 1 ]; then
    echo
    echo "--- $sub_xml"
    cat "$sub_xml"
    echo "---"
    printf 'curl -sS -K - -F "SUBMISSION=@%s"' "$sub_xml"
    for ((i = 1; i < ${#form[@]}; i += 2)); do printf ' -F "%s"' "${form[$i]}"; done
    printf ' "%s"\n' "$url"
    echo "(dry run: nothing sent; the password is given to curl on stdin)"
    exit 0
fi

receipt="$outdir/receipt.$stamp.xml"
# Password goes to curl as a config on stdin (-K -), not on the command line
pass_esc=$(printf '%s' "$pass" | sed 's/\\/\\\\/g; s/"/\\"/g')
http=$(printf 'user = "%s:%s"\n' "$user" "$pass_esc" |
    curl -sS -K - -o "$receipt" -w '%{http_code}' \
        -F "SUBMISSION=@$sub_xml" "${form[@]}" "$url") || die "curl failed (receipt, if any: $receipt)"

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
