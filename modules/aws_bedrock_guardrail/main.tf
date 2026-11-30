# aws_bedrock_guardrail/main.tf

resource "aws_bedrock_guardrail" "this" {
  name                      = var.name
  description               = var.description
  blocked_input_messaging   = var.blocked_input_messaging
  blocked_outputs_messaging = var.blocked_outputs_messaging
  kms_key_arn               = var.kms_key_arn
  tags                      = var.tags

  dynamic "content_policy_config" {
    for_each = length(var.content_filters) > 0 ? [1] : []
    content {
      dynamic "filters_config" {
        for_each = var.content_filters
        content {
          type              = filters_config.value.type
          input_strength    = filters_config.value.input_strength
          output_strength   = filters_config.value.output_strength
          input_action      = filters_config.value.input_action
          output_action     = filters_config.value.output_action
          input_enabled     = filters_config.value.input_enabled
          output_enabled    = filters_config.value.output_enabled
          input_modalities  = filters_config.value.input_modalities
          output_modalities = filters_config.value.output_modalities
        }
      }
    }
  }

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

  tags = var.tags
}

resource "aws_bedrock_guardrail_version" "this" {
  count = var.publish_version ? 1 : 0

  guardrail_arn = aws_bedrock_guardrail.this.guardrail_arn
  description   = var.version_description
  skip_destroy  = var.skip_destroy_version

  tags = var.tags
}
