import json
import os
import boto3
import datetime
from urllib.parse import urlparse
from botocore.exceptions import ClientError

bedrock_agent_runtime = boto3.client("bedrock-agent-runtime")
s3 = boto3.client("s3")

KNOWLEDGE_BASE_ID = os.environ["KNOWLEDGE_BASE_ID"]
MODEL_ARN = os.environ["EVALUATION_MODEL_ARN"]          # full ARN or inference profile ARN
GOLDEN_DATASET_URI = os.environ.get("GOLDEN_DATASET_URI")  # can also come from event
RESULTS_BUCKET = os.environ["RESULTS_BUCKET"]
RESULTS_PREFIX = os.environ.get("RESULTS_PREFIX", "evaluations/")

def parse_s3_uri(uri: str) -> tuple[str, str]:
    """s3://bucket/key → (bucket, key)"""
    parsed = urlparse(uri)
    if parsed.scheme != "s3":
        raise ValueError(f"Invalid S3 URI: {uri}")
    return parsed.netloc, parsed.path.lstrip("/")

def load_golden_dataset(uri: str) -> list[dict]:
    """
    Read the JSONL golden dataset from S3.

    Both failure modes below are configuration errors, and both are raised
    rather than swallowed. This function runs BEFORE the per-item loop, so an
    exception here fails the whole invocation, which the state machine's
    RunEvaluation catch turns into EvaluationFailed. That is deliberate: if the
    dataset cannot be read, producing a report full of per-item errors would
    hide the misconfiguration behind an aggregate that looks like a retrieval
    problem.
    """
    bucket, key = parse_s3_uri(uri)

    # A trailing slash means the value is a bucket prefix, not an object key.
    # get_object() would raise NoSuchKey, which says nothing about the cause;
    # this message names it. It is the failure mode produced by setting
    # var.golden_dataset_s3_uri to the folder that contains the dataset.
    if not key or key.endswith("/"):
        raise ValueError(
            f"GOLDEN_DATASET_URI points at a prefix, not an object: {uri!r} "
            f"(bucket={bucket!r}, key={key!r}). "
            "Set var.golden_dataset_s3_uri to the full object URI, e.g. "
            "s3://<bucket>/<prefix>/aws_rag_golden_dataset.jsonl. "
            "s3:GetObject in the evaluate role is scoped to that exact object "
            "via local.golden_dataset_arn, so a prefix would not be readable "
            "even if the key existed."
        )

    try:
        response = s3.get_object(Bucket=bucket, Key=key)
    except ClientError as exc:
        code = exc.response.get("Error", {}).get("Code", "unknown")
        raise RuntimeError(
            f"cannot read the golden dataset s3://{bucket}/{key} ({code}). "
            "If the code is NoSuchKey the key is wrong; if it is AccessDenied "
            "the object is real but outside the evaluate role's s3:GetObject "
            "grant, which is pinned to local.golden_dataset_arn derived from "
            "var.golden_dataset_s3_uri -- so fixing the variable also fixes "
            "the policy, but both require an apply."
        ) from exc

    content = response["Body"].read().decode("utf-8")

    items = []
    for line in content.strip().splitlines():
        if line.strip():
            items.append(json.loads(line))

    if not items:
        raise ValueError(f"golden dataset {uri!r} contains no records")

    return items

def retrieve_and_generate(question: str, knowledge_base_id: str) -> dict:
    """Call Bedrock Knowledge Base RetrieveAndGenerate."""
    response = bedrock_agent_runtime.retrieve_and_generate(
        input={"text": question},
        retrieveAndGenerateConfiguration={
            "type": "KNOWLEDGE_BASE",
            "knowledgeBaseConfiguration": {
                "knowledgeBaseId": knowledge_base_id,
                "modelArn": MODEL_ARN,
                # Optional: retrieval configuration
                # "retrievalConfiguration": {
                #     "vectorSearchConfiguration": {
                #         "numberOfResults": 5
                #     }
                # }
            },
        },
    )

    output_text = response.get("output", {}).get("text", "")
    citations = response.get("citations", [])

    # Only the two fields the caller reads are returned. The full response is
    # large (it carries every retrieved chunk and its metadata), and holding
    # it in a dict here for the lifetime of the loop iteration is the single
    # largest allocation this handler makes; none of it is persisted.
    return {
        "generated_answer": output_text,
        "citations": citations,
    }

