#!/usr/bin/env bash
#
# Compare two evaluation reports and record which report is the baseline.
#
# WHY THIS EXISTS
#
# The evaluation report calls its aggregate a regression baseline, and until now
# the only way to compare two reports was a hand-written jq expression. Nothing
# recorded which report was the reference either, so even a comparison someone
# remembered to make could not be cited later as baseline-vs-candidate.
#
# The script does two separate jobs because they depend on each other:
#
#   1. Compare two reports, after checking the conditions that make the
#      comparison interpretable. A delta between a report at width 5 and one at
#      width 10 is not movement in the pipeline.
#   2. Record a baseline pointer, one per dataset_kind, under
#      s3://<results-bucket>/evaluation-baselines/<dataset_kind>.json.
#
# WHY THE POINTER LIVES OUTSIDE evaluation-results/
#
# verify_ingestion.sh section 5 reports the newest non-zero, non-directory
# object under the results prefix as the latest evaluation. A pointer placed
# under evaluation-results/ would be selected as that object, downloaded, and
# handed to jq expecting a report -- silently replacing the newest real report
# with a baseline record. The sibling prefix is deliberately outside the
# results prefix so section 5 can continue to treat everything under it as a
# report.
#
# WHAT IS COMPARED
#
# The aggregate metrics are printed side by side with their delta; the
# behaviour_breakdown is printed per behaviour when present; cited_documents is
# diffed as two sets. --items adds a per-item table, including model
# non-determinism.
#
# WHAT IS CHECKED BEFORE COMPARING
#
#   metadata.dataset_kind
#       in_corpus and out_of_corpus answer different questions. Comparing
#       one to the other is meaningless, so it is a hard mismatch.
#
#   metadata.golden_dataset_uri
#       A different golden file is a different test, even when the questions
#       look similar.
#
#   metadata.model_arn
#       The generator changed. Differences may be model movement rather than
#       pipeline movement.
#
#   metadata.number_of_results
#       Retrieval width changed. citation_count and avg_token_overlap move
#       with it.
#
#   metadata.ingestion_job.statistics.numberOfDocumentsScanned
#       The corpus document count. Checked when both reports carry it; a
#       report from a manual lambda invoke, or one from before the field
#       existed, carries unavailable or no value and produces a warning
#       rather than a failure, because comparability is then an assumption
#       rather than a check.
#
# NOT CHECKED: the chunk count.
#
# statistics has no chunk figure and 6587 chunks cannot be derived from the
# document count. A re-chunking change can leave the document count identical
# while moving avg_token_overlap. That limitation is already recorded in
# README.d/13-operations.md, and this script cannot close it without the
# rds-data:ExecuteStatement grant that would put the database master secret on
# the evaluate role. Run verify_ingestion.sh section 2 beside a comparison if
# re-chunking is suspected.
#
# EXIT STATUS
#
# 0  a comparison was produced, or a baseline was saved.
# 1  bad usage, unreadable report, failed comparability check (without
#    --force), or missing baseline pointer.
#
# Exit 0 is NOT a quality verdict. The script prints deltas and does not judge
# them; the only measured noise figure is the avg_token_overlap range across
# five runs (0.0392), and that is an observation rather than a threshold.
#
# REPORT ARGUMENT FORMS
#
#   s3://bucket/key
#   a local path to a downloaded report JSON
#   a bare basename (no slash), resolved under
#     s3://$RESULTS_BUCKET/$RESULTS_PREFIX/, e.g.
#       ./scripts/compare_evaluations.sh 20261214-103745-ingestion-85BGVWTNYD.json
#
# ENVIRONMENT
#
# RESULTS_BUCKET   bucket holding reports and baseline pointers. Falls back to
#                  `tofu output -raw evaluation_results_bucket_id`. Required
#                  for basename arguments, --set-baseline, --against-baseline
#                  and --show-baselines.
# RESULTS_PREFIX   prefix under which reports live. Default evaluation-results.
# BASELINE_PREFIX  prefix for pointer files. Default evaluation-baselines.
# AWS_REGION       region for S3 calls. Falls back to REGION, then
#                  TF_VAR_aws_region, then ap-southeast-2. SET IT EXPLICITLY:
#                  a wrong region reports as an unreadable key, which reads as
#                  a missing report rather than as a region problem.
set -euo pipefail

