"""Firehose audit callback for the LiteLLM proxy.

Delivered into the container by the task definition's entrypoint wrapper,
which writes this file to /tmp and sets PYTHONPATH so LiteLLM can import it.
Referenced from litellm-config.yaml as

    litellm_settings:
      callbacks:
        - firehose_audit.firehose_audit_instance

WHY A PYTHON CALLBACK RATHER THAN CONFIGURATION

LiteLLM has no built-in Amazon Data Firehose sink. It does have an S3 logger,
but that writes to the bucket directly, which would put a second writer on the
audit bucket and bypass the delivery stream this stack provisions for exactly
that purpose -- including the buffering, compression and error-prefix
separation that make the bucket queryable.

WHY THE FILE IS INJECTED RATHER THAN BAKED INTO AN IMAGE

container_image is a pull-through-cache URL built from litellm_image_tag. A
derived image would need its own build and push step, which this repository
does not have, and would put the proxy's image in a different ECR path from
the one the execution role's grants are scoped to. Writing the module from the
wrapper keeps the image unchanged.

The cost of that choice is this import:

    from litellm.integrations.custom_logger import CustomLogger

which is internal to the image. If a future tag moves or renames it, the proxy
fails to start with an ImportError naming this module -- visible in the task
log and caught by the circuit breaker, not silent. The same class of fragility
as --calculate-kv-scales, and with the same remedy: pin litellm_image_tag to a
known-good release rather than tracking main-stable.

WHAT IS RECORDED

One JSON object per completed request: request id, timestamps, model, end
user, prompt messages, response text, finish reason, token usage, latency.

Failures are recorded too, but the SHAPE DIFFERS, and README.d/13-operations.md
is the place that documents it. A failed record sets response_text to the empty
string and adds an `error` key -- it does not replace response_text -- so a
query selecting on that field still gets a row rather than a null. It also
OMITS finish_reason and usage rather than nulling them, because
async_log_failure_event never calls _extract_response: a query written against
eleven keys sees ten on a failure.

An earlier revision of this docstring said the error was recorded "in place of
the response", which is the claim README.d/13-operations.md carried until the
record shape was checked against this code. The two disagreed, and the code is
the authority.

WHAT IS NOT RECORDED

Anything the guardrail redacted. This runs on the post-call path, after
module.guardrail has permitted the content, so the record holds what the model
actually saw and returned. A prompt the guardrail BLOCKS never reaches the
model and therefore never reaches this callback, so blocked attempts are
absent by design rather than by omission. If an audit trail of rejected
prompts is required, that is a separate decision: the guardrail would need to
report its own outcome somewhere, and the record would then contain content
that never entered the vector store.

DELIVERY GUARANTEE

The happy path is verified on this deployment: scripts/verify-audit.sh sends a
marked request and the marker appears in a delivered object under records/,
so delivery is established rather than assumed.

A failure does NOT reach the caller, in either mode.

scripts/verify-audit-blocking.sh attaches an explicit Deny for
firehose:PutRecord to the task role as a separate inline policy (invisible to
Terraform, so no plan drift), sends one request, and removes the policy again.
On a healthy deployment the request returned HTTP 200 with the Deny in place,
so the raise from _on_failure() never reached the response: LiteLLM dispatches
success callbacks as background tasks rather than awaiting them.

That makes AUDIT_WRITE_MODE a choice between two ways of recording a drop:

    blocking      _on_failure prints the drop line, then re-raises into a
                  handler that discards the exception.
    best_effort   _on_failure prints the identical line, and the request
                  proceeds.

The line is the same in both modes. _on_failure formats it once, before the
branch:

    firehose_audit: record dropped at <success|failure>: <exception repr>

So the mode changes what happens AFTER the print, not what is printed. An
earlier revision of this table rendered the two modes as emitting different
strings -- one "firehose_audit: record dropped", the other
"firehose_audit: record dropped: ..." -- which contradicted the paragraph
immediately below it and would have made a metric filter matching only one form
look correct.

Neither fails the request, so the default does not do what its name suggests.

WHAT DETECTS A DROP

Two alarms, because there are two places a record is lost:

    1. Producer-side. _on_failure could not call Firehose at all -- an IAM
       denial, throttling, a disabled kinesis_firehose endpoint. Firehose
       never sees the record, so no AWS/Firehose metric moves. Detected by a
       CloudWatch Logs metric filter over the "firehose_audit: record dropped"
       line printed above, which is why that print happens in both modes and
       before the re-raise.

    2. Delivery-side. Firehose accepted the record and failed to put it to S3.
       Detected by an alarm on AWS/Firehose DeliveryToS3.Success in the
       audit-log module.

Neither covers "the proxy stopped serving": no requests means no records, and
both metrics stay healthy. That is an ALB or ECS question.

A guaranteed trail still needs one of: a LiteLLM version that awaits its
callbacks, or a synchronous write on the request path rather than a success
hook. The alarms make a loss visible; they do not prevent it.
"""

