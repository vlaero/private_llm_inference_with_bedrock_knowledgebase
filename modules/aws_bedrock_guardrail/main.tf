# modules/aws_bedrock_guardrail/main.tf

data "aws_region" "current" {}
data "aws_caller_identity" "current" {}

resource "aws_bedrock_guardrail" "this" {
  name                      = var.name
  description               = var.description
  blocked_input_messaging   = var.blocked_input_messaging
  blocked_outputs_messaging = var.blocked_outputs_messaging
  kms_key_arn               = var.kms_key_arn
  tags                      = var.tags

  # -------------------------------------------------------------------------
  # Content policy: harm categories plus PROMPT_ATTACK (prompt-injection
  # detection, input-side only).
  #
  # No per-direction action or enabled flags are surfaced here. The provider
  # schema for filters_config exposes only type, input_strength,
  # output_strength and the modality lists; the *_action / *_enabled
  # attributes that exist on pii_entities_config and regexes_config are not
  # present on filters_config, and passing them fails the plan with
  # "Unsupported argument". Strength of NONE effectively disables that
  # direction, which is the supported way to express the same intent.
  # -------------------------------------------------------------------------
  dynamic "content_policy_config" {
    for_each = length(var.content_filters) > 0 ? [1] : []
    content {
      dynamic "filters_config" {
        for_each = var.content_filters
        content {
          type              = filters_config.value.type
          input_strength    = filters_config.value.input_strength
          output_strength   = filters_config.value.output_strength
          input_modalities  = filters_config.value.input_modalities
          output_modalities = filters_config.value.output_modalities
        }
      }
    }
  }

  # -------------------------------------------------------------------------
  # Topic policy: semantic denial. definition is what the underlying model
  # evaluates against, so it needs to describe the topic, not just name it.
  # -------------------------------------------------------------------------
  dynamic "topic_policy_config" {
    for_each = length(var.denied_topics) > 0 ? [1] : []
    content {
      dynamic "topics_config" {
        for_each = var.denied_topics
        content {
          name       = topics_config.value.name
          definition = topics_config.value.definition
          type       = "DENY"
          examples   = topics_config.value.examples
        }
      }
    }
  }

  # -------------------------------------------------------------------------
  # Sensitive information policy: managed PII recognisers and custom RE2
  # regexes, each of which can block or anonymise.
  #
  # input_action / output_action and the *_enabled booleans do exist here (in
  # contrast to filters_config). Leave them unset to inherit `action` for both
  # directions, which is the common case.
  # -------------------------------------------------------------------------
  dynamic "sensitive_information_policy_config" {
    for_each = (length(var.pii_entities) + length(var.regex_entities)) > 0 ? [1] : []
    content {
      dynamic "pii_entities_config" {
        for_each = var.pii_entities
        content {
          type           = pii_entities_config.value.type
          action         = pii_entities_config.value.action
          input_action   = pii_entities_config.value.input_action
          output_action  = pii_entities_config.value.output_action
          input_enabled  = pii_entities_config.value.input_enabled
          output_enabled = pii_entities_config.value.output_enabled
        }
      }

      dynamic "regexes_config" {
        for_each = var.regex_entities
        content {
          name           = regexes_config.value.name
          pattern        = regexes_config.value.pattern
          action         = regexes_config.value.action
          description    = regexes_config.value.description
          input_action   = regexes_config.value.input_action
          output_action  = regexes_config.value.output_action
          input_enabled  = regexes_config.value.input_enabled
          output_enabled = regexes_config.value.output_enabled
        }
      }
    }
  }

  # -------------------------------------------------------------------------
  # Word policy: deterministic exact/substring matching. Cheapest control
  # available and the most predictable, which is why it is worth having even
  # when the semantic controls above are configured.
  #
  # Only `text` is set. That blocks the term in both directions, which is the
  # AWS default when no direction is specified, and keeps the block
  # independent of the newer per-direction attributes.
  # -------------------------------------------------------------------------
  dynamic "word_policy_config" {
    for_each = length(var.banned_words) > 0 ? [1] : []
    content {
      dynamic "words_config" {
        for_each = var.banned_words
        content {
          text = words_config.value
        }
      }
    }
  }

  lifecycle {
    precondition {
      condition = (
        length(var.content_filters) +
        length(var.denied_topics) +
        length(var.pii_entities) +
        length(var.regex_entities) +
        length(var.banned_words)
      ) > 0
      error_message = "At least one guardrail policy must be configured: content_filters, denied_topics, pii_entities, regex_entities or banned_words. A guardrail with no policies accepts every request while still being billed per text unit on every ApplyGuardrail call, which is worse than having no guardrail at all because it creates a false sense of coverage."
    }
  }
}

# Publishing a version is separate from the guardrail because AWS versions are
# immutable: each policy change produces a new numbered version, and a caller
# pinned to a version keeps the behaviour that version had even after the
# guardrail body is edited in place.
#
# No tags here on purpose. aws_bedrock_guardrail_version has no tags argument;
# tags live on the parent guardrail and are what Cost Explorer attributes.
resource "aws_bedrock_guardrail_version" "this" {
  count = var.publish_version ? 1 : 0

  guardrail_arn = aws_bedrock_guardrail.this.guardrail_arn
  description   = var.version_description
  skip_destroy  = var.skip_destroy_version
}