usage() {
  cat <<'EOF'
Usage:
  compare_evaluations.sh BASE CANDIDATE
  compare_evaluations.sh --set-baseline REPORT
  compare_evaluations.sh --against-baseline CANDIDATE
  compare_evaluations.sh --show-baselines

Report arguments may be:
  - an s3://bucket/key URI
  - a local path to a downloaded report JSON
  - a bare basename (no slash) of a report under
    s3://$RESULTS_BUCKET/$RESULTS_PREFIX/, for example
    20261214-103745-ingestion-85BGVWTNYD.json

Options:
  --force   compare even when the comparability checks fail, printing the
            mismatches first; otherwise this script exits 1
  --items   print a per-item table (every id, including ones that differ only
            by model non-determinism)
  -h, --help

Baseline pointers are stored one per dataset_kind at
  s3://$RESULTS_BUCKET/${BASELINE_PREFIX:-evaluation-baselines}/<dataset_kind>.json
and contain the report URI plus the metadata conditions recorded when it was
saved. --against-baseline resolves the pointer from the candidate's
dataset_kind, so an in-corpus candidate uses the in-corpus baseline.

Environment:
  RESULTS_BUCKET    default: tofu output -raw evaluation_results_bucket_id
  RESULTS_PREFIX    default: evaluation-results
  BASELINE_PREFIX   default: evaluation-baselines
  AWS_REGION        falls back to REGION, TF_VAR_aws_region, ap-southeast-2
EOF
}

mode="compare"
force=0
show_items=0
set_baseline_spec=""
against_spec=""
positional=()

while [ "$#" -gt 0 ]; do
  case "$1" in
    --force)
      force=1
      shift
      ;;
    --items)
      show_items=1
      shift
      ;;
    --set-baseline)
      if [ "$#" -lt 2 ]; then
        printf 'error: --set-baseline needs a REPORT argument\n' >&2
        exit 1
      fi
      mode="set-baseline"
      set_baseline_spec="$2"
      shift 2
      ;;
    --against-baseline)
      if [ "$#" -lt 2 ]; then
        printf 'error: --against-baseline needs a CANDIDATE argument\n' >&2
        exit 1
      fi
      mode="against-baseline"
      against_spec="$2"
      shift 2
      ;;
    --show-baselines)
      mode="show-baselines"
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    --)
      shift
      while [ "$#" -gt 0 ]; do
        positional+=("$1")
        shift
      done
      ;;
    -*)
      printf 'error: unknown option %s\n' "$1" >&2
      usage >&2
      exit 1
      ;;
    *)
      positional+=("$1")
      shift
      ;;
  esac
done

if ! command -v jq >/dev/null 2>&1; then
  printf 'error: jq is required\n' >&2
  exit 1
fi
if ! command -v aws >/dev/null 2>&1; then
  printf 'error: the AWS CLI is required\n' >&2
  exit 1
fi

case "$mode" in
  compare)
    if [ "${#positional[@]}" -ne 2 ]; then
      usage >&2
      exit 1
    fi
    ;;
  set-baseline)
    if [ "${#positional[@]}" -ne 0 ]; then
      printf 'error: --set-baseline takes one report and no positional arguments\n' >&2
      exit 1
    fi
    ;;
  against-baseline)
    if [ "${#positional[@]}" -ne 0 ]; then
      printf 'error: --against-baseline takes one candidate and no positional arguments\n' >&2
      exit 1
    fi
    ;;
  show-baselines)
    if [ "${#positional[@]}" -ne 0 ]; then
      printf 'error: --show-baselines takes no positional arguments\n' >&2
      exit 1
    fi
    ;;