from __future__ import annotations

import asyncio
import json
import os
from datetime import datetime, timezone
from typing import Any

import boto3
from botocore.config import Config

from litellm.integrations.custom_logger import CustomLogger

# Firehose rejects a record above 1000 KiB. 900_000 bytes of JSON leaves
# headroom for the envelope and for any expansion json.dumps introduces.
_MAX_RECORD_BYTES = 900_000

# Per-text-field cap. A single prompt or completion can dwarf the record
# budget. Truncating whole fields keeps the JSON valid, where truncating the
# serialised object would not.
_MAX_TEXT_CHARS = 40_000

_TRUNCATION_MARKER = "...[truncated]"


def _utc_now() -> str:
    return datetime.now(timezone.utc).isoformat()


def _flatten_content(content: Any) -> str:
    """Message content is either a string or a list of multimodal parts."""
    if content is None:
        return ""
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        parts = []
        for part in content:
            if isinstance(part, dict):
                text = part.get("text")
                if isinstance(text, str):
                    parts.append(text)
                else:
                    parts.append(f"[{part.get('type', 'part')}]")
            else:
                parts.append(str(part))
        return "\n".join(parts)
    return str(content)


def _clip(text: str) -> str:
    if len(text) <= _MAX_TEXT_CHARS:
        return text
    return text[:_MAX_TEXT_CHARS] + _TRUNCATION_MARKER


def _seconds(start_time: Any, end_time: Any) -> float | None:
    try:
        return round((end_time - start_time).total_seconds(), 3)
    except (AttributeError, TypeError):
        return None


def _extract_prompt(kwargs: dict) -> list[dict]:
    prompt = []
    for message in kwargs.get("messages") or []:
        if not isinstance(message, dict):
            continue
        prompt.append(
            {
                "role": message.get("role"),
                "content": _clip(_flatten_content(message.get("content"))),
            }
        )
    return prompt


def _extract_response(response_obj: Any) -> dict:
    """Pull text, finish reason and usage out of a ModelResponse."""
    text = ""
    finish_reason = None
    try:
        choice = response_obj.choices[0]
        text = _flatten_content(choice.message.content)
        finish_reason = getattr(choice, "finish_reason", None)
    except (AttributeError, IndexError, TypeError):
        # A response with no choices is unusable to the caller, but recording
        # the empty text still tells an auditor a request completed.
        pass

    usage: dict = {}
    try:
        u = response_obj.usage
        usage = {
            "prompt_tokens": getattr(u, "prompt_tokens", None),
            "completion_tokens": getattr(u, "completion_tokens", None),
            "total_tokens": getattr(u, "total_tokens", None),
        }
    except AttributeError:
        pass

    return {
        "response_text": _clip(text),
        "finish_reason": finish_reason,
        "usage": usage,
    }


