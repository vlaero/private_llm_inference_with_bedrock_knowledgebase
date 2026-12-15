#!/usr/bin/env python3

import json
from pathlib import Path

# Adjust or expand this set to match the document types you ingest
SUPPORTED_EXTENSIONS = {
    ".pdf",
    ".txt",
    ".md",
    ".markdown",
    ".csv",
    ".doc",
    ".docx",
    ".xls",
    ".xlsx",
    ".html",
    ".htm",
    ".json",
    ".xml",
}


def generate_local_sidecars(
    directory: Path = Path("."),
    recursive: bool = False,
    overwrite: bool = False,
    dry_run: bool = False,
) -> None:
    iterator = directory.rglob("*") if recursive else directory.iterdir()

    for file_path in sorted(iterator):
        if not file_path.is_file():
            continue

        # Skip existing metadata sidecars and hidden/system files
        if file_path.name.endswith(".metadata.json") or file_path.name.startswith("."):
            continue

        if SUPPORTED_EXTENSIONS and file_path.suffix.lower() not in SUPPORTED_EXTENSIONS:
            continue

        sidecar_path = Path(f"{file_path}.metadata.json")

        if sidecar_path.exists() and not overwrite:
            print(f"Skipping (already exists): {sidecar_path}")
            continue

        # EVERY KEY BELOW BECOMES A COLUMN OF THE SAME NAME.
        #
        # That is the rule the RDS storage backend applies to
        # metadataAttributes: the value is inserted into
        # bedrock_integration.bedrock_kb.<key>, NOT into the metadata JSONB
        # column. A key with no matching column fails the insert, and because
        # the insert is per-document the failure covers every document in the
        # run rather than the one whose sidecar declared it.
        #
        # The error names the column, and it was on the failureReasons the
        # whole time:
        #
        #   ERROR: column "filename" of relation "bedrock_kb" does not exist;
        #   Position: 89; SQLState: 42703
        #
        # That single message explains both earlier failures, and neither of
        # the explanations recorded at the time was right:
        #
        #   the .txt that "failed because it was a .txt"      document_name
        #                                                     had no column
        #                                                     until schema
        #                                                     version 3 added
        #                                                     it
        #   "a second attribute fails the whole data source"  filename had no
        #                                                     column; the
        #                                                     count of
        #                                                     attributes was
        #                                                     never the
        #                                                     variable
        #
        # So document_name ingests cleanly because its column exists, and any
        # other key needs its own column before it can be declared. Schema
        # version 4 adds the filename column for exactly that reason.
        #
        # WHAT THIS DOES NOT FIX, YET. Values land in columns, and LiteLLM
        # fills search_results[].filename from the metadata JSONB column,
        # which for this corpus holds only sourceUrl. Adding the column makes
        # the ingest succeed; whether it also puts "filename" where LiteLLM
        # looks is an open question, answered by verify_ingestion.sh section
        # 2c after the next ingest. If metadata_sample still shows only
        # sourceUrl, the placeholder is permanent for this backend and
        # location.s3Location.uri from a direct Retrieve is the way to recover
        # the source object.
        #
        # ORDER OF OPERATIONS. Apply Terraform first (schema_version 4), then
        # run this script. A sidecar declaring a column the table does not yet
        # have fails every document in the sync -- which is what the previous
        # run did, and is why it reported 21 scanned, 21 failed, 0 indexed.
        #
        # Neither value is included for embedding: a file name carries no
        # retrieval signal and would only dilute the chunk vector.
        payload = {
            "metadataAttributes": {
                "document_name": {
                    "value": {
                        "type": "STRING",
                        "stringValue": file_path.name,
                    },
                    "includeForEmbedding": False,
                },
                "filename": {
                    "value": {
                        "type": "STRING",
                        "stringValue": file_path.name,
                    },
                    "includeForEmbedding": False,
                },
            }
        }

        serialized = json.dumps(payload, indent=2)

        if len(serialized.encode("utf-8")) > 10 * 1024:
            raise ValueError(f"Sidecar exceeds 10 KB limit for {file_path}")

        if dry_run:
            print(f"[DRY RUN] {sidecar_path}:\n{serialized}\n")
            continue

        sidecar_path.write_text(serialized + "\n", encoding="utf-8")
        print(f"Created: {sidecar_path}")


if __name__ == "__main__":
    generate_local_sidecars(
        directory=Path("."),
        recursive=False,  # Set to True to include subdirectories
        overwrite=False,  # Set to True to overwrite existing .metadata.json files
        dry_run=False,  # Set to True to preview without writing files
    )