def simple_score(expected: str, generated: str) -> dict:
    """
    Very basic scoring – replace later with proper metrics
    (token overlap, LLM-as-judge, RAGAS-style, etc.).
    """
    expected_norm = expected.lower().strip()
    generated_norm = generated.lower().strip()

    exact_match = expected_norm == generated_norm
    contains = expected_norm in generated_norm if expected_norm else False

    # crude token overlap
    exp_tokens = set(expected_norm.split())
    gen_tokens = set(generated_norm.split())
    overlap = len(exp_tokens & gen_tokens) / max(len(exp_tokens), 1)

    return {
        "exact_match": exact_match,
        "contains_expected": contains,
        "token_overlap": round(overlap, 4),
    }

def handler(event: dict, context) -> dict:
    print("Event:", json.dumps(event, default=str))

    knowledge_base_id = event.get("knowledge_base_id") or KNOWLEDGE_BASE_ID
    golden_uri = event.get("golden_dataset_uri") or GOLDEN_DATASET_URI
    results_prefix = event.get("results_prefix") or RESULTS_PREFIX
    ingestion_job_id = event.get("ingestion_job_id", "unknown")

    if not golden_uri:
        raise ValueError("golden_dataset_uri is required")

    # 1. Load golden dataset
    #
    # Not wrapped in a try: see the docstring on load_golden_dataset. A
    # configuration error here should fail the execution, not be reported as
    # a dataset full of per-question errors.
    golden_items = load_golden_dataset(golden_uri)
    print(f"Loaded {len(golden_items)} golden items from {golden_uri}")

    # 2. Run evaluation
    results = []
    for idx, item in enumerate(golden_items, start=1):
        question = item.get("question") or item.get("query")
        expected = item.get("answer") or item.get("expected_answer") or ""

        if not question:
            print(f"Skipping item {idx}: no question field")
            continue

        print(f"[{idx}/{len(golden_items)}] {question[:80]}...")

        try:
            rag_result = retrieve_and_generate(question, knowledge_base_id)
            generated = rag_result["generated_answer"]
            scores = simple_score(expected, generated)

            results.append({
                "id": item.get("id", idx),
                "question": question,
                "expected_answer": expected,
                "generated_answer": generated,
                "scores": scores,
                "citation_count": len(rag_result.get("citations", [])),
                "error": None,
            })
        except Exception as e:
            print(f"Error on item {idx}: {e}")
            results.append({
                "id": item.get("id", idx),
                "question": question,
                "expected_answer": expected,
                "generated_answer": None,
                "scores": None,
                "citation_count": 0,
                "error": str(e),
            })

    # 3. Aggregate metrics
    scored = [r for r in results if r["scores"] is not None]
    aggregate = {
        "total_questions": len(results),
        "successful": len(scored),
        "failed": len(results) - len(scored),
        "exact_match_rate": round(
            sum(1 for r in scored if r["scores"]["exact_match"]) / max(len(scored), 1), 4
        ),
        "avg_token_overlap": round(
            sum(r["scores"]["token_overlap"] for r in scored) / max(len(scored), 1), 4
        ),
    }

    # 4. Write results to S3
    #
    # datetime.UTC (PEP 615, available from Python 3.11) is the documented
    # idiom on 3.14; it is a plain alias for datetime.timezone.utc. The
    # strftime format has no timezone component, so the rendered timestamp
    # is identical to the previous datetime.timezone.utc form.
    timestamp = datetime.datetime.now(datetime.UTC).strftime("%Y%m%d-%H%M%S")
    result_key = f"{results_prefix.rstrip('/')}/{timestamp}-ingestion-{ingestion_job_id}.json"

    output = {
        "metadata": {
            "knowledge_base_id": knowledge_base_id,
            "ingestion_job_id": ingestion_job_id,
            "golden_dataset_uri": golden_uri,
            "evaluated_at": timestamp,
            "model_arn": MODEL_ARN,
        },
        "aggregate": aggregate,
        "results": results,
    }

    s3.put_object(
        Bucket=RESULTS_BUCKET,
        Key=result_key,
        Body=json.dumps(output, indent=2, default=str).encode("utf-8"),
        ContentType="application/json",
    )

    print(f"Wrote results to s3://{RESULTS_BUCKET}/{result_key}")
    print("Aggregate:", json.dumps(aggregate, indent=2))

    return {
        "statusCode": 200,
        "result_uri": f"s3://{RESULTS_BUCKET}/{result_key}",
        "aggregate": aggregate,
    }