class FirehoseAuditLogger(CustomLogger):
    """One Firehose record per request. Instantiated at module scope below."""

    def __init__(self, delivery_stream: str, region: str | None, mode: str) -> None:
        super().__init__()
        self.delivery_stream = delivery_stream
        self.region = region
        self.mode = mode
        # Lazy. boto3.client() at import time would run before the proxy's own
        # startup logging, so an unresolvable region or credential would fail
        # the import with a traceback naming this module rather than the
        # container's configuration.
        self._client = None

    @property
    def enabled(self) -> bool:
        return bool(self.delivery_stream)

    def _firehose(self):
        if self._client is None:
            self._client = boto3.client(
                "firehose",
                region_name=self.region,
                config=Config(
                    # This runs on the request's task after the response has
                    # been produced. Firehose retries internally, so a long
                    # client-side retry chain buys nothing and holds a slot.
                    retries={"max_attempts": 3, "mode": "standard"},
                    connect_timeout=2,
                    read_timeout=5,
                ),
            )
        return self._client

    def _deliver(self, record: dict) -> None:
        if not self.enabled:
            return

        # Trailing newline. PutRecordBatch inserts newlines BETWEEN records,
        # PutRecord inserts none, and Firehose concatenates whatever it is
        # given into one S3 object. Without it the delivered file is a single
        # enormous JSON line rather than JSONL, which breaks Athena and
        # anything else that reads it line-wise.
        payload = (json.dumps(record, default=str, ensure_ascii=False) + "\n").encode("utf-8")

        if len(payload) > _MAX_RECORD_BYTES:
            # Unreachable given the per-field caps, but a record Firehose
            # rejects is lost without a trace, so degrade rather than fail.
            record["truncated"] = True
            record["prompt"] = record.get("prompt", [])[:4]
            record["response_text"] = str(record.get("response_text", ""))[:1000]
            payload = (json.dumps(record, default=str, ensure_ascii=False) + "\n").encode("utf-8")

        self._firehose().put_record(
            DeliveryStreamName=self.delivery_stream,
            Record={"Data": payload},
        )

    def _on_failure(self, exc: Exception, stage: str) -> None:
        # Printed in BOTH modes, before any re-raise.
        #
        # In "blocking" mode this used to re-raise without printing, so the
        # only trace of a dropped record was the traceback LiteLLM emits when
        # it catches the exception -- and that traceback does not name the
        # audit record, so a grep for this module found the file path in each
        # frame and nothing that identified the error.
        #
        # Deliberately print rather than use logging: this module is imported
        # before the proxy configures its loggers, and a dropped audit record
        # must appear in the task log at default verbosity.
        print(f"firehose_audit: record dropped at {stage}: {exc!r}")

        if self.mode == "blocking":
            # Re-raised on the theory that the caller would see it. Measured
            # otherwise: LiteLLM dispatches success callbacks as background
            # tasks, so this raise is swallowed and the request still
            # succeeds -- see the DELIVERY GUARANTEE section of the module
            # docstring. Kept rather than removed because a future LiteLLM
            # that awaits its callbacks would start honouring it.
            raise exc

    def _common(self, kwargs: dict, start_time: Any, end_time: Any) -> dict:
        litellm_params = kwargs.get("litellm_params") or {}
        metadata = litellm_params.get("metadata") or {}
        return {
            "schema": "litellm.audit.v1",
            "recorded_at": _utc_now(),
            "request_id": metadata.get("litellm_call_id") or kwargs.get("litellm_call_id"),
            "model": kwargs.get("model"),
            "end_user": litellm_params.get("user") or metadata.get("user_api_key_alias"),
            "prompt": _extract_prompt(kwargs),
            "latency_seconds": _seconds(start_time, end_time),
        }

    async def async_log_success_event(self, kwargs, response_obj, start_time, end_time):
        record = self._common(kwargs, start_time, end_time)
        record["outcome"] = "success"
        record.update(_extract_response(response_obj))
        try:
            # boto3 is blocking. Calling it directly here would stall the
            # event loop for the duration of an HTTP round trip to Firehose on
            # a request that has already been answered.
            await asyncio.to_thread(self._deliver, record)
        except Exception as exc:  # noqa: BLE001 - see _on_failure
            self._on_failure(exc, "success")

    async def async_log_failure_event(self, kwargs, response_obj, start_time, end_time):
        record = self._common(kwargs, start_time, end_time)
        record["outcome"] = "error"
        record["response_text"] = ""
        record["error"] = _clip(str(kwargs.get("exception") or ""))
        try:
            await asyncio.to_thread(self._deliver, record)
        except Exception as exc:  # noqa: BLE001 - see _on_failure
            self._on_failure(exc, "failure")


_DELIVERY_STREAM = os.environ.get("AUDIT_DELIVERY_STREAM", "").strip()
_REGION = os.environ.get("AWS_REGION") or os.environ.get("AWS_DEFAULT_REGION")
_MODE = (os.environ.get("AUDIT_WRITE_MODE") or "blocking").strip().lower()

firehose_audit_instance = FirehoseAuditLogger(
    delivery_stream=_DELIVERY_STREAM,
    region=_REGION,
    mode=_MODE,
)