esac

region="${AWS_REGION:-${REGION:-${TF_VAR_aws_region:-ap-southeast-2}}}"

RESULTS_BUCKET="${RESULTS_BUCKET:-}"
if [ -z "$RESULTS_BUCKET" ]; then
  RESULTS_BUCKET="$(tofu output -raw evaluation_results_bucket_id 2>/dev/null || true)"
fi
RESULTS_BUCKET="${RESULTS_BUCKET#arn:aws:s3:::}"
RESULTS_BUCKET="${RESULTS_BUCKET%%/*}"

RESULTS_PREFIX="${RESULTS_PREFIX:-evaluation-results}"
RESULTS_PREFIX="${RESULTS_PREFIX%/}"

baseline_prefix="${BASELINE_PREFIX:-evaluation-baselines}"
baseline_prefix="${baseline_prefix%/}"

tmpdir="$(mktemp -d)"
trap 'rm -rf "$tmpdir"' EXIT

REPORT_URI=""

fetch_report() {
  local spec="$1" dest="$2"
  REPORT_URI=""

  if [[ "$spec" == s3://* ]]; then
    if ! aws s3 cp "$spec" "$dest" --region "$region" --only-show-errors >/dev/null; then
      printf 'error: cannot download %s\n' "$spec" >&2
      return 1
    fi
    REPORT_URI="$spec"
  elif [ -f "$spec" ]; then
    cp "$spec" "$dest"
  else
    if [ -z "$RESULTS_BUCKET" ]; then
      printf 'error: %s is neither an existing file nor an s3:// URI, and RESULTS_BUCKET is unset.\n' "$spec" >&2
      printf '       export RESULTS_BUCKET=... or pass an s3://bucket/key URI\n' >&2
      return 1
    fi
    local key="$spec"
    if [[ "$key" != */* && -n "$RESULTS_PREFIX" ]]; then
      key="${RESULTS_PREFIX}/$key"
    fi
    local uri="s3://${RESULTS_BUCKET}/${key}"
    if ! aws s3 cp "$uri" "$dest" --region "$region" --only-show-errors >/dev/null; then
      printf 'error: cannot download %s\n' "$uri" >&2
      printf '       RESULTS_BUCKET=%s RESULTS_PREFIX=%s\n' "$RESULTS_BUCKET" "$RESULTS_PREFIX" >&2
      return 1
    fi
    REPORT_URI="$uri"
  fi

  if ! jq -e 'type == "object"
              and (.metadata | type == "object")
              and (.aggregate | type == "object")
              and (.results | type == "array")' "$dest" >/dev/null; then
    printf 'error: %s is not an evaluation report (expected metadata, aggregate and results)\n' "$spec" >&2
    return 1
  fi
}

compare_reports() {
  local base="$1" cand="$2" base_label="$3" cand_label="$4"

  local base_kind cand_kind base_golden cand_golden base_n cand_n base_model cand_model base_docs cand_docs
  base_kind=$(jq -r '.metadata.dataset_kind // "in_corpus"' "$base")
  cand_kind=$(jq -r '.metadata.dataset_kind // "in_corpus"' "$cand")
  base_golden=$(jq -r '.metadata.golden_dataset_uri // empty' "$base")
  cand_golden=$(jq -r '.metadata.golden_dataset_uri // empty' "$cand")
  base_n=$(jq -r '.metadata.number_of_results // empty' "$base")
  cand_n=$(jq -r '.metadata.number_of_results // empty' "$cand")
  base_model=$(jq -r '.metadata.model_arn // empty' "$base")
  cand_model=$(jq -r '.metadata.model_arn // empty' "$cand")
  base_docs=$(jq -r '.metadata.ingestion_job.statistics.numberOfDocumentsScanned // empty' "$base")
  cand_docs=$(jq -r '.metadata.ingestion_job.statistics.numberOfDocumentsScanned // empty' "$cand")

  local mismatches=0 warnings=0 mlines="" wlines=""

  printf '\nbase      : %s\n' "$base_label"
  printf 'candidate : %s\n' "$cand_label"
  printf 'conditions (base | candidate)\n'
  printf '  dataset_kind       : %s | %s\n' "$base_kind" "$cand_kind"
  printf '  number_of_results  : %s | %s\n' "${base_n:-unrecorded}" "${cand_n:-unrecorded}"
  printf '  documents_scanned  : %s | %s\n' "${base_docs:-unrecorded}" "${cand_docs:-unrecorded}"
  printf '  model_arn          : %s | %s\n' "${base_model:-unrecorded}" "${cand_model:-unrecorded}"
  printf '  golden_dataset_uri : %s | %s\n' "${base_golden:-unrecorded}" "${cand_golden:-unrecorded}"

  if [ "$base_kind" != "$cand_kind" ]; then
    mismatches=$((mismatches + 1))
    mlines+="  dataset_kind differs: base=${base_kind} candidate=${cand_kind} (in-corpus and out-of-corpus reports answer different questions)"$'\n'
  fi

  if [ -z "$base_n" ] || [ -z "$cand_n" ]; then
    warnings=$((warnings + 1))
    wlines+="  number_of_results not recorded in both reports; retrieval-width comparability is assumed"$'\n'
  elif [ "$base_n" != "$cand_n" ]; then
    mismatches=$((mismatches + 1))
    mlines+="  number_of_results differs: base=${base_n} candidate=${cand_n}"$'\n'
  fi

  if [ -z "$base_model" ] || [ -z "$cand_model" ]; then
    warnings=$((warnings + 1))
    wlines+="  model_arn not recorded in both reports; model comparability is assumed"$'\n'
  elif [ "$base_model" != "$cand_model" ]; then
    mismatches=$((mismatches + 1))
    mlines+="  model_arn differs: base=${base_model} candidate=${cand_model}"$'\n'
  fi

  if [ -z "$base_golden" ] || [ -z "$cand_golden" ]; then
    warnings=$((warnings + 1))
    wlines+="  golden_dataset_uri not recorded in both reports; dataset comparability is assumed"$'\n'
  elif [ "$base_golden" != "$cand_golden" ]; then
    mismatches=$((mismatches + 1))
    mlines+="  golden_dataset_uri differs: base=${base_golden} candidate=${cand_golden}"$'\n'
  fi

  if [ -n "$base_docs" ] && [ -n "$cand_docs" ]; then
    if [ "$base_docs" != "$cand_docs" ]; then
      mismatches=$((mismatches + 1))
      mlines+="  documents_scanned differs: base=${base_docs} candidate=${cand_docs} (the corpus document count changed)"$'\n'
    fi
  else
    warnings=$((warnings + 1))
    wlines+="  documents_scanned not recorded in both reports; corpus comparability is assumed rather than checked"$'\n'
  fi

  if [ "$warnings" -gt 0 ]; then
    printf '\nwarnings:\n%s' "$wlines"
  fi

  if [ "$mismatches" -gt 0 ]; then
    printf '\nNOT COMPARABLE: %d mismatch(es)\n%s' "$mismatches" "$mlines"
    if [ "$force" -eq 0 ]; then
      printf '\nPass --force to compare anyway. Every delta below would mix a change in the pipeline with a change in the conditions.\n'
      return 1
    fi
    printf '\nContinuing because --force was given; read every delta below with that caveat.\n'
  fi

  printf '\n=== aggregate ===\n'
  jq -nr --slurpfile b "$base" --slurpfile c "$cand" '
    ($b[0].aggregate // {}) as $B |
    ($c[0].aggregate // {}) as $C |
    (["metric","base","candidate","delta"] | @tsv),
    (
      ["total_questions","successful","failed","skipped",
       "reference_answers_present","scored_without_reference",
       "exact_match_rate","avg_token_overlap","contains_expected_rate",
       "items_containing_expected","citation_rate","items_with_citations",
       "zero_citation_questions","items_with_citation_uris",
       "distinct_cited_documents","not_scoreable"][] as $k |
      ($B[$k] // null) as $bv |
      ($C[$k] // null) as $cv |
      select(($bv != null) or ($cv != null)) |
      [
        $k,
        (if $bv == null then "-" else ($bv | tostring) end),
        (if $cv == null then "-" else ($cv | tostring) end),
        (if (($bv | type) == "number") and (($cv | type) == "number")
         then ((($cv - $bv) * 10000 | round) / 10000 | tostring)
         else "-" end)
      ] | @tsv
    )
  ' | column -t -s $'\t'

  printf '\n=== behaviour_breakdown ===\n'
  local bb_out
  bb_out=$(jq -nr --slurpfile b "$base" --slurpfile c "$cand" '
    ($b[0].aggregate.behaviour_breakdown // {}) as $B |
    ($c[0].aggregate.behaviour_breakdown // {}) as $C |
    (($B | keys) + ($C | keys) | unique) as $keys |
    if ($keys | length) == 0 then empty
    else
      (["behaviour","metric","base","candidate","delta"] | @tsv),
      (
        $keys[] as $beh |
        ["total","passed","pass_rate"][] as $m |
        (($B[$beh] // {})[$m] // null) as $bv |
        (($C[$beh] // {})[$m] // null) as $cv |
        select(($bv != null) or ($cv != null)) |
        [
          $beh, $m,
          (if $bv == null then "-" else ($bv | tostring) end),
          (if $cv == null then "-" else ($cv | tostring) end),
          (if (($bv | type) == "number") and (($cv | type) == "number")
           then ((($cv - $bv) * 10000 | round) / 10000 | tostring)
           else "-" end)
        ] | @tsv
      )
    end
  ')
  if [ -n "$bb_out" ]; then
    printf '%s\n' "$bb_out" | column -t -s $'\t'
  else
    printf '  (none)\n'
  fi

  printf '\n=== cited documents ===\n'
  jq -nr --slurpfile b "$base" --slurpfile c "$cand" '
    ($b[0].aggregate.cited_documents // null) as $B |
    ($c[0].aggregate.cited_documents // null) as $C |
    if $B == null or $C == null then
      "  one or both reports predate cited_documents; provenance comparison unavailable"
    else
      ($B | sort) as $Bs |
      ($C | sort) as $Cs |
      "  base distinct      : \($Bs | length)",
      "  candidate distinct : \($Cs | length)",
      "  newly cited        : \(($Cs - $Bs) | length)",
      (($Cs - $Bs)[]? | "    + \(.)"),
      "  no longer cited    : \(($Bs - $Cs) | length)",
      (($Bs - $Cs)[]? | "    - \(.)")
    end
  '

  printf '\n=== items ===\n'
  if [ "$show_items" -eq 0 ]; then
    jq -nr --slurpfile b "$base" --slurpfile c "$cand" '
      def byid($r): reduce $r.results[] as $x ({}; .[($x.id | tostring)] = $x);
      ($b[0]) as $B |
      ($c[0]) as $C |
      (byid($B)) as $BI |
      (byid($C)) as $CI |
      ($BI | keys) as $bk |
      ($CI | keys) as $ck |
      "  only in base      : \(($bk - $ck) | length)",
      (($bk - $ck)[]? | "    - \(.)"),
      "  only in candidate : \(($ck - $bk) | length)",
      (($ck - $bk)[]? | "    + \(.)"),
      "  in both           : \(($bk - ($bk - $ck)) | length)",
      "  pass --items for a per-item table (includes model non-determinism)"
    '
  else
    jq -nr --slurpfile b "$base" --slurpfile c "$cand" '
      def byid($r): reduce $r.results[] as $x ({}; .[($x.id | tostring)] = $x);
      def pstr: if . == true then "pass" elif . == false then "fail" else "-" end;
      def ov($x): if ($x | type) == "object" and ($x.scores | type) == "object" then ($x.scores.token_overlap // "-") else "-" end;
      def uris($x): if ($x | type) == "object" then ($x.citation_uris // []) else [] end;
      def bn: split("/") | .[-1];

      ($b[0]) as $B |
      ($c[0]) as $C |
      (byid($B)) as $BI |
      (byid($C)) as $CI |
      (["id","behaviour","base_pass","cand_pass","overlap_base","overlap_cand",
        "cites_base","cites_cand","new_uris","lost_uris","error"] | @tsv),
      (
        (($BI | keys) + ($CI | keys) | unique)[] as $id |
        ($BI[$id] // null) as $br |
        ($CI[$id] // null) as $cr |
        [
          $id,
          ((if $br then $br.expected_behaviour else null end)
            // (if $cr then $cr.expected_behaviour else null end)
            // "-"),
          (if $br then ($br.behaviour_pass | pstr) else "-" end),
          (if $cr then ($cr.behaviour_pass | pstr) else "-" end),
          (if $br then (ov($br) | tostring) else "-" end),
          (if $cr then (ov($cr) | tostring) else "-" end),
          (if $br then (($br.citation_count // 0) | tostring) else "-" end),
          (if $cr then (($cr.citation_count // 0) | tostring) else "-" end),
          (if ($br and $cr) then ((uris($cr) - uris($br)) | map(bn) | join(",")) else "-" end),
          (if ($br and $cr) then ((uris($br) - uris($cr)) | map(bn) | join(",")) else "-" end),
          (if ($br == null) != ($cr == null) then "one-sided"
           elif (($br.error // "") == ($cr.error // "")) then "same"
           else "changed" end)
        ] | @tsv
      )
    ' | column -t -s $'\t'
  fi

  return 0
}

save_baseline() {
  local spec="$1"

  if [ -z "$RESULTS_BUCKET" ]; then
    printf 'error: RESULTS_BUCKET is unset; cannot write a baseline pointer\n' >&2
    return 1
  fi

  local dest="$tmpdir/baseline-source.json"
  fetch_report "$spec" "$dest" || return 1
  local uri="$REPORT_URI"
  if [ -z "$uri" ]; then
    printf 'error: a baseline pointer must name an S3 report, not a local file\n' >&2
    return 1
  fi

  local kind
  kind=$(jq -r '.metadata.dataset_kind // "in_corpus"' "$dest")
  if [[ ! "$kind" =~ ^[A-Za-z0-9_-]+$ ]]; then
    printf 'error: refusing to use dataset_kind %q as a baseline filename\n' "$kind" >&2
    return 1
  fi

  local now pointer key
  now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  pointer="$tmpdir/baseline-pointer.json"

  jq -n --arg set_at "$now" --arg report "$uri" --slurpfile r "$dest" '
    ($r[0].metadata // {}) as $m |
    {
      set_at: $set_at,
      report: $report,
      dataset_kind: ($m.dataset_kind // "in_corpus"),
      golden_dataset_uri: ($m.golden_dataset_uri // null),
      model_arn: ($m.model_arn // null),
      number_of_results: ($m.number_of_results // null),
      documents_scanned: ($m.ingestion_job.statistics.numberOfDocumentsScanned // null)
    }
  ' > "$pointer"

  key="${baseline_prefix}/${kind}.json"
  if ! aws s3 cp "$pointer" "s3://${RESULTS_BUCKET}/${key}" --region "$region" --only-show-errors >/dev/null; then
    printf 'error: could not write baseline pointer to s3://%s/%s\n' "$RESULTS_BUCKET" "$key" >&2
    return 1
  fi

  printf 'baseline saved: s3://%s/%s\n' "$RESULTS_BUCKET" "$key"
  printf '  report       : %s\n' "$uri"
  printf '  dataset_kind : %s\n' "$kind"
  printf '  saved at     : %s\n' "$now"
}

against_baseline() {
  local spec="$1"

  if [ -z "$RESULTS_BUCKET" ]; then
    printf 'error: RESULTS_BUCKET is unset; cannot read a baseline pointer\n' >&2
    return 1
  fi

  local cand="$tmpdir/candidate.json"
  fetch_report "$spec" "$cand" || return 1
  local cand_uri="$REPORT_URI"

  local kind
  kind=$(jq -r '.metadata.dataset_kind // "in_corpus"' "$cand")
  local key="${baseline_prefix}/${kind}.json"
  local pointer="$tmpdir/baseline-pointer.json"

  if ! aws s3 cp "s3://${RESULTS_BUCKET}/${key}" "$pointer" --region "$region" --only-show-errors >/dev/null 2>&1; then
    printf 'error: no baseline recorded for dataset_kind=%s\n' "$kind" >&2
    printf '       expected s3://%s/%s\n' "$RESULTS_BUCKET" "$key" >&2
    printf '       record one with: %s --set-baseline <REPORT>\n' "$0" >&2
    return 1
  fi

  local uri
  uri=$(jq -r '.report // empty' "$pointer")
  if [ -z "$uri" ]; then
    printf 'error: baseline pointer s3://%s/%s has no .report field\n' "$RESULTS_BUCKET" "$key" >&2
    return 1
  fi

  local base="$tmpdir/baseline.json"
  fetch_report "$uri" "$base" || return 1
  local base_uri="$REPORT_URI"

  compare_reports "$base" "$cand" "$base_uri" "$cand_uri"
}

show_baselines() {
  if [ -z "$RESULTS_BUCKET" ]; then
    printf 'error: RESULTS_BUCKET is unset; cannot list baseline pointers\n' >&2
    return 1
  fi

  local prefix="${baseline_prefix}/"
  local listing keys k shown
  listing=$(aws s3api list-objects-v2 --region "$region" --bucket "$RESULTS_BUCKET" --prefix "$prefix" --query 'Contents[].Key' --output json 2>/dev/null || true)
  keys=$(printf '%s' "${listing:-null}" | jq -r '(. // [])[]' 2>/dev/null || true)

  if [ -z "$keys" ]; then
    printf 'no baseline pointers under s3://%s/%s\n' "$RESULTS_BUCKET" "$prefix"
    return 0
  fi

  shown="$tmpdir/shown-baseline.json"
  while IFS= read -r k; do
    [ -n "$k" ] || continue
    printf '\n== s3://%s/%s ==\n' "$RESULTS_BUCKET" "$k"
    if ! aws s3 cp "s3://${RESULTS_BUCKET}/${k}" "$shown" --region "$region" --only-show-errors >/dev/null; then
      printf '  (could not read)\n'
      continue
    fi
    jq '{report, set_at, dataset_kind, golden_dataset_uri, model_arn, number_of_results, documents_scanned}' "$shown"
  done <<< "$keys"
}

case "$mode" in
  compare)
    base_spec="${positional[0]}"
    cand_spec="${positional[1]}"
    base_file="$tmpdir/base.json"
    cand_file="$tmpdir/candidate.json"
    fetch_report "$base_spec" "$base_file" || exit 1
    base_uri="$REPORT_URI"
    fetch_report "$cand_spec" "$cand_file" || exit 1
    cand_uri="$REPORT_URI"
    compare_reports "$base_file" "$cand_file" "${base_uri:-$base_spec}" "${cand_uri:-$cand_spec}" || exit 1
    ;;
  set-baseline)
    save_baseline "$set_baseline_spec" || exit 1
    ;;
  against-baseline)
    against_baseline "$against_spec" || exit 1
    ;;
  show-baselines)
    show_baselines || exit 1
    ;;
esac
